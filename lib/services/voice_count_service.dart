import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:speech_to_text/speech_recognition_error.dart';
import 'package:speech_to_text/speech_recognition_result.dart';
import 'package:speech_to_text/speech_to_text.dart';

import '../utils/voice_dhikr_matcher.dart';

/// Where the voice listener currently is. The UI maps this to a compact
/// mic button state + one status line.
enum VoiceCountStatus { idle, starting, listening, unavailable, denied, error }

/// "Say it and it counts" — continuous speech recognition that feeds the
/// existing tasbeeh pipeline.
///
/// Counting rules:
///  * Every result is counted, partial or final. The web build of
///    `speech_to_text` never emits a final result (its web implementation
///    hard-codes `ResultType.partial`), so waiting for finals meant the
///    browser counted nothing at all.
///  * [VoiceCountTracker] de-duplicates, so an utterance that arrives first as
///    a growing partial and then again as a final is still counted once.
///  * One utterance may contain the dhikr several times
///    ("سبحان الله سبحان الله سبحان الله") and each repetition counts.
///  * Arabic is matched through [VoiceDhikrMatcher], which tolerates
///    diacritics, hamza forms and joined words as returned by Google /
///    Web Speech recognizers.
///  * Arabic is always requested explicitly: browsers default the recognizer
///    to their own UI language (usually `en-US`), and `locales()` on the web
///    only ever reports that default — so without an explicit `ar-*` tag an
///    Arabic dhikr can never be recognized.
class VoiceCountService extends ChangeNotifier {
  VoiceCountService({SpeechToText? speech})
      : _speech = speech ?? SpeechToText();

  final SpeechToText _speech;

  /// Arabic locales to ask for, most common first.
  static const List<String> _arabicLocales = ['ar-SA', 'ar-EG', 'ar-AE', 'ar'];

  /// Fallback when the device reports no Arabic locale. Both Android and the
  /// browsers will fall back to their default recognizer language if the tag
  /// is unavailable, and if they cannot, `language-not-supported` is surfaced
  /// to the user instead of silently mis-recognizing Arabic.
  static const String _fallbackLocale = 'ar-SA';

  /// Silence before the recognizer session is recycled.
  ///
  /// This value also becomes Android's `EXTRA_SPEECH_INPUT_COMPLETE_SILENCE_
  /// LENGTH_MILLIS`, and the plugin waits it before reporting `notListening`.
  /// A long value therefore leaves a long dead window after every utterance,
  /// during which the mic is not actually being recognized. Two seconds is
  /// enough for a natural pause between adhkar while keeping that gap short;
  /// the final result also ends the session immediately (see [_handleResult]).
  static const Duration _pauseFor = Duration(seconds: 2);

  VoiceCountStatus _status = VoiceCountStatus.idle;
  String _transcript = '';
  String? _message;
  bool _initialized = false;
  bool _wantListening = false;
  bool _starting = false;

  /// Last observed mic level (0..1), for far-field UI feedback.
  double _soundLevel = 0;
  DateTime? _lastLevelNotify;

  /// Last time the engine proved it was alive (status or result).
  DateTime _lastActivity = DateTime.now();

  Timer? _watchdogTimer;

  /// True between a successful `listen()` and the engine's end event.
  /// Calling `start()` on a browser recognizer that is still active throws
  /// `InvalidStateError`, so this blocks duplicate session starts.
  bool _sessionActive = false;
  int _dhikrIndex = 2;
  String? _localeId;
  void Function(int times)? _onCount;
  Timer? _restartTimer;
  Timer? _messageTimer;
  int _restartAttempts = 0;
  VoiceCountTracker _tracker = VoiceCountTracker(2);

  VoiceCountStatus get status => _status;
  String get transcript => _transcript;
  String? get message => _message;
  double get soundLevel => _soundLevel;
  bool get isListening => _status == VoiceCountStatus.listening;
  bool get isActive =>
      _status == VoiceCountStatus.listening ||
      _status == VoiceCountStatus.starting;

