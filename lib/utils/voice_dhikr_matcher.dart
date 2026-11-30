/// Arabic voice matching for the tasbeeh.
///
/// Speech recognizers return wildly different spellings for the same
/// dhikr (diacritics, hamza forms, joined words, extra words). This
/// matcher normalizes both sides and counts how many times a dhikr was
/// actually said inside one finalized utterance.
class VoiceDhikrMatcher {
  const VoiceDhikrMatcher._();

  /// Spoken variants per dhikr index — normalized and space-free.
  /// Index matches [TasbeehService.dhikrOptions].
  static const Map<int, List<String>> _variants = {
    // أستغفر الله
    0: [
      'استغفرالله',
      'استغفراللهربي',
      'استغفراللهالعظيم',
      'استغفرلله',
      'استغفر',
    ],
    // اللهم صلِّ على محمد
    1: [
      'اللهمصلعليمحمد',
      'اللهمصلىعليمحمد',
      'اللهمصلعلىمحمد',
      'صلىاللهعليمحمد',
      'صلاللهعليمحمد',
      'صلىاللهعلىمحمد',
      'اللهمصلعلىسيدنامحمد',
    ],
    // سبحان الله
    2: [
      'سبحانالله',
      'سبحاناللهوبحمده',
      'سبحاناللهالعظيم',
      'سبحاناللهوبحمدهسبحاناللهالعظيم',
      'سبحان',
    ],
    // الحمد لله
    3: [
      'الحمدلله',
      'الحمدللهربالعالمين',
      'الحمدللهعلىكلحال',
      'الحمد',
    ],
    // الله أكبر
    4: [
      'اللهكبر',
      'اللهاكبر',
      'اللهواكبر',
      'اللهواكبروللهالحمد',
    ],
    // لا إله إلا الله
    5: [
      'لاالهالاالله',
      'لاالهالااللهوحدهلاشريكله',
      'لاالهالااللهالملكالحقالمبين',
      'لاالهالا',
    ],
  };

  /// Spaced phrases to bias Android (API 33+) and iOS recognition toward
  /// the dhikr. Improves accuracy for quiet/far speech; ignored elsewhere.
  static const Map<int, List<String>> _biasPhrases = {
    0: ['أستغفر الله', 'استغفر الله', 'أستغفر الله ربي', 'أستغفر الله العظيم'],
    1: [
      'اللهم صل على محمد',
      'اللهم صلي على محمد',
      'صلى الله على محمد',
      'صل الله على محمد'
    ],
    2: ['سبحان الله', 'سبحان الله وبحمده', 'سبحان الله العظيم'],
    3: ['الحمد لله', 'الحمد لله رب العالمين', 'الحمد لله على كل حال'],
    4: ['الله أكبر', 'الله اكبر', 'الله أكبر ولله الحمد'],
    5: [
      'لا إله إلا الله',
      'لا اله الا الله',
      'لا إله إلا الله وحده لا شريك له'
    ],
  };

  /// Phrases to feed the recognizer as domain hints for [dhikrIndex].
  static List<String> biasPhrases(int dhikrIndex) =>
      _biasPhrases[dhikrIndex] ?? const [];

  /// Strips diacritics/tatweel, unifies letter forms and keeps Arabic
  /// letters only, then collapses whitespace.
  static String normalize(String input) {
    var s = input;
    // Diacritics, sukun, dagger alif, tatweel (full harakat range).
    s = s.replaceAll(RegExp(r'[\u064B-\u065F\u0670\u0640]'), '');
    // Alef forms.
    s = s.replaceAll(RegExp(r'[أإآٱ]'), 'ا');
    // Alef maqsura / hamza on ya & waw.
    s = s.replaceAll('ى', 'ي');
    s = s.replaceAll('ئ', 'ي');
    s = s.replaceAll('ؤ', 'و');
    s = s.replaceAll('ٓ', '');
    // Taa marbuta reads as haa in most recitations.
    s = s.replaceAll('ة', 'ه');
    // Punctuation and anything not an Arabic letter/space.
    s = s.replaceAll(RegExp(r'[^\u0621-\u064A\s]'), ' ');
    // Collapse whitespace.
    s = s.replaceAll(RegExp(r'\s+'), ' ').trim();
    return s;
  }

  /// Space-free normalized text — ASR sometimes joins or splits words
  /// differently than the written phrase.
  static String compact(String input) => normalize(input).replaceAll(' ', '');

