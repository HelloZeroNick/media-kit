/// This file is a part of media_kit (https://github.com/media-kit/media-kit).
///
/// Copyright © 2021 & onwards, Hitesh Kumar Saini <saini123hitesh@gmail.com>.
/// All rights reserved.
/// Use of this source code is governed by MIT license that can be found in the LICENSE file.
import 'dart:async';

import 'package:meta/meta.dart';

/// Signature of an mpv command dispatch.
typedef OhosGuardCommand = Future<void> Function(List<String> command);

/// Signature of an mpv property write.
typedef OhosGuardSetProperty = Future<void> Function(String name, String value);

/// Signature of a diagnostic sink.
typedef OhosGuardLog = void Function(String message);

/// Everything the [OhosPlaybackGuard] needs to know, sampled from state that is
/// already maintained by the property-change handler.
///
/// It is a snapshot rather than a set of property reads on purpose: the guard
/// runs on the caller's isolate, and `mpv_get_property_string` takes libmpv's
/// core lock, so reading properties from a timer would be able to stall the UI
/// whenever the core is busy. Every field here is derived from an event that
/// libmpv already delivered on its own thread.
class OhosPlaybackSnapshot {
  const OhosPlaybackSnapshot({
    required this.idle,
    required this.playing,
    required this.completed,
    required this.position,
    required this.duration,
    required this.eofReached,
    required this.pausedForCache,
    required this.audioOutput,
    required this.voConfigured,
    required this.hasAudio,
    required this.hasVideo,
    required this.audioSelected,
    required this.videoSelected,
  });

  /// Whether no media is loaded (`idle-active`).
  final bool idle;

  /// Whether playback is logically running.
  final bool playing;

  /// Whether the current media reached its end.
  final bool completed;

  /// Current playback position.
  final Duration position;

  /// Duration of the current media, zero when unknown (live streams).
  final Duration duration;

  /// mpv's `eof-reached`, which `keep-open` leaves set after an EOF.
  final bool eofReached;

  /// Whether playback is held back because the cache ran out.
  final bool pausedForCache;

  /// `current-ao`: empty when no audio output exists at all.
  final String audioOutput;

  /// `vo-configured`: false when the video output never configured.
  final bool voConfigured;

  /// Whether the media carries at least one audio track.
  final bool hasAudio;

  /// Whether the media carries at least one video track.
  final bool hasVideo;

  /// Identifier of the selected audio track; `no` when none is selected.
  final String audioSelected;

  /// Identifier of the selected video track; `no` when none is selected.
  final String videoSelected;
}

/// Recovery watchdog for the HarmonyOS playback stalls that mpv cannot get out
/// of on its own.
///
/// All of them present identically on this platform: the media is loaded, the
/// demuxer and decoder chains exist, and nothing progresses — no audio, no
/// video, and no error is reported. What media_kit exposes looks like a stream
/// whose resolution is known and whose everything else is unknown, because mpv
/// answers "unavailable" and that is indistinguishable from "not yet".
///
/// Three independent defects in the stack lead there, none self-healing:
///
/// * **The demuxer gives up on a flaky network.** mpv turns ten consecutive
///   read failures into an EOF; `keep-open=yes` keeps the chains alive across
///   that EOF, so the UI still says "playing" while no frame is produced.
/// * **A failed audio output is terminal.** mpv deselects the audio track when
///   its driver cannot be opened, and nothing re-selects it.
/// * **A failed video reconfiguration is terminal.** When the surface has no
///   buffer geometry yet, the video chain is torn down and its track deselected
///   on the very first attempt.
///
/// This does not fix any of that inside libmpv. It watches the state those
/// failures surface in and applies the documented recovery: seek in place,
/// re-select the track, or reload the audio output. Actions are rate limited and
/// capped, so a stream that is genuinely broken degrades to the old behaviour
/// instead of spinning, and a track the caller selected deliberately is never
/// replaced.
class OhosPlaybackGuard {
  OhosPlaybackGuard({
    required this.snapshot,
    required this.command,
    required this.setProperty,
    required this.log,
    required this.audioChosenByUser,
    required this.videoChosenByUser,
    required this.disposed,
    this.onSeekRecovered,
    this.tick = const Duration(seconds: 2),
  });

  /// Samples the current playback state.
  final OhosPlaybackSnapshot Function() snapshot;

  /// Dispatches an mpv command.
  final OhosGuardCommand command;

  /// Writes an mpv property.
  final OhosGuardSetProperty setProperty;

  /// Diagnostic sink.
  final OhosGuardLog log;

  /// Whether the caller deliberately chose the audio track of this media. The
  /// guard only repairs a selection the core dropped by itself.
  final bool Function() audioChosenByUser;

  /// Whether the caller deliberately chose the video track of this media.
  final bool Function() videoChosenByUser;

  /// Whether the owning player has been disposed.
  final bool Function() disposed;