  VoiceCountStatus _failureStatus = VoiceCountStatus.unavailable;

  // ── Public API ────────────────────────────────────────────────

  /// Starts continuous listening. [onCount] is called with the number of
  /// repetitions recognized since the previous call.
  Future<void> start({
    required int dhikrIndex,
    required void Function(int times) onCount,
  }) async {
    _dhikrIndex = dhikrIndex;
    _onCount = onCount;
    _message = null;
    _transcript = '';
    _soundLevel = 0;
    _restartAttempts = 0;
    _lastActivity = DateTime.now();
    _wantListening = true;
    // One tracker for the whole mic-on period, not one per engine session:
    // a restart can happen mid-utterance (watchdog, engine recycle) and a
    // fresh tracker would count the tail of the same utterance twice.
    _tracker = VoiceCountTracker(
      dhikrIndex,
      anyDhikr: true,
      // The web plugin concatenates every phrase of the session into one
      // growing transcript; mobile recognizers report the current utterance.
      aggregateTranscripts: kIsWeb,
    );
    _startWatchdog();
    _set(VoiceCountStatus.starting);

    final ready = await _ensureReady();
    if (!ready || !_wantListening) {
      if (!ready) {
        // Unavailable / blocked: nothing can restart until the user fixes the
        // permission or device, so stop the watchdog instead of spinning.
        _wantListening = false;
        _watchdogTimer?.cancel();
        _watchdogTimer = null;
        _set(_failureStatus);
      }
      return;
    }
    await _startSession();
  }

  /// Stops listening. Safe to call at any time.
  Future<void> stop() async {
    _wantListening = false;
    _sessionActive = false;
    _restartTimer?.cancel();
    _restartTimer = null;
    _messageTimer?.cancel();
    _messageTimer = null;
    _watchdogTimer?.cancel();
    _watchdogTimer = null;
    _soundLevel = 0;
    _message = null;
    _transcript = '';
    try {
      if (_speech.isListening) await _speech.stop();
    } catch (_) {}
    if (_status != VoiceCountStatus.unavailable &&
        _status != VoiceCountStatus.denied) {
      _set(VoiceCountStatus.idle);
    }
  }

  /// One-shot test: listens once, returns what was heard and how many times
  /// the dhikr occurred in it.
  ///
  /// Finishes on the first final result, after ~1.2s of silence when only
  /// partial results arrive (the web never sends a final), or after 12s.
  Future<({String heard, int times})> listenOnce({
    required int dhikrIndex,
  }) async {
    _dhikrIndex = dhikrIndex;
    final ready = await _ensureReady();
    if (!ready) return (heard: '', times: 0);

    final completer = Completer<({String heard, int times})>();
    var heard = '';
    Timer? debounce;
    Timer? hardTimeout;

    void finish() {
      if (completer.isCompleted) return;
      debounce?.cancel();
      hardTimeout?.cancel();
      completer.complete((
        heard: heard,
        // Same rule as continuous mode: any supported dhikr counts, so the
        // test button keeps working when the chip is on another dhikr.
        times: VoiceDhikrMatcher.countAny(heard),
      ));
    }

    // No final result on the web: settle when the transcript stops growing.
    void settle() {
      debounce?.cancel();
      debounce = Timer(const Duration(milliseconds: 1200), () async {
        try {
          await _speech.stop();
        } catch (_) {}
        finish();
      });
    }

    try {
      await _speech.stop();
    } catch (_) {}

    hardTimeout = Timer(const Duration(seconds: 12), () async {
      try {
        await _speech.stop();
      } catch (_) {}
      finish();
    });

    try {
      await _speech.listen(
        onResult: (SpeechRecognitionResult result) {
          final text = result.recognizedWords.trim();
          if (text.isNotEmpty) {
            heard = text;
            settle();
          }
          if (result.finalResult) finish();
        },
        listenOptions: SpeechListenOptions(
          localeId: _localeId ?? _fallbackLocale,
          pauseFor: const Duration(seconds: 2),
          partialResults: true,
          cancelOnError: false,
          onDevice: false,
          listenMode: ListenMode.dictation,
          contextualPhrases: VoiceDhikrMatcher.biasPhrases(dhikrIndex),
        ),
      );
    } catch (_) {
      finish();
    }

    final value = await completer.future;
    debounce?.cancel();
    hardTimeout.cancel();
    // The one-shot test must not leave the recognizer (and the browser's
    // recording indicator) active behind the continuous session.
    try {
      await _speech.stop();
    } catch (_) {}
    return value;
  }

