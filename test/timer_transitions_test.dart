import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:pomodoro_app/services/database_service.dart';
import 'package:pomodoro_app/services/session_manager.dart';
import 'package:pomodoro_app/services/timer_service.dart';

// Regression coverage for the focus -> break state machine.
//
// Bugs pinned here:
//
// * Skipping a focus session used to grant a *long* break whenever
//   `_sessionCount % longBreakInterval == 0`. On a fresh install the count is 0
//   (`0 % 4 == 0`), so skipping the very first focus session dropped the user
//   into an unearned 15-minute long break; the same happened on any skip
//   landing on a multiple of the interval.
// * `start()`/`skip()` during the completion write raced the trailing
//   `_switchMode()`: the in-flight completion would rewrite the mode and
//   duration of the session that had just been started.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // audioplayers constructs AudioPlayer statics eagerly when AudioService is
  // touched (TimerService.dispose). Mock the channels like widget_test does.
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  for (final channel in const [
    'xyz.luan/audioplayers.global',
    'xyz.luan/audioplayers',
    'xyz.luan/audioplayers.texture',
  ]) {
    messenger.setMockMethodCallHandler(
      MethodChannel(channel),
      (call) async => null,
    );
  }

  late Directory tempDir;

  setUpAll(() async {
    tempDir = await Directory.systemTemp.createTemp('pomodoro_timer_test');
    await DatabaseService.init(hivePath: tempDir.path);
  });

  tearDownAll(() async {
    // Bound the await: a leaked FakeAsync zone can hang Hive's real file I/O.
    await Hive.close()
        .timeout(const Duration(seconds: 5), onTimeout: () => <void>[]);
    if (tempDir.existsSync()) {
      try {
        tempDir.deleteSync(recursive: true);
      } catch (_) {}
    }
  });

  setUp(() async {
    // Every test starts from a clean, deterministic settings slate.
    await DatabaseService.setSetting('countdownActive', false);
    await DatabaseService.setSetting('stopwatchActive', false);
    await DatabaseService.setSetting('smCompletionPending', false);
    await DatabaseService.setSetting('smCompletionDataJson', '');
    await DatabaseService.setSetting('sessionCount', 0);
    await DatabaseService.setSetting('longBreakInterval', 4);
    await DatabaseService.setSetting('focusDuration', 1500);
    await DatabaseService.setSetting('shortBreakDuration', 300);
    await DatabaseService.setSetting('longBreakDuration', 900);
  });

  /// `_completeSession` is deliberately fired without awaiting by its callers,
  /// so give the real Hive write (temp dir, not memory) an event-loop turn.
  Future<void> drainCompletion() async {
    await Future<void>.delayed(const Duration(milliseconds: 400));
  }

  int sessionCount() =>
      DatabaseService.getSetting('sessionCount', defaultValue: 0) as int;

  test('skipping the very first focus session gives a SHORT break', () async {
    final svc = TimerService(SessionManager());
    svc.setMode(TimerMode.focus);
    svc.start();
    await Future<void>.delayed(const Duration(milliseconds: 50));

    svc.skip();
    await drainCompletion();

    expect(
      svc.mode,
      TimerMode.shortBreak,
      reason: 'a skipped session never earns a long break (count 0 % 4 == 0)',
    );
    expect(
      sessionCount(),
      0,
      reason: 'skipping must not advance the pomodoro counter',
    );
    expect(svc.running, isFalse);
    svc.dispose();
  });

  test('skipping at a multiple of the interval still gives a short break',
      () async {
    await DatabaseService.setSetting('sessionCount', 4);
    final svc = TimerService(SessionManager()); // reads the persisted count
    expect(svc.sessionCount, 4);

    svc.setMode(TimerMode.focus);
    svc.start();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    svc.skip();
    await drainCompletion();

    expect(svc.mode, TimerMode.shortBreak);
    expect(sessionCount(), 4, reason: 'the skip must not bump the counter');
    svc.dispose();
  });

  test('a completed focus session on the milestone earns the long break',
      () async {
    await DatabaseService.setSetting('sessionCount', 3);
    final svc = TimerService(SessionManager());
    expect(svc.sessionCount, 3);

    svc.setMode(TimerMode.focus);
    svc.setDurationSeconds(TimerMode.focus, 1);
    svc.start();
    // Completion is decided by wall-clock time, so let the duration elapse.
    await Future<void>.delayed(const Duration(milliseconds: 2500));
    await drainCompletion();

    expect(svc.running, isFalse);
    expect(sessionCount(), 4, reason: 'a completed focus session counts');
    expect(
      svc.mode,
      TimerMode.longBreak,
      reason: '4 % 4 == 0 on a completed session earns the long break',
    );
    svc.dispose();
  });

  test('start() is ignored while the completion write is still in flight',
      () async {
    final svc = TimerService(SessionManager());
    svc.setMode(TimerMode.focus);
    svc.start();
    await Future<void>.delayed(const Duration(milliseconds: 50));

    svc.skip(); // _completing = true; Hive write in flight
    svc.start(); // must be refused, otherwise it races the trailing _switchMode()

    expect(
      svc.running,
      isFalse,
      reason: 'a tap during the completion write must not start a session',
    );

    await drainCompletion();
    expect(svc.running, isFalse);
    svc.dispose();
  });

  test('skip() is not re-entrant during the completion write', () async {
    final svc = TimerService(SessionManager());
    svc.setMode(TimerMode.focus);
    svc.start();
    await Future<void>.delayed(const Duration(milliseconds: 50));

    svc.skip();
    svc.skip(); // second tap must be swallowed
    await drainCompletion();

    // A double skip used to be able to produce two session rows/counter bumps.
    expect(svc.mode, TimerMode.shortBreak);
    expect(sessionCount(), 0);
    svc.dispose();
  });
}
