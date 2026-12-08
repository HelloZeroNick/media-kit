/// This file is a part of media_kit (https://github.com/media-kit/media-kit).
///
/// Copyright © 2021 & onwards, Hitesh Kumar Saini <saini123hitesh@gmail.com>.
/// All rights reserved.
/// Use of this source code is governed by MIT license that can be found in the LICENSE file.
import 'dart:io';
import 'dart:async';
import 'dart:collection';
import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart';
import 'package:synchronized/synchronized.dart';

import 'package:media_kit/media_kit.dart';

import 'package:media_kit_video/src/video_controller/platform_video_controller.dart';

/// {@template ohos_video_controller}
///
/// OhosVideoController
/// ----------------------
///
/// The [PlatformVideoController] implementation based on native C/C++ used on Ohos.
///
/// {@endtemplate}
class OhosVideoController extends PlatformVideoController {
  /// Whether [OhosVideoController] is supported on the current platform or not.
  static bool get supported => Platform.operatingSystem == 'ohos';

  /// Pointer address to the global object reference of `OHNativeWindow`.
  final ValueNotifier<int?> wid = ValueNotifier<int?>(null);

  /// [Lock] used to synchronize [onLoadHooks], [onUnloadHooks] & [subscription].
  final lock = Lock();

  NativePlayer get platform => player.platform as NativePlayer;

  Future<void> setProperty(String key, String value) async {
    await platform.setProperty(key, value, waitForInitialization: false);
  }

  Future<void> setProperties(Map<String, String> properties) async {
    for (final entry in properties.entries) {
      await setProperty(entry.key, entry.value);
    }
  }

  /// [StreamSubscription] for listening to video [Rect].
  StreamSubscription<VideoParams>? videoParamsSubscription;

  /// [StreamSubscription] for the playback state that drives the performance
  /// hint.
  StreamSubscription<bool>? playingSubscription;

  /// Whether the video is rendered into a native XComponent instead of a
  /// Flutter texture. Required for HDR output, see
  /// [VideoControllerConfiguration.usePlatformView].
  bool get usePlatformView => configuration.usePlatformView;

  /// Platform views currently mounted against this controller, oldest first.
  ///
  /// A controller can back more than one view at a time: an application may
  /// render the same [Player] in two places, and on HarmonyOS the in-app
  /// picture-in-picture overlay does exactly that — it mounts a second
  /// [SimpleVideo] against the same controller while the page's [Video] is
  /// still in the tree. Only one of them can own mpv's window at a time, so the
  /// last entry is the bound one and the rest are parked.
  ///
  /// Keeping the whole list (rather than a single id) is what makes the
  /// hand-back work: when the bound view goes away, the previous one is
  /// re-pointed instead of leaving mpv with `vo=null` and no owner.
  final List<int> _platformViews = <int>[];

  /// Whether [_dispose] has run. Checked by [_waitForSurface], whose retry loop
  /// can outlive the controller.
  bool _disposed = false;

  /// Identifier of the platform view currently backing this controller.
  int? get _platformViewId =>
      _platformViews.isEmpty ? null : _platformViews.last;

  /// Cached `player.handle` for [_dispose], which runs after `Player.dispose`;
  /// the getter would assert on a disposed player. The address is stable for
  /// the life of the mpv instance.
  int? _handle;

  /// Video output create() held back because the surface had no buffer
  /// geometry yet; activated by the first videoParams once `ohos-surface-size`
  /// has been pinned. Null once activated.
  String? _pendingVo;

  /// Fallback for [_pendingVo]: if no usable geometry is ever reported, the
  /// video output is still activated after this delay.
  ///
  /// Activating `vo` before the surface has a size makes mpv's first video
  /// reconfiguration fail, and mpv treats that failure as terminal — it tears
  /// the chain down and deselects the video track, so nothing is ever decoded
  /// and no size is ever reported. That is a deadlock, not a slow start:
  /// holding `vo` back avoids it, but holding it back forever would leave the
  /// player with no video output at all when a stream genuinely reports no
  /// display size. After this long the bet is that the surface is usable and
  /// the safest thing left is to try.
  static const Duration _pendingVoTimeout = Duration(seconds: 4);

  /// Attempts at resolving a platform view's surface before giving up.
  ///
  /// ArkUI creates the surface asynchronously, and leaving fullscreen straight
  /// after entering it disposes the view before that happens. Three spaced
  /// attempts ride out the first case without spinning on the second.
  static const int _surfaceLookupAttempts = 3;

  /// Delay between two surface lookups.
  static const Duration _surfaceLookupDelay = Duration(milliseconds: 120);

  /// Surface the video output is currently bound to, and the output it was
  /// activated with. Together they tell a geometry update on the live surface
  /// apart from a new surface that has to be bound from scratch.
  int? _boundSurface;
  String? _boundVo;

  Timer? _pendingVoTimeoutTimer;

  /// Whether the last pending activation came from the timeout rather than a
  /// size report. Only used for the diagnostic line.
  bool _pendingVoViaTimeout = false;