  @override
  void dispose() {
    _wantListening = false;
    _restartTimer?.cancel();
    _messageTimer?.cancel();
    _watchdogTimer?.cancel();
    try {
      _speech.cancel();
    } catch (_) {}
    super.dispose();
  }

  // ── Internals ─────────────────────────────────────────────────

  Future<bool> _ensureReady() async {
    if (_initialized) return _speech.isAvailable;
    try {
      final ok = await _speech.initialize(
        onStatus: _handleStatus,
        onError: _handleError,
        // Do not let the plugin synthesize a "final" result from the last
        // partial two seconds after a stop: we already count partials, and
        // the synthesized final would arrive during the *next* session.
        finalTimeout: const Duration(milliseconds: 1),
      );
      _initialized = ok;
      if (ok) {
        _localeId = await _resolveLocale();
        return true;
      }
      _failureStatus = VoiceCountStatus.unavailable;
      _message = 'التعرّف على الصوت غير متاح على هذا الجهاز.';
      return false;
    } catch (_) {
      // MissingPluginException on Windows/Linux or blocked browsers.
      _initialized = false;
      _failureStatus = VoiceCountStatus.unavailable;
      _message = 'العدّ الصوتي متاح على أندرويد وآيفون ومتصفح كروم.';
      return false;
    }
  }

  Future<String?> _resolveLocale() async {
    if (_localeId != null) return _localeId;
    if (kIsWeb) {
      // Web Speech starts on the browser UI language and `locales()` only
      // reports that one value, so probing it can never find Arabic. Ask for
      // Arabic directly.
      _localeId = _fallbackLocale;
      return _localeId;
    }
    try {
      final locales = await _speech.locales();
      for (final tag in _arabicLocales) {
        for (final l in locales) {
          if (l.localeId.toLowerCase() == tag.toLowerCase()) {
            _localeId = l.localeId;
            return _localeId;
          }
        }
      }
      for (final l in locales) {
        if (l.localeId.toLowerCase().startsWith('ar')) {
          _localeId = l.localeId;
          return _localeId;
        }
      }
    } catch (_) {}
    _localeId = _fallbackLocale;
    return _localeId;
  }

  Future<void> _startSession() async {
    if (!_wantListening || !_initialized) return;
    // A session is already running (e.g. a duplicate restart request, or a
    // one-shot test that has not finished yet).
    if (_starting || _sessionActive || _speech.isListening) {
      _sessionActive = true;
      _set(VoiceCountStatus.listening);
      return;
    }
    _starting = true;
    try {
      await _speech.listen(
        onResult: _handleResult,
        onSoundLevelChange: _handleSoundLevel,
        listenOptions: SpeechListenOptions(
          localeId: _localeId ?? _fallbackLocale,
          // No `listenFor`: keep listening until the engine recycles itself
          // (silence) or the user turns the mic off.
          pauseFor: _pauseFor,
          partialResults: true,
          cancelOnError: false,
          // Cloud recognition is more accurate than on-device for quiet /
          // far speech, so force the network path.
          onDevice: false,
          listenMode: ListenMode.dictation,
          // Bias the recognizer toward the dhikr wording (Android 13+ /
          // iOS). Substantially helps far-field accuracy; ignored elsewhere.
          contextualPhrases: VoiceDhikrMatcher.biasPhrases(_dhikrIndex),
        ),
      );
      _sessionActive = true;
      _lastActivity = DateTime.now();
      if (_wantListening) {
        _set(VoiceCountStatus.listening);
      }
    } catch (_) {
      _sessionActive = false;
      if (!_wantListening) return;
      // Calling start() on an already-active recognizer is not fatal.
      if (_speech.isListening) return;
      _restartAttempts++;
      // Never give up: the user asked for continuous counting. Back off
      // (capped) and keep trying until they switch the mic off.
      _message ??= 'تعذّر تشغيل المايك… هحاول تاني لوحدي.';
      _scheduleRestartIfNeeded(delay: _restartDelay());
    } finally {
      _starting = false;
    }
  }

