/**
 * This file is a part of media_kit (https://github.com/media-kit/media-kit).
 *
 * Copyright © 2025 & onwards, Bao Han <erbws@foxmail.com>.
 * All rights reserved.
 * Use of this source code is governed by MIT license that can be found in the LICENSE file.
 */

import {
  FlutterPlugin,
  FlutterPluginBinding,
  MethodCall,
  MethodCallHandler,
  MethodChannel,
  MethodResult,
  AbilityAware,
  AbilityPluginBinding
} from '@ohos/flutter_ohos';
import { Utils } from './Utils';
import { VideoOutputManager } from './VideoOutputManager';
import {
  MediaKitVideoPlatformViewFactory,
  MEDIA_KIT_VIDEO_VIEW_TYPE,
  SurfaceGeometry
} from './MediaKitVideoPlatformView';
import { common } from '@kit.AbilityKit';
import { PerfHint } from './PerfHint';

export default class MediaKitVideoPlugin implements FlutterPlugin, MethodCallHandler, AbilityAware {
  private channel: MethodChannel | null = null;
  private videoOutputManager: VideoOutputManager | null = null;
  private platformViewFactory: MediaKitVideoPlatformViewFactory | null = null;
  binding: FlutterPluginBinding | null = null;
  context: common.UIAbilityContext | null = null;

  onAttachedToAbility(binding: AbilityPluginBinding): void {
    this.videoOutputManager = new VideoOutputManager(this.binding!.getTextureRegistry());
    this.context = binding.getAbility().context;
  }

  onDetachedFromAbility(): void {
    this.videoOutputManager?.disposeAll();
    this.videoOutputManager = null;
    this.context = null;
  }

  getUniqueClassName(): string {
    return "MediaKitVideoPlugin"
  }

  onAttachedToEngine(binding: FlutterPluginBinding): void {
    this.channel = new MethodChannel(binding.getBinaryMessenger(), "com.alexmercerind/media_kit_video");
    this.channel.setMethodCallHandler(this);
    this.binding = binding;
    // Registered unconditionally; the Dart side only instantiates the view
    // when platform view rendering is requested (needed for HDR output).
    this.platformViewFactory = new MediaKitVideoPlatformViewFactory(
      (viewId: number, surfaceId: string, width: number, height: number) =>
        this.notifySurfaceReplaced(viewId, surfaceId, width, height),
      (viewId: number, surfaceId: string) =>
        this.notifySurfaceDestroyed(viewId, surfaceId));
    binding.getPlatformViewRegistry()
      ?.registerViewFactory(MEDIA_KIT_VIDEO_VIEW_TYPE, this.platformViewFactory);
  }

  onDetachedFromEngine(binding: FlutterPluginBinding): void {
    if (this.channel != null) {
      this.channel.setMethodCallHandler(null);
    }
    this.videoOutputManager?.disposeAll();
    this.videoOutputManager = null;
    this.channel = null;
    this.binding = null;
  }

  // The XComponent behind a platform view was rebuilt (see
  // MediaKitVideoPlatformView.deliveredSurfaceId) or reported its geometry;
  // the Dart side re-points mpv's --wid at it, and pins the surface size before
  // activating the video output.
  private notifySurfaceReplaced(viewId: number, surfaceId: string, width: number, height: number): void {
    const args: Map<string, string> = new Map();
    args.set('viewId', viewId.toString());
    args.set('surfaceId', surfaceId);
    args.set('width', width.toString());
    args.set('height', height.toString());
    this.channel?.invokeMethod('PlatformView.SurfaceChanged', args);
  }

  // The XComponent behind a platform view was destroyed with no replacement
  // (see MediaKitVideoPlatformView.onSurfaceDestroyed). mpv is still pointed at
  // that window, so the Dart side hands the output to whatever view is left.
  private notifySurfaceDestroyed(viewId: number, surfaceId: string): void {
    const args: Map<string, string> = new Map();
    args.set('viewId', viewId.toString());
    args.set('surfaceId', surfaceId);
    this.channel?.invokeMethod('PlatformView.SurfaceDestroyed', args);
  }

  onMethodCall(call: MethodCall, result: MethodResult): void {
    switch (call.method) {
      case "VideoOutputManager.Create": {
        const handle = parseInt(call.argument("handle"));
        if (this.videoOutputManager == null) {
          result.error("unavailable", "VideoOutputManager is not attached to an ability.", null);
          break;
        }
        result.success(this.videoOutputManager.create(handle));
        break;
      }
      case "VideoOutputManager.SetSurfaceSize": {
        const handle = parseInt(call.argument("handle"));
        const width = parseInt(call.argument("width"));
        const height = parseInt(call.argument("height"));
        this.videoOutputManager?.setSurfaceSize(handle, width, height);
        result.success(null);
        break;
      }
      case "VideoOutputManager.Dispose": {
        const handle = parseInt(call.argument("handle"));
        this.videoOutputManager?.dispose(handle);
        result.success(null);
        break;
      }
      case "PlatformView.GetSurfaceId": {
        const viewId = parseInt(call.argument("viewId"));
        const view = this.platformViewFactory?.getView(viewId);
        if (view == undefined) {
          result.error("unavailable", `No platform view for id ${viewId}.`, null);
          break;
        }
        // ArkUI creates the surface asynchronously, so the reply is deferred
        // until the XComponent actually has one, or null if it never will. The
        // geometry is read at that moment: it is 0x0 while the view is still
        // unlaid-out, and the Dart side waits for PlatformView.SurfaceChanged
        // to deliver it later in that case.
        view.awaitSurfaceId()
          .then((surfaceId: string | null) => {
            if (surfaceId == null) {
              result.success(null);
              return;
            }
            const geometry: SurfaceGeometry = view.getGeometry();
            const data: Map<string, string> = new Map();
            data.set('surfaceId', surfaceId);
            data.set('width', geometry.width.toString());
            data.set('height', geometry.height.toString());
            result.success(data);
          })
          .catch((e: Error) => result.error("unavailable", `${e}`, null));
        break;
      }
      case "PlatformView.Dispose": {
        const viewId = parseInt(call.argument("viewId"));
        this.platformViewFactory?.removeView(viewId);
        result.success(null);
        break;
      }
      case "Utils.IsEmulator": {
        result.success(Utils.isEmulator());
        break;
      }
      case "PerfHint.SetPlaying": {
        // Advisory only: the reply never waits on the hint, so a slow or
        // rejected report cannot delay the Dart side's playback calls.
        const playing = call.argument("playing") === true;
        if (playing) {
          PerfHint.begin();
        } else {
          PerfHint.end();
        }
        result.success(PerfHint.isSupported());
        break;
      }
      case "Utils.EnterNativeFullscreen": {
        Utils.enterFullScreen(this.context!);
        result.success(null);
        break;
      }
      case "Utils.ExitNativeFullscreen": {
        Utils.exitFullScreen(this.context!);
        result.success(null);
        break;
      }
      default: {
        result.notImplemented();
        break;
      }
    }
  }
}