  /// Largest surface this platform will actually hand back, per axis.
  ///
  /// Measured, not guessed: asking for a 7680x4320 texture buffer on HarmonyOS
  /// yields a **4096x4096** one. The platform clamps each axis independently,
  /// so an over-limit request comes back square. mpv then letterboxes the 16:9
  /// video inside that square (confirmed by `osd-dimensions`: 4096x4096 with
  /// t=896 b=896, leaving 4096x2304 = 16:9), and because [rect] was built from
  /// the *requested* size, the compositor stretches a square buffer into a 16:9
  /// box — 1.875 horizontally against 1.055 vertically, i.e. the picture is
  /// squashed vertically by 1.78x with mpv's black bars dragged along.
  ///
  /// Nothing downstream can detect this: `VideoOutput.setSurfaceSize` swallows
  /// the failure and reports the request back, so the clamp is silent.
  /// Scaling the request down uniformly keeps it inside what will be granted,
  /// which makes the buffer and [rect] agree by construction and preserves the
  /// aspect ratio exactly (7680x4320 -> 4096x2304 is 0.53333 on both axes).
  ///
  /// This caps the render surface only. Decoding still runs at full source
  /// resolution and libplacebo scales into this surface, so 8K playback is not
  /// downgraded — and no panel this ships to resolves past the cap anyway.
  static const int _maxSurfaceDimension = 4096;

  /// Relative size change below which a new `videoParams` is ignored.
  ///
  /// Bitstreams routinely report slightly different `dw`/`dh` for what is
  /// visually the same picture — anamorphic padding, coded-vs-display crops,
  /// adaptive quality switches landing 1016x1920 next to 1080x1920. Every
  /// accepted change is expensive in a way that is easy to miss: it writes
  /// `ohos-surface-size`, which mpv turns into VOCTRL_EXTERNAL_RESIZE and a
  /// full `ra_gl_ctx_resize()`, and it renegotiates the producer buffer pool.
  /// A 2% band absorbs the jitter while still passing real mode changes (the
  /// smallest meaningful step on this platform is 360p -> 480p, far above it).
  static const double _surfaceSizeJitterTolerance = 0.02;

  /// Minimum interval between two accepted size changes.
  ///
  /// Guards against a burst of `videoParams` during a quality switch or a
  /// seek: the stream restarts and reports several sizes within a few hundred
  /// milliseconds, and each one otherwise tears down and rebuilds the surface
  /// chain. Latest-wins is preserved by keeping the event that arrives after
  /// the window elapses; a pending trailing update is coalesced rather than
  /// dropped, because dropping it can leave the surface at a stale size.
  static const Duration _surfaceSizeThrottle = Duration(milliseconds: 250);

  /// When the last size change was applied, for [_surfaceSizeThrottle].
  DateTime? _lastSurfaceSizeAt;

  /// A `videoParams` arrived inside the throttle window and still has to be
  /// applied once it elapses.
  Timer? _surfaceSizePendingTimer;

  /// Size the surface is currently pinned to, or null before the first one.
  /// Kept separately from [rect] so [ValueNotifier] assignment can be skipped
  /// when nothing actually changed.
  int? _appliedWidth;
  int? _appliedHeight;

  /// Geometry last forwarded for the platform view's own surface.
  ///
  /// Tracked apart from [_appliedWidth]/[_appliedHeight] because the two sizes
  /// come from different sources: those two are the video's own resolution,
  /// this pair is the XComponent's buffer geometry as ArkUI reports it.
  int? _appliedGeometryWidth;
  int? _appliedGeometryHeight;

  /// A geometry report that arrived inside [_surfaceSizeThrottle] and still has
  /// to be applied once the window elapses.
  Timer? _geometryPendingTimer;

  /// Pins the render surface to a size derived from [VideoParams].
  ///
  /// Split out of the [videoParams] listener so the throttle in
  /// [_surfaceSizeThrottle] can replay a coalesced update through the same
  /// path instead of duplicating the property writes.
  Future<void> _applyVideoParamsSize(int width, int height, int rotate) async {

    debugPrint(
      '[PN][vc] surface size -> ${width}x$height rotate=$rotate',
    );
    final pnT0 = DateTime.now();

    // A platform view has no Flutter texture to resize: the XComponent
    // owns the surface. Its render size still has to be pinned, though.
    // Under Flutter 3.44's hybrid composition the XComponent is laid out
    // at the video's unscaled size times the device pixel ratio (e.g.
    // 13440x7560 for a 4K stream) and scaled down by the compositor, so
    // the window geometry mpv would otherwise read back is far past the
    // per-axis surface limit and comes back clamped out of shape — a
    // vertically squashed picture. Pinned, mpv sets the buffer geometry to
    // this size itself and the compositor scales it into the view.
    if (!usePlatformView) {
      final handle = await player.handle;

      final pnCallT0 = DateTime.now();
      await _channel.invokeMethod(
        'VideoOutputManager.SetSurfaceSize',
        {
          'handle': handle.toString(),
          'width': width.toString(),
          'height': height.toString(),
        },
      );
      final pnCallDt = DateTime.now().difference(pnCallT0).inMilliseconds;
      if (pnCallDt >= 8) {
        debugPrint(
          '[PN][vc] SetSurfaceSize returned ${width}x$height dt=$pnCallDt' 'ms',
        );
      }
    }
    await setProperties({
      'ohos-surface-size': [width, height].join('x'),
    });
    // This write also sets the render geometry, so the platform-view geometry
    // bookkeeping has to follow it. Otherwise a later layout report repeating
    // this same size would pass [_applyGeometry]'s jitter band against a stale
    // value and be written again.
    _appliedGeometryWidth = width;
    _appliedGeometryHeight = height;
    // A coalesced layout report from before this pin describes the old size.
    _geometryPendingTimer?.cancel();
    _geometryPendingTimer = null;
    debugPrint(
      '[PN][vc] setProperties done ${width}x$height '
      'dt=${DateTime.now().difference(pnT0).inMilliseconds}ms',
    );

    // Geometry is pinned now: activate the video output that create()
    // held back because the surface had no size yet.
    await _activatePendingVo();

    rect.value = Rect.fromLTWH(
      0.0,
      0.0,
      width.toDouble(),
      height.toDouble(),
    );

    if (!waitUntilFirstFrameRenderedCompleter.isCompleted) {
      waitUntilFirstFrameRenderedCompleter.complete();
      debugPrint('[PN][vc] first frame ${width}x$height');
    }

    _appliedWidth = width;
    _appliedHeight = height;
    _lastSurfaceSizeAt = DateTime.now();
  }