  /// How many times the dhikr was said in [transcript].
  ///
  /// Counts the best matching variant (longest phrase wins so
  /// “سبحان الله وبحمده” is not double counted as the shorter one).
  static int count(String transcript, int dhikrIndex) {
    final text = compact(transcript);
    if (text.isEmpty) return 0;
    final list = _variants[dhikrIndex];
    if (list == null) return 0;
    var best = 0;
    for (final variant in list) {
      if (variant.isEmpty) continue;
      final n = _countNonOverlapping(text, variant);
      if (n > best) best = n;
    }
    if (best > 0) return best;
    // Far / noisy speech often produces a 1–2 letter recognition error
    // (e.g. «سحبان الله» for «سبحان الله»). Fall back to approximate
    // matching so a quiet repetition is never silently missed.
    for (final variant in list) {
      if (variant.isEmpty || variant.length < 5) continue;
      final allowed = variant.length >= 9 ? 2 : 1;
      final n = _countFuzzy(text, variant, allowed);
      if (n > best) best = n;
    }
    return best;
  }

  /// How many dhikr repetitions were said in [transcript], accepting **any**
  /// of the six supported adhkar rather than only the selected one.
  ///
  /// Counts are summed because the variants are distinct phrases: saying
  /// «سبحان الله» then «أستغفر الله» is two repetitions, whichever dhikr the
  /// tasbeeh chip happens to show. This is what keeps the counter moving when
  /// the user forgets to switch the chip.
  static int countAny(String transcript) {
    final text = compact(transcript);
    if (text.isEmpty) return 0;
    var total = 0;
    for (final index in _variants.keys) {
      total += count(text, index);
    }
    return total;
  }

  static int _countNonOverlapping(String haystack, String needle) {
    var count = 0;
    var from = 0;
    while (true) {
      final i = haystack.indexOf(needle, from);
      if (i < 0) break;
      count++;
      from = i + needle.length;
    }
    return count;
  }

  /// Approximate occurrence count for noisy transcripts: finds windows
  /// whose edit distance to [needle] is within [maxDistance].
  static int _countFuzzy(String haystack, String needle, int maxDistance) {
    var count = 0;
    var from = 0;
    final needleLen = needle.length;
    while (from < haystack.length) {
      var bestIndex = -1;
      var bestDist = maxDistance + 1;
      var bestLen = needleLen;
      for (var windowLen = needleLen - maxDistance;
          windowLen <= needleLen + maxDistance;
          windowLen++) {
        if (windowLen <= 0) continue;
        for (var i = from; i + windowLen <= haystack.length; i++) {
          final window = haystack.substring(i, i + windowLen);
          final dist = _editDistanceAtMost(window, needle, maxDistance);
          if (dist != null && dist < bestDist) {
            bestDist = dist;
            bestIndex = i;
            bestLen = windowLen;
            if (dist == 0) break;
          }
        }
        if (bestDist == 0) break;
      }
      if (bestIndex < 0) break;
      count++;
      from = bestIndex + bestLen;
    }
    return count;
  }

  /// Levenshtein distance, returning `null` when it exceeds [atMost].
  /// Early-exits as soon as the minimal possible distance is exceeded
  /// that budget, so long windows stay fast.
  static int? _editDistanceAtMost(String a, String b, int atMost) {
    if ((a.length - b.length).abs() > atMost) return null;
    var prev = List<int>.generate(b.length + 1, (j) => j);
    var cur = List<int>.filled(b.length + 1, 0);
    for (var i = 1; i <= a.length; i++) {
      cur[0] = i;
      var rowMin = cur[0];
      for (var j = 1; j <= b.length; j++) {
        final cost = a.codeUnitAt(i - 1) == b.codeUnitAt(j - 1) ? 0 : 1;
        var v = prev[j] + 1;
        final del = cur[j - 1] + 1;
        if (del < v) v = del;
        final sub = prev[j - 1] + cost;
        if (sub < v) v = sub;
        cur[j] = v;
        if (v < rowMin) rowMin = v;
      }
      if (rowMin > atMost) return null;
      final tmp = prev;
      prev = cur;
      cur = tmp;
    }
    final d = prev[b.length];
    return d <= atMost ? d : null;
  }

  /// Does [transcript] contain any known dhikr? Returns its index/score
  /// so the UI can tell the user what was heard when it was not the
  /// currently selected dhikr.
  static MapEntry<int, int>? detect(String transcript) {
    MapEntry<int, int>? best;
    for (final entry in _variants.keys) {
      final n = count(transcript, entry);
      if (n <= 0) continue;
      if (best == null || n > best.value) best = MapEntry(entry, n);
    }
    return best;
  }

  /// Human readable variants for UI hints.
  static List<String> hints(int dhikrIndex) => _variants[dhikrIndex] ?? const [];
}