  void _handleResult(SpeechRecognitionResult result) {
    // Late results can arrive after the user turned the mic off or after a
    // fatal error; they must not be counted.
    if (!_wantListening) return;
    final heard = result.recognizedWords.trim();
    if (heard.isEmpty) return;

    _transcript = heard;
    _lastActivity = DateTime.now();
    // Any result proves the session is alive: allow future restarts.
    _restartAttempts = 0;

    final added = _tracker.add(heard, finalResult: result.finalResult);
    if (added > 0) {
      _message = '✓ +$added';
      _clearMessageSoon();
      _onCount?.call(added);
    } else if (result.finalResult && _tracker.total == 0) {
      // A finalized utterance that counted nothing: explain why, once.
      _message = 'مش سامع الذكر بوضوح… ارفع صوتك شوية أو اقرب من المايك.';
      _clearMessageSoon();
    }

    if (result.finalResult && !kIsWeb) {
      // `onResults` means the recognizer has already stopped listening, but
      // the plugin reports `notListening` only after `pauseFor`. End the
      // session now so the next utterance is captured immediately instead of
      // being lost in that dead window.
      unawaited(_speech.stop().catchError((_) {}));
    }
    notifyListeners();
  }

  /// Counts are transient feedback, not a status line: clear the "✓ +N"
  /// after a moment so the mic hint comes back.
  void _clearMessageSoon() {
    _messageTimer?.cancel();
    _messageTimer = Timer(const Duration(milliseconds: 1400), () {
      if (!_wantListening) return;
      _message = null;
      notifyListeners();
    });
  }

  void _handleSoundLevel(double level) {
    // Throttle UI updates: the engine fires this many times per second.
    final clamped = level.clamp(0.0, 1.0).toDouble();
    _soundLevel = clamped;
    final now = DateTime.now();
    if (_lastLevelNotify != null &&
        now.difference(_lastLevelNotify!) < const Duration(milliseconds: 250)) {
      return;
    }
    _lastLevelNotify = now;
    if (_wantListening) notifyListeners();
  }

  /// Backoff for session restarts: fast when healthy, capped when the
  /// engine keeps failing — but never zero chance to retry.
  Duration _restartDelay() {
    final ms = 200 + _restartAttempts * 300;
    return Duration(milliseconds: ms.clamp(200, 3000));
  }

  /// Restarts recognition indefinitely until the user switches the mic off.
  /// The watchdog revives the session if the engine stalls silently (no
  /// status, no result, not listening) or if a restart was lost.
  void _startWatchdog() {
    _watchdogTimer?.cancel();
    _watchdogTimer = Timer.periodic(
      const Duration(seconds: 1),
      (timer) async {
        if (!_wantListening || _starting) return;
        if (!_speech.isListening) {
          _sessionActive = false;
          _tracker.markSessionBoundary();
          _set(VoiceCountStatus.starting);
          _scheduleRestartIfNeeded(delay: Duration.zero);
          return;
        }
        // Engine claims to listen but has produced nothing for much longer
        // than a normal pause. On the web the browser can keep a healthy
        // session idle indefinitely, so use a generous threshold; a real
        // stall is usually caught by the `isListening` check above.
        final idle = DateTime.now().difference(_lastActivity) >
            _pauseFor + const Duration(seconds: 30);
        if (idle) {
          _sessionActive = false;
          _tracker.markSessionBoundary();
          try {
            await _speech.cancel();
          } catch (_) {}
          _scheduleRestartIfNeeded(
            delay: const Duration(milliseconds: 250),
          );
        }
      },
    );
  }

