import 'dart:async';

import 'package:test/test.dart';

import 'package:media_kit/src/player/native/player/ohos_playback_guard.dart';

/// Records everything the guard asks the player to do.
class _Recorder {
  final List<List<String>> commands = [];
  final Map<String, String> properties = {};
  final List<String> logs = [];
  int seekRecovered = 0;

  Future<void> command(List<String> args) async => commands.add(args);
  Future<void> setProperty(String name, String value) async =>
      properties[name] = value;
  void log(String message) => logs.add(message);

  /// Commands that are a seek, with the position they target.
  List<String> get seeks => commands
      .where((command) => command.isNotEmpty && command.first == 'seek')
      .map((command) => command[1])
      .toList();
}

/// A snapshot with sane defaults for a file that is playing normally.
OhosPlaybackSnapshot _snapshot({
  bool idle = false,
  bool playing = true,
  bool completed = false,
  Duration position = const Duration(seconds: 10),
  Duration duration = const Duration(minutes: 10),
  bool eofReached = false,
  bool pausedForCache = false,
  String audioOutput = 'ohaudio',
  bool voConfigured = true,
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
      voConfigured: voConfigured,
      hasAudio: hasAudio,
      hasVideo: hasVideo,
      audioSelected: audioSelected,
      videoSelected: videoSelected,
    );

void main() {
  /// Runs the guard against [snapshots] for one tick each, in order.
  Future<_Recorder> run(
    List<OhosPlaybackSnapshot> snapshots, {
    bool audioChosen = false,
    bool videoChosen = false,
  }) async {
    final recorder = _Recorder();
    var index = 0;
    final guard = OhosPlaybackGuard(
      snapshot: () =>
          snapshots[index < snapshots.length ? index : snapshots.length - 1],
      command: recorder.command,
      setProperty: recorder.setProperty,
      log: recorder.log,
      audioChosenByUser: () => audioChosen,
      videoChosenByUser: () => videoChosen,
      disposed: () => false,
      onSeekRecovered: () => recorder.seekRecovered++,
    );
    // One check per snapshot, in order: the guard is stateful across ticks and
    // several of its recoveries depend on a run of consecutive observations.
    for (index = 0; index < snapshots.length; index++) {
      await guard.debugTick();
    }
    guard.stop();
    return recorder;
  }

  test('does nothing while playback progresses', () async {
    final recorder = await run([
      _snapshot(position: const Duration(seconds: 10)),
      _snapshot(position: const Duration(seconds: 11)),
      _snapshot(position: const Duration(seconds: 12)),
      _snapshot(position: const Duration(seconds: 13)),
      _snapshot(position: const Duration(seconds: 14)),
      _snapshot(position: const Duration(seconds: 15)),
    ]);
    expect(recorder.commands, isEmpty);
    expect(recorder.properties, isEmpty);
  });

  test('seeks in place when the position stops moving', () async {
    final recorder = await run([
      _snapshot(position: const Duration(seconds: 30)),
      _snapshot(position: const Duration(seconds: 30)),
      _snapshot(position: const Duration(seconds: 30)),
      _snapshot(position: const Duration(seconds: 30)),
      _snapshot(position: const Duration(seconds: 30)),
      _snapshot(position: const Duration(seconds: 30)),
      _snapshot(position: const Duration(seconds: 30)),
      _snapshot(position: const Duration(seconds: 30)),
      _snapshot(position: const Duration(seconds: 30)),
    ]);
    expect(recorder.seeks, isNotEmpty);
    expect(recorder.seeks.first, '30.000');
  });

  test('seeks back from an end of file that arrives early', () async {
    final recorder = await run([
      _snapshot(
        playing: false,
        completed: true,
        position: const Duration(seconds: 120),
        duration: const Duration(minutes: 10),
        eofReached: true,
      ),
      _snapshot(
        playing: false,
        completed: true,
        position: const Duration(seconds: 120),
        duration: const Duration(minutes: 10),
        eofReached: true,
      ),
    ]);
    expect(recorder.seeks, ['120.000']);
    // The caller-visible "completed" has to be undone, or the UI stays on its
    // finished screen while playback runs.
    expect(recorder.seekRecovered, 1);
  });

  test('does not fight a media that really ended', () async {
    final recorder = await run([
      _snapshot(
        playing: false,
        completed: true,
        position: const Duration(minutes: 10),
        duration: const Duration(minutes: 10),
        eofReached: true,
      ),
      _snapshot(
        playing: false,
        completed: true,
        position: const Duration(minutes: 10),
        duration: const Duration(minutes: 10),
        eofReached: true,
      ),
      _snapshot(
        playing: false,
        completed: true,
        position: const Duration(minutes: 10),
        duration: const Duration(minutes: 10),
        eofReached: true,
      ),
    ]);
    expect(recorder.commands, isEmpty);
    expect(recorder.seekRecovered, 0);
  });

  test('reselects a dropped audio track when no output exists', () async {
    final recorder = await run([
      _snapshot(audioOutput: '', audioSelected: 'no'),
      _snapshot(audioOutput: '', audioSelected: 'no'),
    ]);
    expect(recorder.properties['aid'], 'auto');
    expect(recorder.commands, isEmpty);
  });

  test('reloads the audio output when the track is gone but the output is not',
      () async {
    final recorder = await run([
      _snapshot(audioOutput: 'ohaudio', audioSelected: 'no'),
      _snapshot(audioOutput: 'ohaudio', audioSelected: 'no'),
    ]);
    expect(recorder.commands, [
      ['ao-reload']
    ]);
    expect(recorder.properties, isEmpty);
  });

  test('never overrides an audio track the caller selected', () async {
    final recorder = await run(
      [
        _snapshot(audioOutput: '', audioSelected: 'no'),
        _snapshot(audioOutput: '', audioSelected: 'no'),
        _snapshot(audioOutput: '', audioSelected: 'no'),
      ],
      audioChosen: true,
    );
    expect(recorder.properties, isEmpty);
    expect(recorder.commands, isEmpty);
  });

  test('reloads an audio output that fell back to null', () async {
    final recorder = await run([
      _snapshot(audioOutput: 'null'),
      _snapshot(audioOutput: 'null'),
      _snapshot(audioOutput: 'null'),
    ]);
    expect(recorder.commands, [
      ['ao-reload']
    ]);
  });

  test('reselects the video track when the output never configured', () async {
    final recorder = await run([
      _snapshot(voConfigured: false, videoSelected: 'no'),
      _snapshot(voConfigured: false, videoSelected: 'no'),
      _snapshot(voConfigured: false, videoSelected: 'no'),
    ]);
    expect(recorder.properties['vid'], 'auto');
  });

  test('leaves a configured video output alone', () async {
    final recorder = await run([
      _snapshot(voConfigured: true, videoSelected: 'no'),
      _snapshot(voConfigured: true, videoSelected: 'no'),
      _snapshot(voConfigured: true, videoSelected: 'no'),
    ]);
    expect(recorder.properties, isEmpty);
  });

  test('does nothing while the caller has paused', () async {
    final recorder = await run([
      _snapshot(playing: false, position: const Duration(seconds: 30)),
      _snapshot(playing: false, position: const Duration(seconds: 30)),
      _snapshot(playing: false, position: const Duration(seconds: 30)),
      _snapshot(playing: false, position: const Duration(seconds: 30)),
      _snapshot(playing: false, position: const Duration(seconds: 30)),
      _snapshot(playing: false, position: const Duration(seconds: 30)),
    ]);
    expect(recorder.commands, isEmpty);
  });

  test('does nothing while the cache is buffering', () async {
    final recorder = await run([
      _snapshot(pausedForCache: true, position: const Duration(seconds: 30)),
      _snapshot(pausedForCache: true, position: const Duration(seconds: 30)),
      _snapshot(pausedForCache: true, position: const Duration(seconds: 30)),
      _snapshot(pausedForCache: true, position: const Duration(seconds: 30)),
      _snapshot(pausedForCache: true, position: const Duration(seconds: 30)),
      _snapshot(pausedForCache: true, position: const Duration(seconds: 30)),
    ]);
    expect(recorder.commands, isEmpty);
  });

  test('does nothing in the idle state', () async {
    final recorder = await run([_snapshot(idle: true), _snapshot(idle: true)]);
    expect(recorder.commands, isEmpty);
    expect(recorder.properties, isEmpty);
  });

  test('caps the attempts instead of spinning', () async {
    final recorder = await run(
      List<OhosPlaybackSnapshot>.generate(
        40,
        (_) => _snapshot(
          playing: false,
          completed: true,
          position: const Duration(seconds: 120),
          duration: const Duration(minutes: 10),
          eofReached: true,
        ),
      ),
    );
    expect(recorder.seeks.length, lessThanOrEqualTo(3));
  });
}