  /// Activates a video output that was held back waiting for geometry.
  ///
  /// Idempotent: whichever of the size report and the timeout gets here first
  /// wins, and the other becomes a no-op.
  Future<void> _activatePendingVo() async {
    final pendingVo = _pendingVo;
    if (pendingVo == null) {
      return;
    }
    _pendingVo = null;
    _pendingVoTimeoutTimer?.cancel();
    _pendingVoTimeoutTimer = null;
    await setProperty('vo', pendingVo);
    _boundVo = pendingVo;
    debugPrint(
        '[PN][vc] vo activated ${_pendingVoViaTimeout ? 'by timeout' : 'after geometry'}');
    _pendingVoViaTimeout = false;
  }

  /// Arms [_pendingVoTimeout], if a video output is being held back.
  void _armPendingVoTimeout() {
    _pendingVoTimeoutTimer?.cancel();
    _pendingVoTimeoutTimer = Timer(_pendingVoTimeout, () {
      _pendingVoTimeoutTimer = null;
      unawaited(
        lock.synchronized(() async {
          if (_pendingVo == null) {
            return;
          }
          // The video output is what reports geometry in the first place, so
          // without it the player can never recover on its own. Better to try
          // and let the playback guard repair a failure than not to try.
          _pendingVoViaTimeout = true;
          await _activatePendingVo();
        }),
      );
    });
  }

  /// Whether the playback hint in the platform layer is currently armed.
  ///
  /// Tracked here, not in the platform layer, so the channel is only written
  /// when the state actually changes: `playing` flips for reasons that do not
  /// concern the hint (a seek, a buffering pause), and every write costs an
  /// IPC round trip.
  bool _hintPlaying = false;

  /// Reports playback to the platform's performance hint, if it has one.
  ///
  /// Fire and forget in both directions: the hint is advisory, so nothing on
  /// the Dart side should wait for it or care whether it landed.
  Future<void> _reportPlaying(bool playing) async {
    if (_hintPlaying == playing) {
      return;
    }
    _hintPlaying = playing;
    try {
      await _channel.invokeMethod('PerfHint.SetPlaying', {
        'playing': playing,
      });
    } catch (exception) {
      // A platform without the hint simply does not answer; not a failure.
      debugPrint('[PN][vc] perf hint unavailable: $exception');
    }
  }

  /// {@macro ohos_video_controller}
  OhosVideoController._(
    super.player,
    super.configuration,
  ) {
    playingSubscription = player.stream.playing.listen(
      (playing) => _reportPlaying(playing),
    );
    videoParamsSubscription = player.stream.videoParams.listen(
      (event) => lock.synchronized(() async {
        int width;
        int height;
        // `rotate` is nullable and NativePlayer's own video-params handler
        // reads it as `rotate ?? 0`. Without the same default a null lands in
        // the 90/270 branch below and transposes every frame.
        final rotate = event.rotate ?? 0;
        if (rotate == 0 || rotate == 180) {
          width = event.dw ?? 0;
          height = event.dh ?? 0;
        } else {
          // width & height are swapped for 90 or 270 degrees rotation.
          width = event.dh ?? 0;
          height = event.dw ?? 0;
        }

        // Keep the request inside what the platform will grant. See
        // [_maxSurfaceDimension]: an over-limit request is clamped per axis and
        // comes back square, which the pipeline then stretches into shape.
        final longest = width > height ? width : height;
        if (longest > _maxSurfaceDimension) {
          final scale = _maxSurfaceDimension / longest;
          width = (width * scale).round().clamp(1, _maxSurfaceDimension);
          height = (height * scale).round().clamp(1, _maxSurfaceDimension);
        }

        final isZero = width == 0 || height == 0;
        if (isZero) {
          return;
        }

        // Skip sub-jitter differences: see [_surfaceSizeJitterTolerance].
        // Measured against the size actually pinned, not against [rect], so a
        // pending or rejected update cannot desynchronise the two.
        final appliedW = _appliedWidth;
        final appliedH = _appliedHeight;
        if (appliedW != null && appliedH != null) {
          final dw = (width - appliedW).abs() / appliedW;
          final dh = (height - appliedH).abs() / appliedH;
          if (dw < _surfaceSizeJitterTolerance &&
              dh < _surfaceSizeJitterTolerance) {
            return;
          }
        }

        // Throttle bursts (quality switch, seek): see [_surfaceSizeThrottle].
        final now = DateTime.now();
        final last = _lastSurfaceSizeAt;
        if (last != null && now.difference(last) < _surfaceSizeThrottle) {
          // Coalesce: keep only the newest request and apply it when the
          // window closes, so the surface never ends up on a stale size.
          _surfaceSizePendingTimer?.cancel();
          final delay = _surfaceSizeThrottle - now.difference(last);
          _surfaceSizePendingTimer = Timer(delay, () {
            _surfaceSizePendingTimer = null;
            // Re-enter lock.synchronized: the timer fires outside the
            // listener's critical section, and the property writes below
            // must not interleave with create()/dispose() or another update.
            lock.synchronized(
              () => _applyVideoParamsSize(width, height, rotate),
            );
          });
          return;
        }
        await _applyVideoParamsSize(width, height, rotate);
      }),
    );
  }