  void _handleStatus(String status) {
    if (!_wantListening) return;
    if (status == 'listening') {
      _restartAttempts = 0;
      _lastActivity = DateTime.now();
      // A stale warning from a previous failed session must not hide the
      // "I can hear you" hint once the engine is healthy again. Count
      // feedback ("✓ +N") is left alone; it clears itself.
      if (_message != null && !_message!.startsWith('✓')) _message = null;
      _set(VoiceCountStatus.listening);
    } else if (status == 'done' ||
        status == 'notListening' ||
        status == 'doneNoResult') {
      // The engine ended this session; a fresh `listen()` is allowed now.
      // Restart immediately: every millisecond of gap is speech we can miss.
      _sessionActive = false;
      // The next result belongs to a new utterance even if it looks exactly
      // like the last one.
      _tracker.markSessionBoundary();
      _scheduleRestartIfNeeded(delay: Duration.zero);
    }
  }

  void _handleError(SpeechRecognitionError error) {
    if (!_wantListening) return;
    final code = error.errorMsg.toLowerCase();

    // Silence / no match: recycle quietly.
    if (code.contains('no_match') ||
        code.contains('no-speech') ||
        code.contains('speech_timeout') ||
        code == 'aborted') {
      _tracker.markSessionBoundary();
      _scheduleRestartIfNeeded(delay: const Duration(milliseconds: 200));
      return;
    }

    if (code.contains('network')) {
      // Transient: the connection may return. Keep retrying.
      _message = 'الإنترنت ضعيف… هحاول تاني لوحدي.';
      _tracker.markSessionBoundary();
      _scheduleRestartIfNeeded(delay: _restartDelay());
      return;
    }

    if (code.contains('permission') ||
        code == 'not-allowed' ||
        code == 'service-not-allowed') {
      _message = 'لازم تسمح للمتصفح/التطبيق باستخدام المايك.';
      _stopWith(VoiceCountStatus.denied);
      return;
    }

    if (code.contains('language_not_available') ||
        code.contains('language_unavailable') ||
        code == 'language-not-supported') {
      _message =
          'التعرّف على العربي مش متاح على الجهاز ده — ثبّت اللغة العربية أو جرّب كروم.';
      _stopWith(VoiceCountStatus.unavailable);
      return;
    }

    if (code == 'audio-capture' || code.contains('audio_error')) {
      // No usable mic right now (unplugged, busy, device changed). Keep
      // retrying — the user may fix it without restarting the app.
      _message = 'مش لاقي مايك شغّال — وصّل مايك وجرّب تاني.';
      _tracker.markSessionBoundary();
      _scheduleRestartIfNeeded(delay: _restartDelay());
      return;
    }

    if (error.permanent) {
      _message = 'توقّف المايك: ${error.errorMsg}';
      _stopWith(VoiceCountStatus.error);
      return;
    }

    _tracker.markSessionBoundary();
    _scheduleRestartIfNeeded(delay: const Duration(milliseconds: 300));
  }

  void _scheduleRestartIfNeeded({Duration delay = Duration.zero}) {
    if (!_wantListening || !_initialized) return;
    _restartTimer?.cancel();
    _restartTimer = Timer(delay, () async {
      if (!_wantListening || !_initialized) return;
      await _startSession();
    });
  }

  void _stopWith(VoiceCountStatus status) {
    _wantListening = false;
    _sessionActive = false;
    _restartTimer?.cancel();
    _restartTimer = null;
    _watchdogTimer?.cancel();
    _watchdogTimer = null;
    // Release the microphone so the browser stops showing the recording dot.
    try {
      _speech.cancel();
    } catch (_) {}
    _set(status);
  }

  void _set(VoiceCountStatus status) {
    _status = status;
    notifyListeners();
  }
}
