/**
 * This file is a part of media_kit (https://github.com/media-kit/media-kit).
 *
 * Copyright © 2025 & onwards, Bao Han <erbws@foxmail.com>.
 * All rights reserved.
 * Use of this source code is governed by MIT license that can be found in the LICENSE file.
 */

import PlatformView, { Params } from '@ohos/flutter_ohos/src/main/ets/plugin/platform/PlatformView';
import PlatformViewFactory from '@ohos/flutter_ohos/src/main/ets/plugin/platform/PlatformViewFactory';
import StandardMessageCodec from '@ohos/flutter_ohos/src/main/ets/plugin/common/StandardMessageCodec';
import Log from '@ohos/flutter_ohos/src/main/ets/util/Log';
import Any from '@ohos/flutter_ohos/src/main/ets/plugin/common/Any';
import common from '@ohos.app.ability.common';

const TAG = "MediaKitVideoPlatformView";

export const MEDIA_KIT_VIDEO_VIEW_TYPE: string = "com.alexmercerind/media_kit_video/view";

/** Buffer geometry reported by ArkUI for an XComponent. */
export interface SurfaceGeometry {
  width: number;
  height: number;
}

/**
 * Called when a view that already handed its surface to the Dart side gets a
 * new one, so mpv can be pointed at it.
 *
 * The size is the surface's current buffer geometry as ArkUI reports it, or 0
 * when it is not known yet. libmpv needs it: its first video reconfiguration
 * fails outright on a window whose buffer geometry was never set, and that
 * failure is terminal.
 */
export type SurfaceReplacedListener = (viewId: number, surfaceId: string, width: number, height: number) => void;

/**
 * Called when a view's XComponent surface goes away while the Dart side still
 * believes it owns the video output.
 *
 * A colour mode change rebuilds the node and reports the replacement surface
 * through [SurfaceReplacedListener], so that case is covered. This one is for a
 * surface that is destroyed with no replacement in sight — the view is being
 * torn down by an animation, a route change or an application-level layout
 * switch. Nothing rebinds mpv afterwards, so the Dart side has to hand the
 * output to whatever view is still mounted; without this the picture stays
 * black while audio keeps playing.
 */
export type SurfaceDestroyedListener = (viewId: number, surfaceId: string) => void;

/**
 * XComponent controller that forwards surface lifecycle to the owning
 * [MediaKitVideoPlatformView].
 *
 * The surface is created asynchronously by ArkUI, so anything that needs the
 * surface ID (notably libmpv's --wid) has to wait for [onSurfaceCreated].
 */
class MediaKitXComponentController extends XComponentController {
  private owner: MediaKitVideoPlatformView;

  constructor(owner: MediaKitVideoPlatformView) {
    super();
    this.owner = owner;
  }

  onSurfaceCreated(surfaceId: string): void {
    Log.i(TAG, `onSurfaceCreated: ${surfaceId}`);
    this.owner.onSurfaceCreated(surfaceId);
  }

  onSurfaceChanged(surfaceId: string, rect: SurfaceRect): void {
    Log.i(TAG, `onSurfaceChanged: ${surfaceId} ${rect.surfaceWidth}x${rect.surfaceHeight}`);
    this.owner.onSurfaceChanged(surfaceId, rect.surfaceWidth, rect.surfaceHeight);
  }

  onSurfaceDestroyed(surfaceId: string): void {
    Log.i(TAG, `onSurfaceDestroyed: ${surfaceId}`);
    this.owner.onSurfaceDestroyed(surfaceId);
  }
}

@Builder
function buildMediaKitVideoView(params: Params) {
  XComponent({
    id: (params.platformView as MediaKitVideoPlatformView).getViewId().toString(),
    type: XComponentType.SURFACE,
    controller: (params.platformView as MediaKitVideoPlatformView).getXComponentController()
  })
    .width('100%')
    .height('100%')
    .backgroundColor(Color.Black)
    // Under Hybrid Composition (HCPP) this view is stacked above the Flutter
    // surface, so touches and wheel events on the bare video land here rather
    // than in Flutter. Hand them back so the player's gestures keep working.
    // The engine installs the dispatchers when it creates the view and clears
    // them on dispose.
    .onTouch((event: TouchEvent) => {
      const view: PlatformView = params.platformView;
      const dispatch = view.touchDispatcher;
      if (dispatch != null) {
        dispatch(view.ohosHcppViewId, event);
      }
    })
    .onAxisEvent((event: AxisEvent) => {
      const view: PlatformView = params.platformView;
      const dispatch = view.axisDispatcher;
      if (dispatch != null) {
        dispatch(view.ohosHcppViewId, event);
      }
    })
}