  /// {@macro ohos_video_controller}
  static Future<PlatformVideoController> create(
    Player player,
    VideoControllerConfiguration configuration,
  ) async {
    // 诊断埋点（临时）：上屏时序，前缀 [PN] 便于 hilog 过滤。
    final pnSw = Stopwatch()..start();
    debugPrint(
      '[PN][vc] create begin usePlatformView=${configuration.usePlatformView} '
      'hwdec=${configuration.hwdec} vo=${configuration.vo}',
    );

    final bool isEmulator = await _channel.invokeMethod('Utils.IsEmulator');
    if (isEmulator) {
      debugPrint(
        'media_kit: HarmonyOS emulator detected; forcing software decoding.',
      );
    }

    Future<String> getDefaultHwdec() async {
      bool hw = configuration.enableHardwareAcceleration;
      return hw ? 'auto' : 'no';
    }

    // Update [configuration] to have default values.
    configuration = configuration.copyWith(
      vo: configuration.vo ?? 'gpu-next',
      hwdec: isEmulator
          ? 'no'
          : (configuration.hwdec ?? await getDefaultHwdec()),
    );

    // Retrieve the native handle of the [Player].
    final handle = await player.handle;
    // Return the existing [VideoController] if it's already created.
    if (_controllers.containsKey(handle)) {
      return _controllers[handle]!;
    }

    // Creation:
    final controller = OhosVideoController._(
      player,
      configuration,
    );
    controller._handle = handle;

    // Register [_dispose] for execution upon [Player.dispose].
    player.platform?.release.add(controller._dispose);

    // Store the [VideoController] in the [_controllers].
    _controllers[handle] = controller;

    // HDR can only reach the panel through the platform view. A texture is
    // sampled by Flutter as sRGB, so everything else is tone-mapped to SDR
    // here instead of being sent as BT.2020 PQ and washing out.
    final hdrOutput =
        configuration.usePlatformView && configuration.ohosHdrMode != 'no';

    // Properties that do not depend on how the surface is obtained.
    final common = <String, String>{
      'hwdec': configuration.hwdec!,
      'vid': 'auto',
      'force-window': 'yes',
      'sub-use-margins': 'no',
      'sub-scale-with-window': 'no',
      'osd-font': 'HarmonyOS Sans SC',
      'vd-lavc-ohos-smart-fluency': 'yes',
      if (configuration.ohosHdrMode != null)
        'ohos-hdr-mode': configuration.ohosHdrMode!,
      if (hdrOutput) ...{
        if (configuration.ohosHdrTargetPeak != null)
          'target-peak': configuration.ohosHdrTargetPeak!.toStringAsFixed(0),
      } else ...{
        'hdr-compute-peak': 'no',
        'target-prim': 'bt.709',
        'target-trc': 'bt.1886',
        'target-peak': 'auto',
        'tone-mapping': 'spline',
      },
    };

    if (configuration.usePlatformView) {
      // The surface belongs to an XComponent that Flutter has not built yet.
      // Everything except the output is configured now; `wid` and `vo` are
      // set once the widget reports the platform view through
      // [attachPlatformView].
      await controller.lock.synchronized(() async {
        await controller.setProperty('vo', 'null');
        await controller.setProperties(common);
      });
      return controller;
    }

    final Map<dynamic, dynamic>? data = await _channel.invokeMethod(
      'VideoOutputManager.Create',
      {
        'handle': handle.toString(),
      },
    );

    if (data == null) {
      throw StateError('[OhosVideoController] failed to create video output.');
    }

    final id = (data['id'] as num).toInt();
    final wid = (data['wid'] as num).toInt();
    final rect = Rect.fromLTWH(
      (data['rect']['left'] as num).toDouble(),
      (data['rect']['top'] as num).toDouble(),
      (data['rect']['width'] as num).toDouble(),
      (data['rect']['height'] as num).toDouble(),
    );

    controller.id.value = id;
    controller.rect.value = rect;
    controller.wid.value = wid;

    debugPrint(
      '[PN][vc] output id=$id wid=$wid '
      'size=${rect.width.toInt()}x${rect.height.toInt()} '
      'dt=${pnSw.elapsedMilliseconds}ms',
    );

    final sized = rect.width > 0 && rect.height > 0;

    await controller.lock.synchronized(() async {
      // MPV's HarmonyOS video output requires a valid surface ID before the
      // GPU video output is initialized.
      await controller.setProperty('vo', 'null');
      await controller.setProperties(
        {
          // Only when the surface already reports a real size; when it does
          // not, activating `vo` waits for the first videoParams below —
          // ohos_reconfig() fails outright on a window whose buffer geometry
          // was never set, which would stop the video chain before any
          // videoParams could ever fire (cold-start black screen).
          if (sized)
            'ohos-surface-size': '${rect.width.toInt()}x${rect.height.toInt()}',
          'wid': wid.toString(),
          ...common,
        },
      );
      if (sized) {
        await controller.setProperty('vo', configuration.vo!);
      } else {
        controller._pendingVo = configuration.vo;
        controller._armPendingVoTimeout();
      }
    });

    debugPrint('[PN][vc] create done dt=${pnSw.elapsedMilliseconds}ms');

    // Return the [PlatformVideoController].
    return controller;
  }