  /// Called after a seek was issued to recover from a false end-of-file.
  ///
  /// An end-of-file condition also marks the media completed in the state this
  /// package exposes; a seek clears it in mpv, so the mirror has to be cleared
  /// too or the UI stays on its "finished" screen while playback runs again.
  final void Function()? onSeekRecovered;

  /// Interval between two checks.
  final Duration tick;

  /// Minimum delay between two recovery actions.
  static const Duration _cooldown = Duration(seconds: 5);

  /// Ticks without a moving position before a seek is issued, once playback has
  /// started.
  static const int _stallTicksStarted = 5;

  /// Ticks without a moving position before a seek is issued, at the very
  /// beginning of a file, where a slow start is expected.
  static const int _stallTicksInitial = 8;

  /// Attempts per recovery before it is considered exhausted.
  static const int _maxAttempts = 3;

  /// How far the position has to advance before the attempt budget is refilled,
  /// so that repeated stalls late in a long file are still repaired while a
  /// stall loop is not.
  static const Duration _progressReward = Duration(seconds: 15);

  /// Media this close to its end is finished, not stalled.
  static const Duration _endTolerance = Duration(seconds: 3);

  /// How long one recovery action may take before it is abandoned.
  ///
  /// The async API completes a command only when libmpv replies, and a reply
  /// never arrives for a command queued against a core that is going away.
  /// Awaiting that would leave the guard unable to run again at all.
  static const Duration _actionTimeout = Duration(seconds: 2);

  Timer? _timer;
  bool _busy = false;

  Duration? _position;
  Duration? _lastActionPosition;
  DateTime? _lastActionAt;

  int _stallTicks = 0;
  int _noAudioTicks = 0;
  int _nullAudioTicks = 0;
  int _eofTicks = 0;
  int _voTicks = 0;

  int _seekAttempts = 0;
  int _audioAttempts = 0;
  int _voAttempts = 0;
  int _eofAttempts = 0;

  /// Starts the watchdog. Calling this twice is a no-op.
  void start() {
    if (_timer != null) {
      return;
    }
    _timer = Timer.periodic(tick, (_) => _run());
    log('started (tick=${tick.inMilliseconds}ms)');
  }

  /// Stops the watchdog.
  void stop() {
    _timer?.cancel();
    _timer = null;
    reset();
  }

  /// Whether the watchdog is currently running.
  bool get running => _timer != null;

  /// Forgets everything about the previous media, without touching the timer.
  void reset() {
    _position = null;
    _lastActionPosition = null;
    _stallTicks = 0;
    _noAudioTicks = 0;
    _nullAudioTicks = 0;
    _eofTicks = 0;
    _voTicks = 0;
    _seekAttempts = 0;
    _audioAttempts = 0;
    _voAttempts = 0;
    _eofAttempts = 0;
  }

  /// Runs one check immediately, for tests.
  ///
  /// The watchdog itself only reaches [_check] through its timer, which would
  /// make the decision logic awkward to verify.
  @visibleForTesting
  Future<void> debugTick() => _run();

  Future<void> _run() async {
    if (_busy || disposed()) {
      return;
    }
    _busy = true;
    try {
      await _check();
    } catch (exception) {
      // The watchdog must never take the player down with it.
      log('check failed: $exception');
    } finally {
      _busy = false;
    }
  }

  bool _canAct(DateTime now) {
    final last = _lastActionAt;
    return last == null || now.difference(last) >= _cooldown;
  }

  /// Refills the attempt budget once playback has demonstrably moved on since
  /// the last action.
  void _maybeReward(Duration position) {
    final lastActionPosition = _lastActionPosition;
    if (lastActionPosition == null) {
      return;
    }
    if (position - lastActionPosition >= _progressReward) {
      _lastActionPosition = null;
      _seekAttempts = 0;
      _eofAttempts = 0;
    }
  }

