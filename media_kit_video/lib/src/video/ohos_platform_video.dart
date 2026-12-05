/// This file is a part of media_kit (https://github.com/media-kit/media-kit).
///
/// Copyright © 2021 & onwards, Hitesh Kumar Saini <saini123hitesh@gmail.com>.
/// All rights reserved.
/// Use of this source code is governed by MIT license that can be found in the LICENSE file.
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart' show PlatformViewHitTestBehavior;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'package:media_kit_video/src/video_controller/ohos_video_controller/ohos_video_controller.dart';

/// Must match the view type registered by `MediaKitVideoPlugin` on the ArkTS
/// side.
const String kOhosVideoViewType = 'com.alexmercerind/media_kit_video/view';

void _report(Object exception, StackTrace stacktrace) {
  debugPrint(exception.toString());
  debugPrint(stacktrace.toString());
}

/// {@template ohos_platform_video}
///
/// OhosPlatformVideo
/// -----------------
///
/// Renders the video into a native XComponent hosted by a HarmonyOS platform
/// view, rather than into a Flutter texture.
///
/// This is what makes HDR work. A Flutter texture is resampled into the
/// Flutter surface before reaching the screen, and that step drops the color
/// space and HDR metadata libmpv attaches to its NativeWindow, so HarmonyOS
/// never switches the panel into HDR mode. A hybrid composition platform view
/// is composited by the render service directly, so the metadata survives.
///
/// The view is composed by the engine's Hybrid Composition (HCPP), which
/// requires `enable_ohos_hybrid_composition` in the app's `buildinfo.json5`:
///
/// * The engine places, sizes, clips and shows the view from the
///   [PlatformViewLayer] it finds in each frame, like Android's HCPP. A view
///   that is missing from the layer tree stays hidden at 0x0, and then the
///   XComponent never gets a surface for mpv to render into.
/// * The view sits above the Flutter surface, and Flutter content painted
///   over it goes to the engine's overlay layer. Nothing below the video has
///   to be transparent any more.
/// * Touches that land on the bare video reach the native view first; the
///   ArkTS side hands them back to Flutter so the player's gestures still work.
///
/// {@endtemplate}
class OhosPlatformVideo extends StatefulWidget {
  /// The controller whose video output should be bound to the platform view.
  final OhosVideoController controller;

  /// {@macro ohos_platform_video}
  const OhosPlatformVideo({
    super.key,
    required this.controller,
  });

  @override
  State<OhosPlatformVideo> createState() => _OhosPlatformVideoState();
}

class _OhosPlatformVideoState extends State<OhosPlatformVideo> {
  /// Set once the view exists on the native side. The surface is only
  /// inserted into the tree then, so the engine is never asked to compose a
  /// view it does not know about.
  ExpensiveOhosViewController? _viewController;

  /// The controller the native view is currently bound to.
  ///
  /// Kept because [widget] can change under a reused [State]: a consumer that
  /// swaps its `VideoController` — a source switch, or the render-path rebuild
  /// on HarmonyOS — may hand this widget a different [OhosVideoController]
  /// without changing its position in the tree. The outgoing controller is the
  /// one that still owns the native view, so [_release] has to use it rather
  /// than `widget.controller`, which already points at the incoming one.
  OhosVideoController? _boundController;

  /// Bumped whenever a new native view is started or the state is disposed.
  ///
  /// [_create] is asynchronous (the engine answers creation and later the
  /// surface), so a swap or a dispose can land while it is still pending. Every
  /// step checks that it still belongs to the current generation and bails out
  /// otherwise, which keeps a stale create from binding the wrong controller or
  /// resurrecting a view that was already released.
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    _boundController = widget.controller;
    _create();
  }

  @override
  void didUpdateWidget(OhosPlatformVideo oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (identical(oldWidget.controller, widget.controller)) {
      return;
    }
    // The controller was swapped under a reused [State] — a source switch, or
    // the render-path rebuild on HarmonyOS. Tear the old native view down and
    // build a new one against the incoming controller.
    //
    // The existing view cannot simply be rebound: releasing it from the old
    // controller emits `PlatformView.Dispose`, which makes the native factory
    // forget the view, so a later `PlatformView.GetSurfaceId` for the same id
    // has nothing to answer with.
    final previous = _boundController;
    final view = _viewController;
    _viewController = null;
    _boundController = widget.controller;
    if (previous != null && view != null) {
      unawaited(_release(previous, view));
    }
    // Invalidate any create still in flight for the outgoing controller.
    _generation++;
    _create();
  }

  @override
  void dispose() {
    _generation++;
    final controller = _viewController;
    _viewController = null;
    final bound = _boundController;
    _boundController = null;
    if (controller != null && bound != null) {
      _release(bound, controller);
    }
    super.dispose();
  }

  /// Releases [view] from [player] and destroys the native view.
  ///
  /// The detach has to finish before the view is disposed: leaving fullscreen
  /// right after entering it releases mpv's `vo` asynchronously, and a view
  /// destroyed first leaves mpv writing frames into a released NativeWindow.
  static Future<void> _release(
    OhosVideoController player,
    ExpensiveOhosViewController view,
  ) async {
    try {
      await player.detachPlatformView(viewId: view.viewId);
    } catch (exception, stacktrace) {
      _report(exception, stacktrace);
    } finally {
      await view.dispose();
    }
  }

  Future<void> _create() async {
    final generation = _generation;
    final player = _boundController;
    final controller = PlatformViewsService.initExpensiveOhosView(
      id: platformViewsRegistry.getNextPlatformViewId(),
      viewType: kOhosVideoViewType,
      layoutDirection: TextDirection.ltr,
      creationParamsCodec: const StandardMessageCodec(),
    );

    // Whether this attempt still owns the state. A swap or a dispose bumps
    // [_generation]; a stale attempt must release whatever native view it
    // created instead of publishing it.
    bool isCurrent() => mounted && _generation == generation;

    try {
      // No size: the engine takes the geometry from the layer tree.
      await controller.create();
    } catch (exception, stacktrace) {
      _report(exception, stacktrace);
      return;
    }

    if (!isCurrent()) {
      controller.dispose();
      return;
    }

    setState(() {
      _viewController = controller;
    });

    // The XComponent's surface only exists once the engine has laid the view
    // out, so this resolves after the first frame that composes it.
    if (player == null) {
      return;
    }
    try {
      await player.attachPlatformView(controller.viewId);
    } catch (exception, stacktrace) {
      _report(exception, stacktrace);
      return;
    }

    // Leaving fullscreen before the surface came up disposes this state while
    // the attach is still pending. dispose()'s detach was a no-op then, so
    // undo the attach here or mpv keeps a window whose view is gone. Scoped to
    // this view for the same reason as [_release]: another widget may already
    // have taken the controller over. A swap while this was pending bumps the
    // generation and tears the view down via [_release], so the outgoing
    // controller only has to let go of the binding.
    if (!isCurrent()) {
      try {
        await player.detachPlatformView(viewId: controller.viewId);
      } catch (exception, stacktrace) {
        _report(exception, stacktrace);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = _viewController;
    if (controller == null) {
      return const SizedBox.expand();
    }
    return OhosViewSurface(
      controller: controller,
      // The player's own gesture layer handles input on the video.
      hitTestBehavior: PlatformViewHitTestBehavior.transparent,
      gestureRecognizers: const <Factory<OneSequenceGestureRecognizer>>{},
    );
  }
}