/**
 * Hosts the video surface in a native XComponent instead of a Flutter
 * texture.
 *
 * This exists for HDR. A Flutter texture is resampled into the Flutter
 * surface before it reaches the screen, which drops the colour space and HDR
 * metadata that libmpv attaches to its NativeWindow, so HarmonyOS never
 * enters HDR mode. An XComponent inside a hybrid-composition platform view is
 * handed to the render service directly, keeping that metadata intact.
 */
export class MediaKitVideoPlatformView extends PlatformView {
  private viewId: number;
  private controller: MediaKitXComponentController;
  private surfaceId: string = '';
  // Resolvers waiting for the surface to come up. Settled with null if the
  // view is disposed first.
  private pending: Array<(surfaceId: string | null) => void> = [];
  // The surface the Dart side was last given, and so the one mpv renders
  // into. flutter_ohos rebuilds every platform view's node on a colour mode
  // change (FlutterAbilityAndEntryDelegate.changeColorMode), which recreates
  // the XComponent and its surface. Without telling mpv, it keeps drawing into
  // the destroyed window and the video goes black.
  private deliveredSurfaceId: string = '';
  // Latest buffer geometry ArkUI reported for this view, 0 until it has been
  // laid out. Handed to the Dart side so libmpv never activates its video
  // output against an unsized window.
  private width: number = 0;
  private height: number = 0;
  // Whether the Dart side has already been given a usable geometry for
  // [deliveredSurfaceId]. A rebuilt XComponent reports geometry only when it
  // differs from the previous report, so without this a replacement surface
  // that is the same size as the one it replaced would never have its size
  // delivered: onSurfaceChanged() would suppress it as "unchanged" and mpv
  // would sit on a held-back video output until its timeout fires.
  private deliveredSized: boolean = false;
  private onSurfaceReplaced: SurfaceReplacedListener;
  private onSurfaceGone: SurfaceDestroyedListener;

  constructor(
    viewId: number,
    onSurfaceReplaced: SurfaceReplacedListener,
    onSurfaceDestroyed: SurfaceDestroyedListener
  ) {
    super();
    this.viewId = viewId;
    this.onSurfaceReplaced = onSurfaceReplaced;
    this.onSurfaceGone = onSurfaceDestroyed;
    this.controller = new MediaKitXComponentController(this);
  }

  getType(): string {
    return MEDIA_KIT_VIDEO_VIEW_TYPE;
  }

  getView(): WrappedBuilder<[Params]> {
    return wrapBuilder(buildMediaKitVideoView);
  }

  getViewId(): number {
    return this.viewId;
  }

  getXComponentController(): MediaKitXComponentController {
    return this.controller;
  }

  onSurfaceCreated(surfaceId: string): void {
    this.surfaceId = surfaceId;
    const waiting = this.pending;
    this.pending = [];
    if (waiting.length > 0) {
      this.deliveredSurfaceId = surfaceId;
      // The waiter reads the geometry right after this resolves; treat it as
      // unsized so a later layout report is forwarded even when it repeats the
      // numbers held here from an earlier surface.
      this.deliveredSized = false;
      waiting.forEach((resolve: (surfaceId: string | null) => void) => resolve(surfaceId));
      return;
    }
    // Only a surface replacing one mpv already uses needs reporting; the first
    // one reaches the Dart side through awaitSurfaceId().
    if (this.deliveredSurfaceId.length === 0 || this.deliveredSurfaceId === surfaceId) {
      return;
    }
    this.deliveredSurfaceId = surfaceId;
    // The geometry reported below may still be the previous surface's, so the
    // size of this one counts as unknown until ArkUI lays it out. Marking it
    // sized would make onSurfaceChanged() suppress the real report.
    this.deliveredSized = false;
    this.onSurfaceReplaced(this.viewId, surfaceId, this.width, this.height);
  }