  Future<void> _check() async {
    final state = snapshot();

    if (state.idle) {
      // Nothing is loaded; the counters belong to the previous media.
      reset();
      return;
    }

    _maybeReward(state.position);

    final now = DateTime.now();

    // 1. The demuxer turned read failures into an EOF well before the media
    //    ended. Seeking back to the current position reopens the stream: a seek
    //    clears the reader's end-of-file state.
    //
    //    This runs before the paused/completed checks on purpose. An
    //    end-of-file condition flips the caller-visible playback state to
    //    "not playing, completed", so a recovery that waited for "playing"
    //    would never be reached.
    if (state.eofReached) {
      _eofTicks += 1;
      final notEnded = state.duration > Duration.zero &&
          state.position < state.duration - _endTolerance;
      if (_eofTicks >= 2 && notEnded) {
        if (_eofAttempts < _maxAttempts && _canAct(now)) {
          _eofAttempts += 1;
          _lastActionAt = now;
          _lastActionPosition = state.position;
          log('end of file reported at ${_seconds(state.position)} of '
              '${_seconds(state.duration)}, seeking back '
              '($_eofAttempts/$_maxAttempts)');
          await _seekTo(state.position);
          onSeekRecovered?.call();
          _position = null;
          _stallTicks = 0;
          return;
        }
      }
    } else {
      _eofTicks = 0;
    }

    if (!state.playing) {
      // Paused by the caller: no progress is expected, so no progress is not a
      // failure either.
      _stallTicks = 0;
      _position = null;
      return;
    }

    if (state.completed) {
      return;
    }

    // 2. The audio track is gone because its output could not be opened. mpv
    //    exposes that as "no" and never re-selects it; choosing "auto" runs the
    //    default selection again and recreates the whole audio chain.
    if (state.hasAudio && state.audioSelected == 'no' && !audioChosenByUser()) {
      _noAudioTicks += 1;
      if (_noAudioTicks >= 2 && _audioAttempts < _maxAttempts) {
        if (_canAct(now)) {
          _audioAttempts += 1;
          _lastActionAt = now;
          if (state.audioOutput.isEmpty) {
            log('audio track was deselected and no output exists, selecting '
                'the default track ($_audioAttempts/$_maxAttempts)');
            await _setProperty('aid', 'auto');
          } else {
            log('audio track was deselected, reloading the audio output '
                '($_audioAttempts/$_maxAttempts)');
            await _command(['ao-reload']);
          }
          _noAudioTicks = 0;
          return;
        }
      }
    } else {
      _noAudioTicks = 0;
    }

    // 3. The audio output fell back to the null driver, which plays nothing and
    //    cannot be told apart from a dead output from the outside. Reloading it
    //    asks for the device again.
    if (state.hasAudio && state.audioOutput == 'null' && !audioChosenByUser()) {
      _nullAudioTicks += 1;
      if (_nullAudioTicks >= 3 && _audioAttempts < _maxAttempts) {
        if (_canAct(now)) {
          _audioAttempts += 1;
          _lastActionAt = now;
          log('audio output fell back to null, reloading it '
              '($_audioAttempts/$_maxAttempts)');
          await _command(['ao-reload']);
          _nullAudioTicks = 0;
          return;
        }
      }
    } else {
      _nullAudioTicks = 0;
    }

    // 4. Nothing is moving at all: the chains exist but no frame reaches them,
    //    which is what a stream stuck before its first frame looks like.
    //    Seeking in place restarts the demuxer and both decoders.
    if (!state.pausedForCache) {
      final previous = _position;
      if (previous != null && previous == state.position) {
        _stallTicks += 1;
      } else {
        _stallTicks = 0;
      }
      _position = state.position;

      final threshold = state.position > const Duration(milliseconds: 500)
          ? _stallTicksStarted
          : _stallTicksInitial;
      if (_stallTicks >= threshold) {
        if (_seekAttempts < _maxAttempts && _canAct(now)) {
          _seekAttempts += 1;
          _lastActionAt = now;
          _lastActionPosition = state.position;
          log('playback position has not moved for '
              '${_stallTicks * tick.inSeconds}s at '
              '${_seconds(state.position)}, seeking in place '
              '($_seekAttempts/$_maxAttempts)');
          await _seekTo(state.position);
          _stallTicks = 0;
          _position = null;
          return;
        }
      }
    } else {
      // Buffering is the one stall that recovers by itself: the position not
      // moving is expected.
      _stallTicks = 0;
      _position = null;
    }

    // 5. The video output never completed a configuration, so the core
    //    deselected its track and will not feed it again. Re-selecting it
    //    reinitialises the video chain, surface handshake included.
    if (state.hasVideo &&
        state.videoSelected == 'no' &&
        !state.voConfigured &&
        !videoChosenByUser()) {
      _voTicks += 1;
      if (_voTicks >= 3 && _voAttempts < _maxAttempts) {
        if (_canAct(now)) {
          _voAttempts += 1;
          _lastActionAt = now;
          log('video output is not configured, selecting the default track '
              '($_voAttempts/$_maxAttempts)');
          await _setProperty('vid', 'auto');
          _voTicks = 0;
          return;
        }
      }
    } else {
      _voTicks = 0;
    }
  }

  /// Seeks to [position], expressed the way mpv's own property reports it.
  Future<void> _seekTo(Duration position) {
    final seconds = position.inMilliseconds / 1000.0;
    return _command(['seek', seconds.toStringAsFixed(3), 'absolute']);
  }

  /// Runs an mpv command without ever blocking the watchdog.
  ///
  /// With the async API the future only completes once libmpv replies, and a
  /// reply never arrives for a command queued against a core that is shutting
  /// down. Awaiting it would leave the guard permanently unable to run again.
  Future<void> _command(List<String> args) async {
    try {
      await command(args).timeout(_actionTimeout);
    } on TimeoutException {
      log('command $args did not complete in ${_actionTimeout.inSeconds}s');
    }
  }

  /// Writes a property without ever blocking the watchdog.
  Future<void> _setProperty(String name, String value) async {
    try {
      await setProperty(name, value).timeout(_actionTimeout);
    } on TimeoutException {
      log('setting $name did not complete in ${_actionTimeout.inSeconds}s');
    }
  }

  static String _seconds(Duration value) =>
      (value.inMilliseconds / 1000).toStringAsFixed(1);
}
