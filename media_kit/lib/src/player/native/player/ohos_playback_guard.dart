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
/// core lock, so reading properties from a timer could stall the UI whenever the
/// core is busy. Every field here comes from an event libmpv already delivered
/// on its own thread.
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
    required this.videoOutputIsPlaceholder,
    required this.videoConfigured,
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

  /// Whether the video output is configured with mpv's placeholder frame.
  ///
  /// This is the only reliable "there is no real video" signal. A failed video
  /// chain is torn down and then `--force-window=yes` immediately reconfigures
  /// the output with a 960x540 RGBA stand-in, which makes `vo-configured` true
  /// again and `video-params` merely look "not decoded yet". The stand-in is
  /// recognisable from `video-out-params`.
  final bool videoOutputIsPlaceholder;

  /// `vo-configured`.
  final bool videoConfigured;

  /// Whether the media carries at least one audio track.
  ///
  /// Tracked separately from the player state because the end-of-file handler
  /// replaces that state with an empty track list, which would make a media
  /// with tracks look like one without.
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
/// All of them present identically: the media is loaded, the demuxer and decoder
/// chains exist, nothing progresses — no audio, no video, no error. What
/// media_kit exposes looks like a stream whose resolution is known and whose
/// everything else is unknown, because mpv answers "unavailable" and that is
/// indistinguishable from "not yet".
///
/// Four independent defects lead there, none self-healing in libmpv:
///
/// * **The demuxer gives up on a flaky network.** Ten consecutive read failures
///   become an EOF; `keep-open=yes` keeps the chains alive across it, so the UI
///   still says "playing" while no frame is produced.
/// * **A failed audio output is terminal.** mpv deselects the audio track when
///   its driver cannot be opened and never re-selects it.
/// * **A failed video reconfiguration is terminal.** The chain is torn down and
///   its track deselected on the first attempt.
/// * **A backgrounded app loses its audio focus.** The system stops pulling
///   data without telling mpv, and the renderer cannot take the focus back until
///   the app is in the foreground again.
///
/// This does not fix any of that inside libmpv. It watches the state those
/// failures surface in and applies the only recoveries that actually do
/// something from outside the core; see [_reselectTrack] for why the obvious
/// one does not work.
///
/// Every action is backed off and every branch is gated on the media really
/// owning the kind of stream it repairs, so content without video or without
/// audio is never touched.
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
    this.now = DateTime.now,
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

  /// Wall clock used for the backoff.
  ///
  /// Injectable so the backoff can be verified without waiting for it. It is
  /// wall-clock rather than tick-count on purpose: after the app comes back from
  /// the background, minutes have passed and a pending retry may run at once.
  final DateTime Function() now;

  /// Ticks without a moving position before a seek is issued, once playback has
  /// started.
  static const int _stallTicksStarted = 6;

  /// Ticks without a moving position before a seek is issued, at the very
  /// beginning of a file, where a slow start is expected.
  static const int _stallTicksInitial = 10;

  /// Ticks a stream may look dead before it is repaired.
  ///
  /// Every one of these conditions is also true briefly during a normal start,
  /// and repairing something that is merely slow is worse than waiting.
  static const int _settleTicks = 3;

  /// How far the position has to advance before the backoff of a recovery is
  /// forgotten, so repeated stalls late in a long file are still repaired while
  /// a stall loop is not.
  static const Duration _progressReward = Duration(seconds: 15);

  /// Media this close to its end is finished, not stalled.
  static const Duration _endTolerance = Duration(seconds: 3);

  /// How long one recovery action may take before it is abandoned.
  ///
  /// The async API completes a command only when libmpv replies, and a reply
  /// never arrives for a command queued against a core that is going away.
  /// Awaiting that would leave the guard unable to run again at all.
  static const Duration _actionTimeout = Duration(seconds: 2);

  /// Delay before the first retry of a recovery.
  static const Duration _backoffBase = Duration(seconds: 5);

  /// Ceiling for the retry delay. A stream that stays broken is retried at this
  /// interval for as long as it is loaded, because the usual cause — the app
  /// being in the background — lasts minutes, not seconds.
  static const Duration _backoffMax = Duration(seconds: 60);

  Timer? _timer;
  bool _busy = false;

  Duration? _position;
  Duration? _lastActionPosition;
  DateTime? _lastActionAt;

  int _stallTicks = 0;
  int _noAudioTicks = 0;
  int _nullAudioTicks = 0;
  int _eofTicks = 0;
  int _videoTicks = 0;

  int _seekAttempts = 0;
  int _audioAttempts = 0;
  int _videoAttempts = 0;
  int _eofAttempts = 0;

  /// Starts the watchdog. Calling this twice is a no-op.
  void start() {
    if (_timer != null) {
      return;
    }
    _timer = Timer.periodic(tick, (_) => _run());
    log('playback guard started (tick=${tick.inMilliseconds}ms)');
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
    _lastActionAt = null;
    _stallTicks = 0;
    _noAudioTicks = 0;
    _nullAudioTicks = 0;
    _eofTicks = 0;
    _videoTicks = 0;
    _seekAttempts = 0;
    _audioAttempts = 0;
    _videoAttempts = 0;
    _eofAttempts = 0;
  }

  /// Forgets the backoff of every recovery without dropping the state machine.
  ///
  /// Called when the app returns to the foreground: whatever the recovery was
  /// waiting for (audio focus, a frozen process, a suspended socket) has just
  /// changed, so holding on to a 60s backoff earned in the background would
  /// delay the fix by exactly the wrong amount.
  void resume() {
    _lastActionAt = null;
    _lastActionPosition = null;
    _audioAttempts = 0;
    _videoAttempts = 0;
    _seekAttempts = 0;
    _eofAttempts = 0;
    _noAudioTicks = 0;
    _nullAudioTicks = 0;
    _videoTicks = 0;
    _eofTicks = 0;
  }

  /// Runs one check immediately, for tests.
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
      log('playback guard check failed: $exception');
    } finally {
      _busy = false;
    }
  }

  /// Delay before the next [attempt]-th retry, doubling up to [_backoffMax].
  static Duration _backoff(int attempt) {
    if (attempt <= 1) {
      return _backoffBase;
    }
    final int shift = attempt - 1 > 4 ? 4 : attempt - 1;
    final Duration delay = _backoffBase * (1 << shift);
    return delay > _backoffMax ? _backoffMax : delay;
  }

  bool _canAct(DateTime now, int attempts) {
    final last = _lastActionAt;
    return last == null || now.difference(last) >= _backoff(attempts);
  }

  /// Refills the backoff once playback has demonstrably moved on since the last
  /// action.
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

    final DateTime timestamp = now();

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
      if (_eofTicks >= 2 && notEnded && _canAct(timestamp, _eofAttempts)) {
        _eofAttempts += 1;
        _lastActionAt = timestamp;
        _lastActionPosition = state.position;
        log('recovering a premature end of file at '
            '${_seconds(state.position)} of ${_seconds(state.duration)} '
            '(attempt $_eofAttempts)');
        await _seekTo(state.position);
        onSeekRecovered?.call();
        _position = null;
        _stallTicks = 0;
        return;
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
    //    exposes that as "no" and never re-selects it.
    //
    //    Only repaired when the media actually has an audio track and the
    //    caller did not choose the selection itself: a file without audio, and
    //    a caller who switched audio off, both look identical otherwise.
    if (state.hasAudio && state.audioSelected == 'no' && !audioChosenByUser()) {
      _noAudioTicks += 1;
      if (_noAudioTicks >= _settleTicks && _canAct(timestamp, _audioAttempts)) {
        _audioAttempts += 1;
        _lastActionAt = timestamp;
        if (state.audioOutput.isEmpty) {
          log('audio track was dropped and no output exists, selecting the '
              'default track (attempt $_audioAttempts)');
          await _reselectTrack('aid');
        } else {
          log('audio output exists but the track was dropped, reloading it '
              '(attempt $_audioAttempts)');
          await _command(['ao-reload']);
        }
        _noAudioTicks = 0;
        return;
      }
    } else {
      _noAudioTicks = 0;
    }

    // 3. The audio output fell back to the null driver, which plays nothing and
    //    cannot be told apart from a dead output from the outside. Reloading it
    //    asks for the device again.
    if (state.hasAudio && state.audioOutput == 'null' && !audioChosenByUser()) {
      _nullAudioTicks += 1;
      if (_nullAudioTicks >= _settleTicks &&
          _canAct(timestamp, _audioAttempts)) {
        _audioAttempts += 1;
        _lastActionAt = timestamp;
        log('audio output fell back to null, reloading it '
            '(attempt $_audioAttempts)');
        await _command(['ao-reload']);
        _nullAudioTicks = 0;
        return;
      }
    } else {
      _nullAudioTicks = 0;
    }

    // 4. The video output is running on mpv's placeholder frame, or never
    //    configured at all: the video chain was torn down and its track
    //    deselected, and nothing will feed it again.
    //
    //    Both conditions are transiently true during a normal start, hence the
    //    settle delay, and neither is repaired for a media without video or
    //    when the caller chose the video track itself.
    final videoDead = state.videoOutputIsPlaceholder || !state.videoConfigured;
    if (state.hasVideo && videoDead && !videoChosenByUser()) {
      _videoTicks += 1;
      if (_videoTicks >= _settleTicks && _canAct(timestamp, _videoAttempts)) {
        _videoAttempts += 1;
        _lastActionAt = timestamp;
        log('video output is not configured with a decoded frame, selecting '
            'the default track (attempt $_videoAttempts)');
        await _reselectTrack('vid');
        _videoTicks = 0;
        return;
      }
    } else {
      _videoTicks = 0;
    }

    // 5. Nothing is moving at all: the chains exist but no frame reaches them,
    //    which is what a stream stuck before its first frame looks like. Seeking
    //    in place restarts the demuxer and both decoders.
    //
    //    Buffering is the one stall that recovers by itself, so it is excluded;
    //    so is anything that never reported a position.
    if (!state.pausedForCache && state.position > Duration.zero) {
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
      if (_stallTicks >= threshold && _canAct(timestamp, _seekAttempts)) {
        _seekAttempts += 1;
        _lastActionAt = timestamp;
        _lastActionPosition = state.position;
        log('playback position has not moved for '
            '${_stallTicks * tick.inSeconds}s at '
            '${_seconds(state.position)}, seeking in place '
            '(attempt $_seekAttempts)');
        await _seekTo(state.position);
        _stallTicks = 0;
        _position = null;
        return;
      }
    } else {
      _stallTicks = 0;
      _position = null;
    }
  }

  /// Re-selects the default track of [property] (`aid` or `vid`).
  ///
  /// Written as two steps on purpose. mpv deselects a broken track by storing
  /// "auto" in the corresponding option (`mark_track_selection(..., -1)`), so a
  /// single write of `auto` stores the value that is already there. The option
  /// layer only notifies listeners — and only then re-runs the track selection —
  /// when the stored value actually changes, so that write is a silent no-op and
  /// the track stays dropped for good.
  ///
  /// Going through "no" and back changes the value twice, which makes the second
  /// write take effect. The intermediate state is harmless: the track is already
  /// deselected when this runs.
  Future<void> _reselectTrack(String property) async {
    await _setProperty(property, 'no');
    await _setProperty(property, 'auto');
  }

  /// Seeks to [position], expressed the way mpv's own property reports it.
  Future<void> _seekTo(Duration position) {
    final seconds = position.inMilliseconds / 1000.0;
    return _command(['seek', seconds.toStringAsFixed(3), 'absolute']);
  }

  /// Runs an mpv command without ever blocking the watchdog.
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
