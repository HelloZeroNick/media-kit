/**
 * This file is a part of media_kit (https://github.com/media-kit/media-kit).
 *
 * Copyright © 2025 & onwards, Bao Han <erbws@foxmail.com>.
 * All rights reserved.
 * Use of this source code is governed by MIT license that can be found in the LICENSE file.
 */

import Log from '@ohos/flutter_ohos/src/main/ets/util/Log';

const TAG = "PerfHint";

/**
 * Reports the media playback scenario to HarmonyOS FAST Kit.
 *
 * perfHint tells the system what kind of work is running so it can raise
 * scheduling priority for it. Playback is one of the covered scenarios, and it
 * is where a scheduling delay is visible directly: frames are produced on a
 * fixed cadence, so a stall shows up as a dropped frame.
 *
 * The decoding/encoding scenario is deliberately *not* reported: this is a
 * player, it does not transcode, and claiming that scenario would describe work
 * that is not happening.
 *
 * The hint is advisory by design — the system may decline it under load, on low
 * battery, or while the app is in the background — so nothing here is allowed to
 * affect playback. Failures cost a log line and nothing else.
 */
export class PerfHint {
  // Assembled at runtime because a constant specifier is resolved at compile
  // time and would put FAST Kit (API 26) into the dependency graph, breaking
  // builds of apps that target an older SDK.
  private static readonly FAST_KIT_PREFIX: string = '@kit.FAST';
  private static readonly FAST_KIT_SUFFIX: string = 'Kit';

  // FAST Kit values, mirrored because the module is not statically imported.
  private static readonly SCENE_MEDIA_PLAYBACK: number = 8;
  private static readonly STATE_BEGIN: number = 1;
  private static readonly STATE_END: number = 0;
  private static readonly DURATION_LONG: number = 3;

  private static supported: boolean = false;
  private static resolved: boolean = false;
  // Whether a hint is in effect, so repeated notifications collapse into one
  // call and only what was begun is ended.
  private static active: boolean = false;

  /**
   * Whether this device can take the hint.
   */
  static isSupported(): boolean {
    if (!PerfHint.resolved) {
      PerfHint.resolved = true;
      let supported: boolean = false;
      try {
        supported = canIUse('SystemCapability.FAST.SchedulingOptimization');
      } catch (exception) {
        supported = false;
      }
      PerfHint.supported = supported;
      Log.i(TAG, `playback hint supported=${supported}`);
    }
    return PerfHint.supported;
  }

  /**
   * Reports that playback started. Repeated calls for the same session are
   * collapsed.
   */
  static async begin(): Promise<void> {
    if (PerfHint.active || !PerfHint.isSupported()) {
      return;
    }
    PerfHint.active = true;
    await PerfHint.report(PerfHint.STATE_BEGIN);
  }

  /**
   * Reports that playback stopped, releasing the hint before it expires.
   */
  static async end(): Promise<void> {
    if (!PerfHint.active) {
      return;
    }
    PerfHint.active = false;
    await PerfHint.report(PerfHint.STATE_END);
  }

  private static async report(sceneState: number): Promise<void> {
    try {
      const specifier: string =
        `${PerfHint.FAST_KIT_PREFIX}${PerfHint.FAST_KIT_SUFFIX}`;
      const ns: ESObject = await import(specifier);
      const config: ESObject = {
        sceneType: PerfHint.SCENE_MEDIA_PLAYBACK,
        sceneState: sceneState,
        // LONG covers up to 60 s and cannot be re-armed sooner than 180 s. That
        // window is the start of playback, where a scheduling delay costs
        // frames; re-arming it for a steady state would only spend power.
        durationType: PerfHint.DURATION_LONG,
        // No thread IDs: that would raise their QoS individually, which must
        // not be mixed with the QoS API and would need thread IDs from outside
        // this layer.
        tids: []
      };
      await ns.schedulingOptimization.perfHint(config);
    } catch (error) {
      // Expected and not actionable: high system load, power saving mode, a
      // background app, or a call within the same interval.
      Log.e(TAG, `perfHint failed: ${JSON.stringify(error)}`);
    }
  }
}