/// Turns the transcript stream of one listening session into a stream of
/// increments — "how many repetitions were said *since last time*".
///
/// Why this exists: speech engines report the same utterance several times,
/// and their transcripts are not consistent across platforms:
///
///  * **Web** (Web Speech API): the plugin aggregates every phrase of the
///    session into one growing string, so the same utterance arrives as
///    `سبحان` → `سبحان الله` → `سبحان الله سبحان الله`.
///  * **Android**: `onPartialResults` reports the *current* utterance only, so
///    the transcript drops back to a short phrase for every new repetition.
///
/// The previous implementation assumed a single monotonically growing
/// transcript and remembered the highest count seen for the whole session.
/// That worked in the browser but silently ignored every repetition after the
/// first on Android: the second `استغفر الله` produced the same count as the
/// first, so the delta was zero and the counter froze.
///
/// This tracker is utterance-aware instead:
///  * a transcript that **extends** the previous one belongs to the same
///    utterance (growing partial, or the web's cumulative transcript), so only
///    the difference is emitted;
///  * a **final** result closes the utterance on mobile, so the next result is
///    counted as a new repetition even when it is word-for-word identical;
///  * the service calls [markSessionBoundary] whenever a recognizer session
///    ends, so a restart can never swallow the first repetition of the next
///    session (the exact bug that froze the counter after one count);
///  * a rapid rewrite of the same utterance never double counts;
///  * per-update increments are capped so a wild transcript cannot add a
///    hundred counts at once.
class VoiceCountTracker {
  VoiceCountTracker(
    this.dhikrIndex, {
    this.anyDhikr = false,
    this.aggregateTranscripts = false,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  /// Which dhikr is being counted, see [VoiceDhikrMatcher.count].
  final int dhikrIndex;

  /// Count any supported dhikr, not just [dhikrIndex].
  final bool anyDhikr;

  /// True on the web, where `speech_to_text` concatenates every phrase of the
  /// session into one growing transcript. Mobile recognizers report the
  /// current utterance only.
  final bool aggregateTranscripts;

  final DateTime Function() _clock;

  /// Window in which a rewritten (non-prefix) transcript is still the same
  /// utterance, e.g. the engine replacing its own hypothesis.
  static const Duration _rewriteWindow = Duration(milliseconds: 450);

  /// Hard cap per update: protects the counter from a runaway transcript.
  static const int _maxDelta = 10;

  int _total = 0;
  String? _lastText;
  DateTime? _lastAt;
  bool _lastWasFinal = false;
  bool _boundary = false;
  int _utteranceCounted = 0;

  /// Repetitions already reported for this session.
  int get total => _total;

  /// Marks the end of a recognizer session (done / notListening / error /
  /// forced restart). The next result belongs to a new utterance even if its
  /// transcript happens to look like the previous one, which is exactly the
  /// case that used to freeze the counter after the first repetition.
  void markSessionBoundary() => _boundary = true;

  /// Feeds a (partial or final) transcript and returns how many new
  /// repetitions should be added to the counter. Returns 0 when the
  /// transcript adds nothing new.
  int add(String transcript, {bool finalResult = false}) {
    final text = VoiceDhikrMatcher.compact(transcript);
    if (text.isEmpty) return 0;

    final now = _clock();
    var previous = _lastText;
    final elapsed =
        _lastAt == null ? const Duration(days: 1) : now.difference(_lastAt!);

    if (_boundary) {
      _boundary = false;
      // A final that closes the utterance we were already counting can arrive
      // just after the session-end status; it must not be counted again. If
      // the previous result was itself a final, the utterance is already
      // closed, so a final after the boundary belongs to the new session.
      final lateFinal = finalResult &&
          !_lastWasFinal &&
          previous != null &&
          (text == previous || text.startsWith(previous));
      if (!lateFinal) {
        previous = null;
        _utteranceCounted = 0;
        _lastWasFinal = false;
      }
    }

    final bool sameUtterance;
    if (previous == null) {
      sameUtterance = false;
    } else if (_lastWasFinal && !aggregateTranscripts) {
      // A final result closes the utterance on mobile. Anything after it is a
      // new utterance — even an identical transcript — unless it is a
      // duplicate of that same final.
      sameUtterance = finalResult && text == previous;
    } else if (text == previous || text.startsWith(previous)) {
      // Growing partial (mobile) or cumulative session transcript (web):
      // the same utterance, only the difference is new.
      sameUtterance = true;
    } else if (elapsed < _rewriteWindow) {
      // The engine replaced its own hypothesis mid-utterance.
      sameUtterance = true;
    } else {
      sameUtterance = false;
    }

    if (!sameUtterance) _utteranceCounted = 0;

    final seen = _count(text);
    var added = seen - _utteranceCounted;
    if (added < 0) added = 0;
    if (added > _maxDelta) added = _maxDelta;
    if (seen > _utteranceCounted) _utteranceCounted = seen;

    _lastText = text;
    _lastAt = now;
    _lastWasFinal = finalResult;
    _total += added;
    return added;
  }

  int _count(String text) => anyDhikr
      ? VoiceDhikrMatcher.countAny(text)
      : VoiceDhikrMatcher.count(text, dhikrIndex);

  /// Starts a fresh listening session.
  void reset() {
    _total = 0;
    _lastText = null;
    _lastAt = null;
    _lastWasFinal = false;
    _boundary = false;
    _utteranceCounted = 0;
  }
}
