import 'dart:async';

import 'package:test/test.dart';

import 'package:media_kit/src/player/native/player/ohos_playback_guard.dart';

/// Records everything the guard asks the player to do.
class _Recorder {
  final List<List<String>> commands = [];
  final List<MapEntry<String, String>> writes = [];
  final List<String> logs = [];
  int seekRecovered = 0;

  Future<void> command(List<String> args) async => commands.add(args);
  Future<void> setProperty(String name, String value) async =>
      writes.add(MapEntry(name, value));
  void log(String message) => logs.add(message);

  /// Positions targeted by the seeks that were issued.
  List<String> get seeks => commands
      .where((command) => command.isNotEmpty && command.first == 'seek')
      .map((command) => command[1])
      .toList();

  /// Values written to [name], in order.
  List<String> written(String name) => writes
      .where((write) => write.key == name)
      .map((write) => write.value)
      .toList();
}

/// A snapshot for a video-with-audio stream that plays normally.
OhosPlaybackSnapshot _snapshot({
  bool idle = false,
  bool playing = true,
  bool completed = false,
  Duration position = const Duration(seconds: 10),
  Duration duration = const Duration(minutes: 10),
  bool eofReached = false,
  bool pausedForCache = false,
  String audioOutput = 'ohaudio',
  bool videoOutputIsPlaceholder = false,
  bool videoConfigured = true,
  bool hasAudio = true,
  bool hasVideo = true,
  String audioSelected = '1',
  String videoSelected = '1',
}) =>
    OhosPlaybackSnapshot(
      idle: idle,
      playing: playing,
      completed: completed,
      position: position,
      duration: duration,
      eofReached: eofReached,
      pausedForCache: pausedForCache,
      audioOutput: audioOutput,
      videoOutputIsPlaceholder: videoOutputIsPlaceholder,
      videoConfigured: videoConfigured,
      hasAudio: hasAudio,
      hasVideo: hasVideo,
      audioSelected: audioSelected,
      videoSelected: videoSelected,
    );

/// Drives the guard with a clock that advances once per tick, so backoff is
/// observable without the test waiting for it.
class _Harness {
  _Harness({
    this.audioChosen = false,
    this.videoChosen = false,
  }) {
    guard = OhosPlaybackGuard(
      snapshot: () => current,
      command: recorder.command,
      setProperty: recorder.setProperty,
      log: recorder.log,
      audioChosenByUser: () => audioChosen,
      videoChosenByUser: () => videoChosen,
      disposed: () => false,
      onSeekRecovered: () => recorder.seekRecovered++,
      tick: const Duration(seconds: 2),
      now: () => clock,
    );
  }

  final bool audioChosen;
  final bool videoChosen;

  late final OhosPlaybackGuard guard;
  final _Recorder recorder = _Recorder();

  /// State reported to the guard on the next tick.
  OhosPlaybackSnapshot current = _snapshot();

  DateTime clock = DateTime(2026, 1, 1, 12);

  /// Runs [ticks] checks with [snapshot] reported each time.
  Future<void> run(OhosPlaybackSnapshot snapshot, int ticks) async {
    current = snapshot;
    for (int i = 0; i < ticks; i++) {
      await guard.debugTick();
      clock = clock.add(const Duration(seconds: 2));
    }
  }
}