  /**
   * ArkUI reports the XComponent's geometry as it is laid out. mpv needs it
   * before its video output is activated, because a window without a buffer
   * geometry makes the first video reconfiguration fail, and libmpv treats
   * that failure as terminal.
   *
   * A surface that is already in use is re-reported: the geometry may have
   * been 0 when it was handed over, and this is the first moment it is known.
   * It is also re-reported when the surface it belongs to is one the Dart side
   * has not been given a size for yet, which is what a rebuilt XComponent looks
   * like when it comes back at the same size as its predecessor.
   */
  onSurfaceChanged(surfaceId: string, width: number, height: number): void {
    if (width <= 0 || height <= 0) {
      return;
    }
    // ArkUI reports this on every layout pass, including the ones that change
    // nothing. Each report the Dart side accepts is a property write that mpv
    // turns into a resize, so only real changes are forwarded.
    const changed = this.width !== width || this.height !== height;
    this.width = width;
    this.height = height;
    if (this.deliveredSurfaceId !== surfaceId) {
      return;
    }
    if (!changed && this.deliveredSized) {
      return;
    }
    this.deliveredSized = true;
    this.onSurfaceReplaced(this.viewId, surfaceId, width, height);
  }

  onSurfaceDestroyed(surfaceId: string): void {
    // A rebuild may report the new surface before the old one is destroyed;
    // only forget the surface that actually went away.
    if (this.surfaceId !== surfaceId) {
      return;
    }
    this.surfaceId = '';
    // A colour mode change destroys the old surface and creates a new one for
    // the same view, and the two callbacks are not ordered. Reporting the
    // destruction straight away would make the Dart side hand the video output
    // to another view — or tear this one down — a moment before the replacement
    // arrives. Confirm on the next turn of the loop that nothing came back.
    setTimeout(() => {
      if (this.surfaceId.length > 0) {
        // Rebuilt: the new surface was reported, nothing was lost.
        return;
      }
      if (this.deliveredSurfaceId !== surfaceId) {
        // Either never handed to the Dart side, or already superseded.
        return;
      }
      this.deliveredSurfaceId = '';
      this.deliveredSized = false;
      this.onSurfaceGone(this.viewId, surfaceId);
    }, 0);
  }

  /**
   * Resolves with the XComponent's surface ID, waiting for surface creation
   * if it has not happened yet. Resolves with null if the view is disposed
   * before it ever gets a surface.
   */
  awaitSurfaceId(): Promise<string | null> {
    if (this.surfaceId.length > 0) {
      this.deliveredSurfaceId = this.surfaceId;
      // The caller reads getGeometry() right after this resolves. That value
      // may predate the surface, so its size does not count as delivered: a
      // later report has to reach the Dart side even if the numbers repeat.
      this.deliveredSized = false;
      return Promise.resolve(this.surfaceId);
    }
    return new Promise<string | null>((resolve: (surfaceId: string | null) => void) => {
      this.pending.push(resolve);
    });
  }

  /** Latest buffer geometry ArkUI reported, 0x0 until the view is laid out. */
  getGeometry(): SurfaceGeometry {
    const geometry: SurfaceGeometry = { width: this.width, height: this.height };
    return geometry;
  }

  dispose(): void {
    // Leaving fullscreen right after entering it disposes the view before
    // ArkUI creates its surface. Dropping the waiters would leave the Dart
    // side's PlatformView.GetSurfaceId call unanswered forever; null is what
    // it already reads as "no surface".
    const waiting = this.pending;
    this.pending = [];
    waiting.forEach((resolve: (surfaceId: string | null) => void) => resolve(null));
    this.surfaceId = '';
    this.deliveredSurfaceId = '';
    this.deliveredSized = false;
    this.width = 0;
    this.height = 0;
  }
}

export class MediaKitVideoPlatformViewFactory extends PlatformViewFactory {
  // Views are kept so that the plugin can resolve a surface ID from the view
  // ID that the Dart side knows about.
  private views: Map<number, MediaKitVideoPlatformView> = new Map();
  private onSurfaceReplaced: SurfaceReplacedListener;
  private onSurfaceGone: SurfaceDestroyedListener;

  constructor(
    onSurfaceReplaced: SurfaceReplacedListener,
    onSurfaceDestroyed: SurfaceDestroyedListener
  ) {
    super(StandardMessageCodec.INSTANCE);
    this.onSurfaceReplaced = onSurfaceReplaced;
    this.onSurfaceGone = onSurfaceDestroyed;
  }

  create(context: common.Context, viewId: number, args: Any): PlatformView {
    Log.i(TAG, `create: ${viewId}`);
    const view = new MediaKitVideoPlatformView(viewId, this.onSurfaceReplaced, this.onSurfaceGone);
    this.views.set(viewId, view);
    return view;
  }

  getView(viewId: number): MediaKitVideoPlatformView | undefined {
    return this.views.get(viewId);
  }

  removeView(viewId: number): void {
    this.views.get(viewId)?.dispose();
    this.views.delete(viewId);
  }
}