  /// Points the video output at the XComponent backing the platform view with
  /// the given [viewId].
  ///
  /// ArkUI creates the surface asynchronously, so the native side only replies
  /// once the XComponent actually has one. Called by the [Video] widget after
  /// it has created the platform view.
  Future<void> attachPlatformView(int viewId) async {
    if (!usePlatformView) {
      return;
    }
    // Already registered and mpv is already pointed at it: nothing to do.
    //
    // The check is on [_boundSurface] as well as the id, because a view is put
    // in [_platformViews] *before* its surface is awaited — during that window
    // it is the newest entry but no window has been bound yet, so a second
    // attach for the same id must still bind it rather than return early.
    if (_platformViewId == viewId && _boundSurface != null) {
      return;
    }

    // Register the view before waiting for its surface. [_waitForSurface] can
    // take a few hundred milliseconds (ArkUI creates the surface
    // asynchronously), and a detach landing in that window must find the view
    // in the list — otherwise it has nothing to remove, the detach is silently
    // dropped and the view stays registered here after it is gone.
    _platformViews
      ..remove(viewId)
      ..add(viewId);

    final data = await _waitForSurface(viewId);
    if (data == null) {
      // No surface ever came up: the view is not usable, so it must not stay
      // registered — the next detach would otherwise hand the output to it.
      _platformViews.remove(viewId);
      return;
    }

    // Detached while waiting: do not resurrect a view that is gone.
    if (!_platformViews.contains(viewId)) {
      return;
    }

    await _bindSurface(
      viewId,
      int.parse(data['surfaceId'].toString()),
      width: int.tryParse(data['width']?.toString() ?? '') ?? 0,
      height: int.tryParse(data['height']?.toString() ?? '') ?? 0,
    );
  }

  /// Asks the native side for the view's surface, retrying a bounded number of
  /// times.
  ///
  /// The reply is null when the view was disposed before ArkUI created its
  /// surface — leaving fullscreen right after entering it does that. Giving up
  /// at the first null used to leave mpv with `vo=null` for good, which is a
  /// black screen with no way back, so a few deferred attempts are worth it.
  Future<Map<dynamic, dynamic>?> _waitForSurface(int viewId) async {
    for (int attempt = 0; attempt < _surfaceLookupAttempts; attempt++) {
      if (attempt > 0) {
        await Future<void>.delayed(_surfaceLookupDelay);
      }
      // Only stop when the controller is being disposed: there is no view to
      // hand the output to any more. A different view being bound is NOT a
      // reason to give up — that is the normal state when a second widget
      // mounts against the same controller (the in-app picture-in-picture
      // overlay does this), and bailing out there is what used to leave the new
      // view permanently black once the outgoing one released mpv's window.
      if (_disposed) {
        return null;
      }
      try {
        final data = await _channel.invokeMethod(
          'PlatformView.GetSurfaceId',
          {
            'viewId': viewId.toString(),
          },
        );
        if (data is Map && data['surfaceId'] != null) {
          return data;
        }
      } catch (exception, stacktrace) {
        // The plugin answers "unavailable" once the view is gone; retrying is
        // harmless and stops on the last attempt.
        debugPrint('[PN][vc] surface lookup failed: $exception');
        debugPrint(stacktrace.toString());
      }
    }
    debugPrint('[PN][vc] no surface for view $viewId after '
        '$_surfaceLookupAttempts attempts');
    return null;
  }

  /// Applies a buffer geometry report from the platform view, subject to the
  /// same de-bouncing as [_applyVideoParamsSize].
  ///
  /// ArkUI reports the XComponent's geometry on every layout pass, and each one
  /// that reaches mpv becomes `VOCTRL_EXTERNAL_RESIZE`: a full
  /// `ra_gl_ctx_resize()` plus a producer buffer pool renegotiation. Dragging a
  /// free-window on a 2in1, unfolding a foldable or rotating re-reports geometry
  /// continuously, so this path needs the jitter band and the throttle; going
  /// straight to `ohos-surface-size` (as it used to) made mpv resize on every
  /// one of those frames.
  ///
  /// Returns whether a write was applied synchronously. A throttled report is
  /// replayed by [_geometryPendingTimer] once the window elapses, latest-wins,
  /// so the surface never ends up on a stale size.
  ///
  /// [bypassThrottle] skips the throttle window for a write that has to happen
  /// immediately (a window that was just created needs its geometry now). The
  /// jitter band still applies to it: writing a size mpv already has is a no-op
  /// there anyway, because a fresh output reads the pinned `ohos-surface-size`
  /// when it is created.
  Future<bool> _applyGeometry(
    int width,
    int height, {
    bool bypassThrottle = false,
  }) async {
    final appliedW = _appliedGeometryWidth;
    final appliedH = _appliedGeometryHeight;

    if (appliedW != null && appliedH != null) {
      // Same band as the video-params path: absorbs the rounding noise of a
      // layout pass that visually changes nothing. Applied to replayed reports
      // too, so a coalesced value cannot overwrite a size that `videoParams`
      // pinned in the meantime.
      final dw = (width - appliedW).abs() / appliedW;
      final dh = (height - appliedH).abs() / appliedH;
      if (dw < _surfaceSizeJitterTolerance &&
          dh < _surfaceSizeJitterTolerance) {
        return false;
      }
    }

    final now = DateTime.now();
    final last = _lastSurfaceSizeAt;
    if (!bypassThrottle &&
        last != null &&
        now.difference(last) < _surfaceSizeThrottle) {
      // Coalesce: keep only the newest geometry and apply it when the window
      // closes.
      _geometryPendingTimer?.cancel();
      final delay = _surfaceSizeThrottle - now.difference(last);
      _geometryPendingTimer = Timer(delay, () {
        _geometryPendingTimer = null;
        // The timer fires outside the listener's critical section; re-enter the
        // lock so the write cannot interleave with a rebind or dispose.
        unawaited(
          lock.synchronized(() async {
            if (_platformViewId == null) {
              return;
            }
            await _applyGeometry(width, height, bypassThrottle: true);
          }),
        );
      });
      return false;
    }

    await setProperty('ohos-surface-size', '${width}x$height');
    _appliedGeometryWidth = width;
    _appliedGeometryHeight = height;
    _lastSurfaceSizeAt = DateTime.now();
    return true;
  }