void main() {
  group('healthy playback', () {
    test('does nothing while the position advances', () async {
      final harness = _Harness();
      for (int i = 0; i < 12; i++) {
        await harness.run(_snapshot(position: Duration(seconds: 10 + i)), 1);
      }
      expect(harness.recorder.commands, isEmpty);
      expect(harness.recorder.writes, isEmpty);
    });

    test('does nothing in the idle state', () async {
      final harness = _Harness();
      await harness.run(_snapshot(idle: true), 12);
      expect(harness.recorder.commands, isEmpty);
      expect(harness.recorder.writes, isEmpty);
    });

    test('does nothing while the caller has paused', () async {
      final harness = _Harness();
      await harness.run(
        _snapshot(playing: false, position: const Duration(seconds: 30)),
        12,
      );
      expect(harness.recorder.commands, isEmpty);
    });

    test('does nothing while the cache is buffering', () async {
      final harness = _Harness();
      await harness.run(
        _snapshot(pausedForCache: true, position: const Duration(seconds: 30)),
        12,
      );
      expect(harness.recorder.commands, isEmpty);
    });
  });

  group('audio recovery', () {
    test('reselects a dropped audio track through an intermediate "no"',
        () async {
      // mpv stores "auto" in the track option when it drops a track, so a
      // single write of "auto" is silently ignored by the option layer; the
      // write has to change the stored value to take effect.
      final harness = _Harness();
      await harness.run(
        _snapshot(
          position: const Duration(seconds: 30),
          audioOutput: '',
          audioSelected: 'no',
        ),
        6,
      );
      // Exactly the two-step sequence, then it backs off and repeats.
      expect(harness.recorder.written('aid').take(2), ['no', 'auto']);
    });

    test('reloads instead when an audio output survived the track loss',
        () async {
      final harness = _Harness();
      await harness.run(
        _snapshot(
          position: const Duration(seconds: 30),
          audioOutput: 'ohaudio',
          audioSelected: 'no',
        ),
        6,
      );
      expect(harness.recorder.commands.first, ['ao-reload']);
      expect(harness.recorder.written('aid'), isEmpty);
    });

    test('never touches a media without an audio track', () async {
      final harness = _Harness();
      await harness.run(
        _snapshot(
          position: const Duration(seconds: 30),
          audioOutput: '',
          hasAudio: false,
          audioSelected: 'no',
        ),
        12,
      );
      expect(harness.recorder.written('aid'), isEmpty);
    });

    test('never overrides an audio track the caller selected', () async {
      final harness = _Harness(audioChosen: true);
      await harness.run(
        _snapshot(
          position: const Duration(seconds: 30),
          audioOutput: '',
          audioSelected: 'no',
        ),
        12,
      );
      expect(harness.recorder.written('aid'), isEmpty);
    });

    test('reloads an output that fell back to the null driver', () async {
      final harness = _Harness();
      await harness.run(
        _snapshot(position: const Duration(seconds: 30), audioOutput: 'null'),
        6,
      );
      expect(harness.recorder.commands.first, ['ao-reload']);
    });

    test('never reloads the null driver for a media without audio', () async {
      final harness = _Harness();
      await harness.run(
        _snapshot(
          position: const Duration(seconds: 30),
          audioOutput: 'null',
          hasAudio: false,
        ),
        12,
      );
      // The position not moving may still be repaired with a seek; what must
      // never happen is the audio output being reloaded for audio that is not
      // there.
      expect(harness.recorder.commands.where((c) => c.first == 'ao-reload'),
          isEmpty);
    });
  });

  group('video recovery', () {
    test('reselects a dropped video track through an intermediate "no"',
        () async {
      final harness = _Harness();
      await harness.run(
        _snapshot(
          position: const Duration(seconds: 30),
          videoOutputIsPlaceholder: true,
        ),
        6,
      );
      expect(harness.recorder.written('vid').take(2), ['no', 'auto']);
    });

    test('treats an unconfigured output the same way', () async {
      final harness = _Harness();
      await harness.run(
        _snapshot(
          position: const Duration(seconds: 30),
          videoConfigured: false,
        ),
        6,
      );
      expect(harness.recorder.written('vid').take(2), ['no', 'auto']);
    });

    test('never touches a media without a video track', () async {
      // The pure-audio case: the output legitimately runs on mpv's placeholder
      // window, so reselecting a video track would be wrong.
      final harness = _Harness();
      await harness.run(
        _snapshot(
          position: const Duration(seconds: 30),
          hasVideo: false,
          videoOutputIsPlaceholder: true,
          videoSelected: 'no',
        ),
        12,
      );
      expect(harness.recorder.written('vid'), isEmpty);
    });

    test('never overrides a video track the caller selected', () async {
      final harness = _Harness(videoChosen: true);
      await harness.run(
        _snapshot(
          position: const Duration(seconds: 30),
          videoOutputIsPlaceholder: true,
        ),
        12,
      );
      expect(harness.recorder.written('vid'), isEmpty);
    });

    test('waits before repairing what may be a normal start', () async {
      // The placeholder output and an unconfigured one are both briefly true
      // during a normal start; acting immediately would restart video on every
      // open.
      final harness = _Harness();
      await harness.run(_snapshot(videoConfigured: false), 2);
      expect(harness.recorder.written('vid'), isEmpty);
    });
  });

  group('end of file recovery', () {
    test('seeks back from an end of file that arrives early', () async {
      final harness = _Harness();
      await harness.run(
        _snapshot(
          playing: false,
          completed: true,
          position: const Duration(seconds: 120),
          duration: const Duration(minutes: 10),
          eofReached: true,
        ),
        3,
      );
      expect(harness.recorder.seeks, ['120.000']);
      expect(harness.recorder.seekRecovered, 1);
    });

    test('does not fight a media that really ended', () async {
      final harness = _Harness();
      await harness.run(
        _snapshot(
          playing: false,
          completed: true,
          position: const Duration(minutes: 10),
          duration: const Duration(minutes: 10),
          eofReached: true,
        ),
        12,
      );
      expect(harness.recorder.commands, isEmpty);
      expect(harness.recorder.seekRecovered, 0);
    });

    test('does not seek when the duration is unknown', () async {
      // Live streams report no duration; an end of file there is not early.
      final harness = _Harness();
      await harness.run(
        _snapshot(
          playing: false,
          completed: true,
          position: const Duration(seconds: 120),
          duration: Duration.zero,
          eofReached: true,
        ),
        12,
      );
      expect(harness.recorder.commands, isEmpty);
    });
  });

  group('stall recovery', () {
    test('seeks in place when the position stops moving', () async {
      final harness = _Harness();
      await harness.run(
        _snapshot(position: const Duration(seconds: 30)),
        14,
      );
      expect(harness.recorder.seeks, isNotEmpty);
      expect(harness.recorder.seeks.first, '30.000');
    });

    test('backs off instead of spinning', () async {
      final harness = _Harness();
      // Four minutes of ticks.
      await harness.run(_snapshot(position: const Duration(seconds: 30)), 120);
      final int seeks = harness.recorder.seeks.length;
      expect(seeks, greaterThan(1));
      expect(seeks, lessThan(10));
    });

    test('keeps retrying past the old three-attempt cap', () async {
      final harness = _Harness();
      // The previous fixed cap gave up after ~40s, long before a user returns
      // from a backgrounded app.
      await harness.run(_snapshot(position: const Duration(seconds: 30)), 300);
      expect(harness.recorder.seeks.length, greaterThan(3));
    });

    test('does not treat an unknown position as a stall', () async {
      final harness = _Harness();
      await harness.run(
        _snapshot(position: Duration.zero, duration: Duration.zero),
        14,
      );
      expect(harness.recorder.commands, isEmpty);
    });

    test('resumes the budget when the app returns to the foreground', () async {
      final harness = _Harness();
      await harness.run(_snapshot(position: const Duration(seconds: 30)), 60);
      final int before = harness.recorder.seeks.length;
      harness.guard.resume();
      await harness.run(_snapshot(position: const Duration(seconds: 30)), 30);
      expect(harness.recorder.seeks.length, greaterThan(before));
    });
  });
}