  /// Points mpv at [surface], the XComponent surface of the view [viewId].
  ///
  /// [width] and [height] are the buffer geometry ArkUI reported, or 0 when it
  /// is not known yet. mpv's first video reconfiguration fails on a window
  /// whose geometry was never set and that failure is terminal, so the output
  /// is held back until the size is known — with [_pendingVoTimeout] as the way
  /// out if it never is.
  Future<void> _bindSurface(
    int viewId,
    int surface, {
    int width = 0,
    int height = 0,
  }) async {
    final sized = width > 0 && height > 0;

    await lock.synchronized(() async {
      // Detached while waiting for the lock: the surface may already be gone.
      if (_platformViewId != viewId) {
        return;
      }

      if (_boundSurface == surface && _boundVo != null) {
        // Same surface, still bound: this is a geometry update, not a rebind.
        // Re-pointing the output would tear the video chain down and flash the
        // picture for nothing; writing the size alone is enough, mpv turns it
        // into a resize of the existing output. This is the hot path — ArkUI
        // reports geometry on every layout pass — so it goes through
        // [_applyGeometry]'s jitter band and throttle.
        if (sized) {
          await _applyGeometry(width, height);
        }
        return;
      }

      if (_boundSurface == surface && _pendingVo != null) {
        // Same surface, output created but still held back for geometry. A
        // second bind for it must not run the teardown below again: `vo` is
        // already null and the activation is armed, so all that is missing is
        // the size that would let it fire.
        if (sized) {
          await _applyGeometry(width, height, bypassThrottle: true);
          await _activatePendingVo();
        }
        return;
      }

      // A different surface while an output is already running: what a dark
      // mode toggle does. `flutter_ohos` rebuilds every platform view's node on
      // a colour mode change, which replaces the XComponent and its surface
      // (see [_onMethodCall]).
      //
      // `wid` is an `UPDATE_VO` option, so writing it alone already makes mpv
      // tear the running output down, create a new one and re-run the video
      // chain against the new window — everything the `vo`/`wid`/`vo` dance
      // below achieves, but in ONE teardown. That dance is right when nothing
      // is running yet, and harmful here: three full output reinits, each
      // followed by the seek `UPDATE_VO` queues, are what makes the picture
      // blink and re-buffer as if the player had been rebuilt.
      //
      // Both writes require a size. Without one, mpv's first reconfiguration on
      // the new window fails and that failure is terminal, so a replacement
      // that arrives before ArkUI reported the geometry takes the slow path and
      // lets [_pendingVo] activate the output once the size is known.
      //
      // The size is written after the rebind, i.e. against the window that
      // survives it: the output the `wid` write creates reads the size pinned
      // for the previous surface (correct across a colour mode change, which
      // does not resize anything) and the write then corrects it through
      // VOCTRL_EXTERNAL_RESIZE. Writing it first would instead reach for the
      // window that is being torn down.
      if (_boundVo != null && sized) {
        // A coalesced report from the surface that is going away must not fire
        // afterwards and resize the new output.
        _geometryPendingTimer?.cancel();
        _geometryPendingTimer = null;
        await setProperty('wid', surface.toString());
        _boundSurface = surface;
        // Bypasses the throttle (the new output should get its geometry now)
        // but not the jitter band: when the replacement surface has the same
        // geometry as the one it replaced — what a colour mode change does —
        // the output created above already reads the pinned size and the write
        // is unnecessary.
        await _applyGeometry(width, height, bypassThrottle: true);
      } else {
        // No output running (first attach, or one still held back for geometry),
        // or no geometry to activate it with: bring it up from scratch. As with
        // the texture path, the surface has to be known before the GPU video
        // output is created, and it has to carry a size before the output is
        // activated.
        _boundVo = null;
        _boundSurface = null;
        _geometryPendingTimer?.cancel();
        _geometryPendingTimer = null;
        await setProperty('vo', 'null');
        await setProperty('wid', surface.toString());
        _boundSurface = surface;
        if (sized) {
          // Activated here, so a held-back activation (and its timer) belongs to
          // this same output and must not fire again: a second `vo` write is
          // another full reinit of a chain that is already running.
          _pendingVo = null;
          _pendingVoTimeoutTimer?.cancel();
          _pendingVoTimeoutTimer = null;
          await _applyGeometry(width, height, bypassThrottle: true);
          await setProperty('vo', configuration.vo!);
          _boundVo = configuration.vo;
        } else {
          // Geometry unknown: activate later, from the size report or the
          // timeout.
          _pendingVo = configuration.vo;
          _armPendingVoTimeout();
        }
      }
    });

    // Detached meanwhile: detachPlatformView has already cleared [wid], and
    // [_dispose] may have disposed it.
    if (_platformViewId == viewId) {
      wid.value = surface;
    }
  }

  /// Handles calls from the native side.
  ///
  /// `PlatformView.SurfaceChanged`: flutter_ohos rebuilds every platform
  /// view's node on a colour mode change, which recreates the XComponent and
  /// its surface. mpv still renders into the old, destroyed window until it is
  /// pointed at the new one, so the video goes black.
  static Future<void> _onMethodCall(MethodCall call) async {
    try {
      switch (call.method) {
        case 'PlatformView.SurfaceChanged':
          final arguments = call.arguments as Map;
          final viewId = int.parse(arguments['viewId'].toString());
          final surface = int.parse(arguments['surfaceId'].toString());
          final width = int.tryParse(arguments['width']?.toString() ?? '') ?? 0;
          final height =
              int.tryParse(arguments['height']?.toString() ?? '') ?? 0;
          for (final controller in [..._controllers.values]) {
            if (controller._platformViewId == viewId) {
              await controller._bindSurface(
                viewId,
                surface,
                width: width,
                height: height,
              );
            }
          }
          break;
        case 'PlatformView.SurfaceDestroyed':
          // The XComponent went away without the Dart widget being disposed —
          // an animation or a route change tearing the node down. Nothing would
          // rebind mpv otherwise, so the output is handed to a surviving view.
          //
          // This must NOT dispose the native view: the Flutter widget may still
          // be in the tree and simply be re-laid-out, in which case a new
          // surface is created for the same viewId and reported through
          // PlatformView.SurfaceChanged. Removing it from the plugin's factory
          // here would make that report unresolvable.
          final arguments = call.arguments as Map;
          final viewId = int.parse(arguments['viewId'].toString());
          for (final controller in [..._controllers.values]) {
            if (controller._platformViews.contains(viewId)) {
              await controller._onSurfaceGone(viewId);
            }
          }
          break;
      }
    } catch (exception, stacktrace) {
      debugPrint(exception.toString());
      debugPrint(stacktrace.toString());
    }
  }

  /// Detaches and releases a platform view backing this controller.
  ///
  /// [viewId] scopes the detach to the view that is going away. Two widgets may
  /// own the same controller at once — the page player and, on HarmonyOS, the
  /// in-app picture-in-picture overlay both render video against it — and the
  /// outgoing one disposes *after* the incoming one has already attached.
  /// Without the scope the outgoing view would unbind the surface the incoming
  /// view just bound: mpv's `vo` and the `wid` property get cleared, and the
  /// video goes black until something rebinds it.
  ///
  /// The native view is only released when it is the one named by [viewId] (or
  /// when no id is given, i.e. this is a full teardown). If other views are
  /// still mounted, the newest of them is re-pointed at mpv instead of leaving
  /// the output cleared — that is the hand-back the in-app picture-in-picture
  /// overlay relies on to get its picture back when the page's view goes away,
  /// and vice versa.
  Future<void> detachPlatformView({int? viewId}) async {
    // Nothing mounted: nothing to detach. On the texture path this is the
    // normal state.
    if (_platformViews.isEmpty) {
      return;
    }

    if (viewId == null) {
      // Full teardown: every mounted view has to be released natively, not just
      // the bound one, or the rest leak their XComponent and stay in the
      // plugin's factory map.
      final all = List<int>.from(_platformViews);
      _platformViews.clear();
      _clearOutput();
      for (final id in all) {
        await _disposeNativeView(id);
      }
      return;
    }

    if (!_platformViews.contains(viewId)) {
      // Already gone, or never attached: leave the bound view alone.
      return;
    }

    final wasBound = _platformViewId == viewId;
    _platformViews.remove(viewId);

    if (!wasBound) {
      // A parked view is going away; mpv is not looking at it, so there is
      // nothing to re-point and the bound view keeps the window.
      await _disposeNativeView(viewId);
      return;
    }

    // The view mpv was rendering into is gone. Hand the output back to whatever
    // is still mounted, newest first, instead of clearing it — that is what
    // gets the picture back when the in-app picture-in-picture overlay closes
    // and the page's view takes over again.
    final next = _platformViewId;
    if (next == null) {
      // Last view: clear the output.
      _clearOutput();
      await _disposeNativeView(viewId);
      return;
    }

    // Release the native view first: it must not keep holding a window that the
    // output is about to be moved away from.
    await _disposeNativeView(viewId);
    final data = await _waitForSurface(next);
    if (data == null) {
      // The surviving view has no surface to bind to. Leave the output cleared
      // rather than pointing mpv at nothing; a later attach or a surface report
      // rebinds it.
      _clearOutput();
      return;
    }
    await _bindSurface(
      next,
      int.parse(data['surfaceId'].toString()),
      width: int.tryParse(data['width']?.toString() ?? '') ?? 0,
      height: int.tryParse(data['height']?.toString() ?? '') ?? 0,
    );
  }

  /// Detaches mpv from the window it is rendering into, leaving no output.
  ///
  /// Uses the teardown-safe write: `Player.dispose()` has already flipped
  /// `disposed = true` by the time release callbacks run, so the regular
  /// [setProperty] would throw and the handshake would silently do nothing.
  void _clearOutput() {
    wid.value = null;
    // The pending activation belongs to the view that is going away.
    _pendingVo = null;
    _boundSurface = null;
    _boundVo = null;
    _pendingVoTimeoutTimer?.cancel();
    _pendingVoTimeoutTimer = null;
    _geometryPendingTimer?.cancel();
    _geometryPendingTimer = null;
    if (!platform.setPropertyDuringDispose('vo', 'null')) {
      debugPrint('[PN][vc] detach: set vo=null failed');
    }
  }

  /// Tells the native side to drop [viewId] from its factory.
  Future<void> _disposeNativeView(int viewId) async {
    await _channel.invokeMethod(
      'PlatformView.Dispose',
      {
        'viewId': viewId.toString(),
      },
    );
  }

  /// Handles a surface that went away for [viewId] without the view being
  /// disposed on the Flutter side.
  ///
  /// Unlike [detachPlatformView] this keeps the view registered and does not
  /// touch the native factory: the widget is still mounted and may come back
  /// with a new surface for the same viewId (a re-layout, or a rebuild that
  /// reports through `PlatformView.SurfaceChanged`). Only the output ownership
  /// is reassigned, so the picture moves to a view that still has a window
  /// instead of staying pointed at a destroyed one.
  Future<void> _onSurfaceGone(int viewId) async {
    if (!_platformViews.contains(viewId)) {
      return;
    }
    if (_platformViewId != viewId) {
      // A parked view lost its surface; mpv is not looking at it.
      return;
    }

    // Drop the binding for the destroyed surface but keep the view registered.
    _boundSurface = null;
    _boundVo = null;
    _pendingVo = null;
    _pendingVoTimeoutTimer?.cancel();
    _pendingVoTimeoutTimer = null;
    _geometryPendingTimer?.cancel();
    _geometryPendingTimer = null;

    // Hand the picture to the newest other view that still exists.
    final others = _platformViews.where((id) => id != viewId).toList();
    for (final other in others.reversed) {
      final data = await _waitForSurface(other);
      if (data == null) {
        continue;
      }
      _platformViews
        ..remove(other)
        ..add(other);
      await _bindSurface(
        other,
        int.parse(data['surfaceId'].toString()),
        width: int.tryParse(data['width']?.toString() ?? '') ?? 0,
        height: int.tryParse(data['height']?.toString() ?? '') ?? 0,
      );
      return;
    }

    // Nothing else to render into: stop the output rather than leave mpv
    // writing into a window that no longer exists.
    _clearOutput();
  }

  /// Sets the required size of the video output.
  /// This may yield substantial performance improvements if a small [width] & [height] is specified.
  ///
  /// Remember:
  /// * “Premature optimization is the root of all evil”
  /// * “With great power comes great responsibility”
  @override
  Future<void> setSize({
    int? width,
    int? height,
  }) {
    throw UnsupportedError(
      '[OhosVideoController.setSize] is not available on Ohos',
    );
  }

  /// Grace period for libmpv's render thread to drop the last frames after
  /// `vo=null`, before the texture is unregistered.
  ///
  /// Unregistering straight away leaves the producer writing into a destroyed
  /// surface; `mpv_terminate_destroy` then has to join a still-live GPU output,
  /// which is where the ~0.5s teardown on HarmonyOS comes from. Bounded, since
  /// this runs inside `Player.dispose()` which callers may await when switching
  /// the render path.
  static const _voReleaseGrace = Duration(milliseconds: 80);

  /// Disposes the instance. Releases allocated resources back to the system.
  Future<void> _dispose() async {
    final pnSw = Stopwatch()..start();
    debugPrint('[PN][vc] dispose begin');
    _disposed = true;
    _pendingVo = null;
    // Timers must not fire into a controller whose surface is already gone:
    // they would write `ohos-surface-size` and `vo` against a released one.
    _pendingVoTimeoutTimer?.cancel();
    _pendingVoTimeoutTimer = null;
    _surfaceSizePendingTimer?.cancel();
    _surfaceSizePendingTimer = null;
    _geometryPendingTimer?.cancel();
    _geometryPendingTimer = null;
    await playingSubscription?.cancel();
    playingSubscription = null;
    // Release the hint explicitly: it is scoped to this player's playback and
    // would otherwise stay armed until it expires.
    unawaited(_reportPlaying(false));
    await videoParamsSubscription?.cancel();
    await detachPlatformView();
    // detachPlatformView is a no-op on the texture path (_platformViewId is
    // null), so mpv is still flushing into the texture when it is unregistered
    // below. Stop the producer first.
    //
    // `Player.dispose()` has already flipped `disposed = true` by the time
    // release callbacks run, so the regular `setProperty` would throw
    // "[Player] has been disposed" and the handshake would silently do
    // nothing. Use the teardown path instead; it queues the write without
    // waiting for a reply.
    if (!usePlatformView) {
      if (!platform.setPropertyDuringDispose('vo', 'null')) {
        debugPrint('[PN][vc] dispose: set vo=null failed');
      }
      // The write above is queued on mpv's playback thread. Give it a couple of
      // frames to unload the vo -- and with it the surface -- before the
      // texture goes away, otherwise the teardown below has to join a live GPU
      // output.
      await Future<void>.delayed(_voReleaseGrace);
    }
    final handle = _handle;
    if (handle != null) {
      _controllers.remove(handle);
      await _channel.invokeMethod(
        'VideoOutputManager.Dispose',
        {
          'handle': handle.toString(),
        },
      );
      // VideoOutputManager.Dispose only unregisters the texture; the engine
      // tears the GPU side down on the raster thread afterwards
      // (OHOSExternalTexture::OnTextureUnregistered drops the DlImage, clears
      // the buffer LRU and destroys the Vulkan resources). Returning before
      // that finishes lets the next controller create a fresh texture while
      // the previous one still holds Surface-backed memory -- on a repeated
      // create/dispose cycle that is a real GPU leak, and it also races the
      // per-frame acquire path. Give the raster thread a chance to run it.
      //
      // A fixed frame of grace, not a handshake: the engine exposes no
      // completion signal for unregistration, and blocking teardown on a
      // renderer callback risks stalling Player.dispose() outright.
      await Future<void>.delayed(const Duration(milliseconds: 16));
    }
    debugPrint('[PN][vc] dispose done dt=${pnSw.elapsedMilliseconds}ms');
    wid.dispose();
    super.dispose();
  }

  /// Currently created [OhosVideoController]s.
  static final _controllers = HashMap<int, OhosVideoController>();

  /// [MethodChannel] for invoking platform specific native implementation.
  static final _channel =
      const MethodChannel('com.alexmercerind/media_kit_video')
        ..setMethodCallHandler(_onMethodCall);
}
