import {
  FlutterPlugin,
  FlutterPluginBinding,
  MethodCall,
  MethodChannel,
  MethodResult,
} from '@ohos/flutter_ohos';
import { audio } from '@kit.AudioKit';
import { abilityAccessCtrl, common, Permissions } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { url } from '@kit.ArkTS';
import { BusinessError } from '@kit.BasicServicesKit';

/**
 * HarmonyOS NEXT 7.0 (`ohos/`) VoWiFi audio & external browser plugin template.
 *
 * Channels:
 *  - `io.u30air/voice_audio`: full-duplex 8kHz/16kHz PCM16LE voice session via `@kit.AudioKit`
 *  - `io.u30air/external_browser`: validated `http`/`https` external link launcher
 *
 * Note: Compile-check and tune API enum constants against your installed DevEco Studio /
 * HarmonyOS NEXT 7.0 SDK version and verify AEC, earpiece/speaker/Bluetooth routing,
 * `writeData` callback latency, and background behavior on a physical Huawei device.
 */
export class VoiceAudioBridgePlugin implements FlutterPlugin {
  private static readonly AUDIO_CHANNEL: string = 'io.u30air/voice_audio';
  private static readonly BROWSER_CHANNEL: string = 'io.u30air/external_browser';
  private static readonly DEEP_LINK_CHANNEL: string = 'io.u30air/deep_link';
  private static readonly MAX_MIC_FRAMES: number = 8;
  private static readonly MAX_PLAY_BACKLOG_MS: number = 400;
  private static readonly MAX_DOWNLINK_BYTES: number = 20480;

  private audioChannel: MethodChannel | null = null;
  private browserChannel: MethodChannel | null = null;
  private deepLinkChannel: MethodChannel | null = null;
  private pendingInitialUri: string | null = null;
  private context: common.UIAbilityContext | null = null;

  private capturer: audio.AudioCapturer | null = null;
  private renderer: audio.AudioRenderer | null = null;
  private routingManager: audio.AudioRoutingManager | null = null;
  private rendererInfo: audio.AudioRendererInfo = {
    usage: audio.StreamUsage.STREAM_USAGE_VOICE_COMMUNICATION,
    rendererFlags: 0,
  };
  private sampleRateHz: number = 8000;
  private muted: boolean = false;
  private running: boolean = false;
  private attachSeq: number = 0;
  private sessionSeq: number = 0;
  private routeSeq: number = 0;
  private routeRequest: number = 0;
  private pendingOpen: Promise<void> | null = null;
  private pendingClose: Promise<void> | null = null;
  private micQueue: Uint8Array[] = [];
  private playQueue: Uint8Array[] = [];
  private playQueueBytes: number = 0;
  private playGen: number = 0;
  private routeTrusted: boolean = false;
  private expectedRoute: string | null = null;
  private lastIoError: string | null = null;
  private routeCallback: ((devices: audio.AudioDeviceDescriptors) => void) | null = null;
  private rendererRouteCallback: ((devices: audio.AudioDeviceDescriptors) => void) | null = null;
  private interruptCallback: ((event: audio.InterruptEvent) => void) | null = null;

  getUniqueClassName(): string {
    return 'VoiceAudioBridgePlugin';
  }

  setAbilityContext(context: common.UIAbilityContext | null): void {
    this.context = context;
  }

  handleIncomingUri(rawUri: string | undefined | null): void {
    if (!rawUri || !rawUri.toLowerCase().startsWith('u30air://')) {
      return;
    }
    if (this.deepLinkChannel) {
      this.deepLinkChannel.invokeMethod('onLink', rawUri);
    } else {
      this.pendingInitialUri = rawUri;
    }
  }

  onAttachedToEngine(binding: FlutterPluginBinding): void {
    this.attachSeq += 1;
    this.audioChannel = new MethodChannel(binding.getBinaryMessenger(), VoiceAudioBridgePlugin.AUDIO_CHANNEL);
    this.audioChannel.setMethodCallHandler({
      onMethodCall: (call: MethodCall, result: MethodResult): void => {
        this.handleAudioCall(call, result).catch((): void => {});
      },
    });
    this.browserChannel = new MethodChannel(binding.getBinaryMessenger(), VoiceAudioBridgePlugin.BROWSER_CHANNEL);
    this.browserChannel.setMethodCallHandler({
      onMethodCall: (call: MethodCall, result: MethodResult): void => {
        this.handleBrowserCall(call, result).catch((): void => {});
      },
    });
    this.deepLinkChannel = new MethodChannel(binding.getBinaryMessenger(), VoiceAudioBridgePlugin.DEEP_LINK_CHANNEL);
    this.deepLinkChannel.setMethodCallHandler({
      onMethodCall: (call: MethodCall, result: MethodResult): void => {
        if (call.method === 'getInitialLink') {
          const val = this.pendingInitialUri;
          this.pendingInitialUri = null;
          result.success(val);
        } else {
          result.notImplemented();
        }
      },
    });
  }

  onDetachedFromEngine(_binding: FlutterPluginBinding): void {
    this.attachSeq += 1;
    this.setKeepScreenOn(false);
    this.closeSessionInternal(false, true).catch((): void => {});
    this.audioChannel?.setMethodCallHandler(null);
    this.browserChannel?.setMethodCallHandler(null);
    this.deepLinkChannel?.setMethodCallHandler(null);
    this.audioChannel = null;
    this.browserChannel = null;
    this.deepLinkChannel = null;
    this.context = null;
  }

  private setKeepScreenOn(on: boolean, onlyIfInactiveSeq?: number): void {
    const ctx = this.context;
    if (!ctx) {
      return;
    }
    const checkAttach = this.attachSeq;
    window.getLastWindow(ctx).then((win: window.Window): void => {
      if (onlyIfInactiveSeq !== undefined &&
          (this.running || this.sessionSeq !== onlyIfInactiveSeq || this.attachSeq !== checkAttach)) {
        return;
      }
      if (!on && onlyIfInactiveSeq === undefined && this.running) {
        return;
      }
      win.setWindowKeepScreenOn(on).catch((): void => {});
    }).catch((): void => {});
  }

  private failSession(mySeq: number, myAttach: number, message: string): void {
    if (!this.running || this.sessionSeq !== mySeq || this.attachSeq !== myAttach) {
      return;
    }
    this.lastIoError = message;
    this.running = false;
    this.routeTrusted = false;
    this.expectedRoute = null;
    this.playGen += 1;
    this.micQueue = [];
    this.playQueue = [];
    this.playQueueBytes = 0;
    const ren = this.renderer;
    if (ren) {
      ren.pause().catch((): void => {});
    }
    this.setKeepScreenOn(false, mySeq);
  }

  private async handleAudioCall(call: MethodCall, result: MethodResult): Promise<void> {
    const myAttach = this.attachSeq;
    try {
      switch (call.method) {
        case 'ensureMicPermission': {
          const ok = await this.ensureMicPermission();
          if (this.attachSeq !== myAttach) {
            return;
          }
          result.success(ok);
          return;
        }
        case 'openSession': {
          const rate = Number(call.argument('sampleRateHz') ?? 0);
          if (rate !== 8000 && rate !== 16000) {
            result.error('BAD_RATE', '仅支持 8000 或 16000 Hz 采样率', null);
            return;
          }
          const opened = await this.openSessionInternal(rate, myAttach);
          if (this.attachSeq !== myAttach) {
            return;
          }
          if (!opened) {
            result.error('SESSION_CANCELLED', '语音会话已被取消或替换', null);
            return;
          }
          result.success(null);
          return;
        }
        case 'drainMicPcm': {
          if (!this.running && this.lastIoError !== null) {
            result.error('AUDIO_IO_FAILED', this.lastIoError, null);
            return;
          }
          const maxBytes = Math.min(Math.max(Number(call.argument('maxBytes') ?? 5120), 0), 5120);
          result.success(this.drainMicInternal(maxBytes));
          return;
        }
        case 'playDownlinkPcm': {
          if (!this.running && this.lastIoError !== null) {
            result.error('AUDIO_IO_FAILED', this.lastIoError, null);
            return;
          }
          const pcm = call.argument('pcm') as Uint8Array | null;
          if (this.running && this.routeTrusted && pcm && pcm.byteLength > 0 &&
              pcm.byteLength % 2 === 0 && pcm.byteLength <= VoiceAudioBridgePlugin.MAX_DOWNLINK_BYTES) {
            const maxPlayBytes = Math.floor((this.sampleRateHz * VoiceAudioBridgePlugin.MAX_PLAY_BACKLOG_MS) / 1000) * 2;
            const copy = pcm.byteLength > maxPlayBytes
              ? pcm.slice(pcm.byteLength - (maxPlayBytes - (maxPlayBytes % 2)))
              : pcm.slice();
            while (this.playQueue.length > 0 && this.playQueueBytes + copy.byteLength > maxPlayBytes) {
              const dropped = this.playQueue.shift();
              if (dropped) {
                this.playQueueBytes = Math.max(0, this.playQueueBytes - dropped.byteLength);
              }
            }
            this.playQueue.push(copy);
            this.playQueueBytes += copy.byteLength;
          }
          result.success(null);
          return;
        }
        case 'setMuted': {
          const isMuted = Boolean(call.argument('muted'));
          this.muted = isMuted;
          this.micQueue = [];
          result.success(null);
          return;
        }
        case 'setRoute': {
          const requested = String(call.argument('route') ?? 'earpiece');
          const resolved = await this.applyRoute(requested);
          if (this.attachSeq !== myAttach) {
            return;
          }
          if (resolved === null) {
            result.error('ROUTE_FAILED', requested === 'bluetooth'
              ? '未确认蓝牙输出，请在鸿蒙系统音频切换器中选择蓝牙设备后重试'
              : '未能确认目标音频路由', null);
          } else {
            result.success(resolved);
          }
          return;
        }
        case 'getCurrentRoute': {
          result.success(this.detectCurrentRoute());
          return;
        }
        case 'flushPlayback': {
          const ok = await this.flushPlaybackInternal();
          if (this.attachSeq !== myAttach) {
            return;
          }
          if (!ok) {
            result.error('FLUSH_FAILED', '音频缓冲清空失败，已暂停下行', null);
          } else {
            result.success(null);
          }
          return;
        }
        case 'closeSession': {
          await this.closeSessionInternal(false, true);
          if (this.attachSeq !== myAttach) {
            return;
          }
          result.success(null);
          return;
        }
        default:
          result.notImplemented();
      }
    } catch (err) {
      if (this.attachSeq !== myAttach) {
        return;
      }
      const msg = (err as BusinessError)?.message ?? String(err);
      if (call.method === 'openSession') {
        result.error('OPEN_FAILED', msg, null);
        return;
      }
      result.error('AUDIO_ERROR', msg, null);
    }
  }

  private async flushPlaybackInternal(): Promise<boolean> {
    this.playGen += 1;
    this.playQueue = [];
    this.playQueueBytes = 0;
    const ren = this.renderer;
    if (!ren) {
      return true;
    }
    try {
      await ren.pause();
      await ren.flush();
      if (this.running && this.routeTrusted && this.renderer === ren) {
        await ren.start();
      }
      return true;
    } catch (_err) {
      this.routeTrusted = false;
      this.expectedRoute = null;
      return false;
    }
  }

  private async handleBrowserCall(call: MethodCall, result: MethodResult): Promise<void> {
    if (call.method === 'openEnterpriseManifest') {
      const raw = String(call.argument('manifestUrl') ?? '').trim();
      if (!raw || !this.context) {
        result.success(false);
        return;
      }
      let parsed: url.URL;
      try {
        parsed = url.URL.parseURL(raw);
      } catch (_err) {
        result.success(false);
        return;
      }
      const proto = (parsed.protocol ?? '').toLowerCase();
      const host = (parsed.hostname ?? '').trim();
      const path = (parsed.pathname ?? '').toLowerCase();
      if (proto !== 'https:' || host.length === 0 ||
          (parsed.username ?? '').length > 0 || (parsed.password ?? '').length > 0 ||
          !path.endsWith('.json5')) {
        result.success(false);
        return;
      }
      const deepLink = 'store://enterprise/manifest?url=' + encodeURIComponent(parsed.toString());
      const myAttach = this.attachSeq;
      try {
        await this.context.openLink(deepLink, { appLinkingOnly: false });
        if (this.attachSeq !== myAttach) {
          return;
        }
        result.success(true);
      } catch (_err) {
        if (this.attachSeq !== myAttach) {
          return;
        }
        result.success(false);
      }
      return;
    }
    if (call.method !== 'openUrl') {
      result.notImplemented();
      return;
    }
    const raw = String(call.argument('url') ?? '').trim();
    if (!raw || !this.context) {
      result.success(false);
      return;
    }
    let parsed: url.URL;
    try {
      parsed = url.URL.parseURL(raw);
    } catch (_err) {
      result.success(false);
      return;
    }
    const proto = (parsed.protocol ?? '').toLowerCase();
    const host = (parsed.hostname ?? '').trim();
    if ((proto !== 'http:' && proto !== 'https:') || host.length === 0) {
      result.success(false);
      return;
    }
    const myAttach = this.attachSeq;
    try {
      await this.context.openLink(parsed.toString(), { appLinkingOnly: false });
      if (this.attachSeq !== myAttach) {
        return;
      }
      result.success(true);
    } catch (_err) {
      if (this.attachSeq !== myAttach) {
        return;
      }
      result.success(false);
    }
  }

  private async ensureMicPermission(): Promise<boolean> {
    if (!this.context) {
      return false;
    }
    const atManager = abilityAccessCtrl.createAtManager();
    const perms: Array<Permissions> = ['ohos.permission.MICROPHONE'];
    const res = await atManager.requestPermissionsFromUser(this.context, perms);
    return res.authResults.length > 0 && res.authResults[0] === 0;
  }

  private scheduleRouteNotify(
    mySeq: number,
    myAttach: number,
    myRouteSeq: number,
    route: string,
    paused: boolean,
  ): void {
    // Defer MethodChannel delivery off the audio callback; profile callback latency on device.
    setTimeout((): void => {
      if (this.sessionSeq !== mySeq || this.attachSeq !== myAttach || this.routeSeq !== myRouteSeq) {
        return;
      }
      try {
        this.audioChannel?.invokeMethod('onRouteChanged', {
          route,
          paused,
        });
      } catch (_err) {
      }
    }, 0);
  }

  private invalidateRouteAndNotify(mySeq: number, myAttach: number): void {
    if (!this.running || this.sessionSeq !== mySeq || this.attachSeq !== myAttach) {
      return;
    }
    const actual = this.detectCurrentRoute();
    if (actual === 'unknown' || (this.expectedRoute !== null && actual !== this.expectedRoute)) {
      this.routeTrusted = false;
      this.expectedRoute = null;
      this.playQueue = [];
      this.playQueueBytes = 0;
    }
    const myRouteSeq = ++this.routeSeq;
    this.scheduleRouteNotify(mySeq, myAttach, myRouteSeq, actual, !this.routeTrusted);
  }

  private async openSessionInternal(rate: number, myAttach: number): Promise<boolean> {
    // Allocate generation and reset session state synchronously BEFORE any await so concurrent
    // setMuted(true), closeSession, or onDetachedFromEngine calls are never overwritten.
    const mySeq = ++this.sessionSeq;
    this.routeSeq += 1;
    this.lastIoError = null;
    this.sampleRateHz = rate;
    this.muted = false;
    this.running = false;
    this.routeTrusted = false;
    this.expectedRoute = null;
    this.micQueue = [];
    this.playQueue = [];
    this.playQueueBytes = 0;

    // Capture only the previous open promise (never wait on myOpenDone) to avoid self-deadlock
    // while letting closeSession() await completion of any in-flight open cleanup.
    const prevOpen = this.pendingOpen;
    let resolveMyOpen: () => void = (): void => {};
    const myOpenDone = new Promise<void>((resolve): void => {
      resolveMyOpen = resolve;
    });
    this.pendingOpen = myOpenDone;

    try {
      await this.closeSessionInternal(false, false, prevOpen);
      if (this.sessionSeq !== mySeq || this.attachSeq !== myAttach) {
        return false;
      }

      const samplingRate = rate === 16000
        ? audio.AudioSamplingRate.SAMPLE_RATE_16000
        : audio.AudioSamplingRate.SAMPLE_RATE_8000;
      const streamInfo: audio.AudioStreamInfo = {
        samplingRate,
        channels: audio.AudioChannel.CHANNEL_1,
        sampleFormat: audio.AudioSampleFormat.SAMPLE_FORMAT_S16LE,
        encodingType: audio.AudioEncodingType.ENCODING_TYPE_RAW,
      };

      // Strict single ownership: keep all newly created objects local until both start() calls
      // succeed and generation still matches, then atomically commit them to `this.*`.
      // `closeSessionInternal` only releases committed refs; `cleanupLocalOnly` only releases
      // uncommitted local refs — guaranteeing every object is stopped/released exactly once.
      let localCapturer: audio.AudioCapturer | null = null;
      let localRenderer: audio.AudioRenderer | null = null;
      let localMgr: audio.AudioRoutingManager | null = null;
      let localRouteCb: ((devices: audio.AudioDeviceDescriptors) => void) | null = null;
      let localRenWithCb: audio.AudioRenderer | null = null;
      let localRenRouteCb: ((devices: audio.AudioDeviceDescriptors) => void) | null = null;
      let localInterruptCb: ((event: audio.InterruptEvent) => void) | null = null;

      const cleanupLocalOnly = async (): Promise<void> => {
        const mgr = localMgr;
        const cb = localRouteCb;
        const renWithCb = localRenWithCb;
        const renCb = localRenRouteCb;
        const intCb = localInterruptCb;
        const cap = localCapturer;
        const ren = localRenderer;
        localMgr = null;
        localRouteCb = null;
        localRenWithCb = null;
        localRenRouteCb = null;
        localInterruptCb = null;
        localCapturer = null;
        localRenderer = null;

        if (mgr && cb) {
          try {
            mgr.off('preferOutputDeviceChangeForRendererInfo', cb);
          } catch (_err) {
          }
        }
        if (renWithCb && renCb) {
          try {
            renWithCb.off('outputDeviceChange', renCb);
          } catch (_err) {
          }
        }
        if (renWithCb && intCb) {
          try {
            renWithCb.off('audioInterrupt', intCb);
          } catch (_err) {
          }
        }
        await this.releaseCapturer(cap);
        await this.releaseRenderer(ren);
      };

      try {
        localCapturer = await audio.createAudioCapturer({
          streamInfo,
          capturerInfo: {
            source: audio.SourceType.SOURCE_TYPE_VOICE_COMMUNICATION,
            capturerFlags: 0,
          },
        });
        if (this.sessionSeq !== mySeq || this.attachSeq !== myAttach) {
          await cleanupLocalOnly();
          return false;
        }

        localRenderer = await audio.createAudioRenderer({
          streamInfo,
          rendererInfo: this.rendererInfo,
        });
        if (this.sessionSeq !== mySeq || this.attachSeq !== myAttach) {
          await cleanupLocalOnly();
          return false;
        }

        const mgr = audio.getAudioManager().getRoutingManager();
        const routeCb = (_devices: audio.AudioDeviceDescriptors): void => {
          this.invalidateRouteAndNotify(mySeq, myAttach);
        };
        mgr.on('preferOutputDeviceChangeForRendererInfo', this.rendererInfo, routeCb);
        localMgr = mgr;
        localRouteCb = routeCb;

        const renRouteCb = (_devices: audio.AudioDeviceDescriptors): void => {
          this.invalidateRouteAndNotify(mySeq, myAttach);
        };
        localRenderer.on('outputDeviceChange', renRouteCb);
        localRenWithCb = localRenderer;
        localRenRouteCb = renRouteCb;

        const interruptCb = (event: audio.InterruptEvent): void => {
          if (event.forceType === audio.InterruptForceType.INTERRUPT_FORCE &&
              (event.hintType === audio.InterruptHint.INTERRUPT_HINT_PAUSE ||
               event.hintType === audio.InterruptHint.INTERRUPT_HINT_STOP)) {
            this.failSession(mySeq, myAttach, '系统来电或其他应用占用了音频，手机语音已中断');
          }
        };
        localRenderer.on('audioInterrupt', interruptCb);
        localInterruptCb = interruptCb;

        localCapturer.on('readData', (buf: ArrayBuffer): void => {
          if (!this.running || this.sessionSeq !== mySeq || this.muted || buf.byteLength < 2) {
            return;
          }
          const evenLen = buf.byteLength - (buf.byteLength % 2);
          const copy = new Uint8Array(buf.slice(0, evenLen));
          while (this.micQueue.length >= VoiceAudioBridgePlugin.MAX_MIC_FRAMES) {
            this.micQueue.shift();
          }
          this.micQueue.push(copy);
        });

        localRenderer.on('writeData', (buf: ArrayBuffer): audio.AudioDataCallbackResult => {
          const out = new Uint8Array(buf);
          out.fill(0);
          const genAtStart = this.playGen;
          if (!this.running || this.sessionSeq !== mySeq || !this.routeTrusted) {
            return audio.AudioDataCallbackResult.VALID;
          }
          // Fail-closed route check inside writeData; route notification is deferred off-callback.
          // Verify callback latency and thread behavior on a physical HarmonyOS device.
          const liveRoute = this.detectCurrentRoute();
          if (liveRoute === 'unknown' || this.expectedRoute === null || liveRoute !== this.expectedRoute) {
            this.routeTrusted = false;
            this.expectedRoute = null;
            this.playGen += 1;
            this.playQueue = [];
            this.playQueueBytes = 0;
            const myRouteSeq = ++this.routeSeq;
            this.scheduleRouteNotify(mySeq, myAttach, myRouteSeq, liveRoute, true);
            return audio.AudioDataCallbackResult.VALID;
          }
          let offset = 0;
          while (offset < out.byteLength && this.playQueue.length > 0 && this.playGen === genAtStart && this.routeTrusted) {
            const head = this.playQueue[0];
            const take = Math.min(head.byteLength, out.byteLength - offset);
            out.set(head.subarray(0, take), offset);
            offset += take;
            this.playQueueBytes = Math.max(0, this.playQueueBytes - take);
            if (take >= head.byteLength) {
              this.playQueue.shift();
            } else {
              this.playQueue[0] = head.slice(take);
            }
          }
          if (this.playGen !== genAtStart || !this.routeTrusted) {
            out.fill(0);
          }
          return audio.AudioDataCallbackResult.VALID;
        });

        await localCapturer.start();
        if (this.sessionSeq !== mySeq || this.attachSeq !== myAttach) {
          await cleanupLocalOnly();
          return false;
        }

        await localRenderer.start();
        if (this.sessionSeq !== mySeq || this.attachSeq !== myAttach) {
          await cleanupLocalOnly();
          return false;
        }

        // Atomic ownership commit (no await between check, transfer, and running=true).
        this.capturer = localCapturer;
        this.renderer = localRenderer;
        this.routingManager = localMgr;
        this.routeCallback = localRouteCb;
        this.rendererRouteCallback = localRenRouteCb;
        this.interruptCallback = localInterruptCb;
        localCapturer = null;
        localRenderer = null;
        localMgr = null;
        localRouteCb = null;
        localRenWithCb = null;
        localRenRouteCb = null;
        localInterruptCb = null;
        this.running = true;
        this.setKeepScreenOn(true);
        return true;
      } catch (err) {
        const msg = (err as BusinessError)?.message ?? String(err);
        await cleanupLocalOnly();
        if (this.sessionSeq !== mySeq || this.attachSeq !== myAttach) {
          return false;
        }
        this.running = false;
        this.routeTrusted = false;
        this.expectedRoute = null;
        this.micQueue = [];
        this.playQueue = [];
        this.playQueueBytes = 0;
        this.lastIoError = msg;
        throw new Error(msg);
      }
    } finally {
      if (this.pendingOpen === myOpenDone) {
        this.pendingOpen = null;
      }
      resolveMyOpen();
    }
  }

  private drainMicInternal(maxBytes: number): Uint8Array {
    if (!this.running || this.muted || maxBytes < 2) {
      return new Uint8Array(0);
    }
    const rawCap = Math.min(maxBytes, Math.floor(this.sampleRateHz / 5) * 2);
    const cap = rawCap - (rawCap % 2);
    if (cap <= 0) {
      return new Uint8Array(0);
    }
    const chunks: Uint8Array[] = [];
    let total = 0;
    while (this.micQueue.length > 0 && total < cap) {
      const head = this.micQueue[0];
      const remaining = cap - total;
      if (head.byteLength <= remaining) {
        this.micQueue.shift();
        chunks.push(head);
        total += head.byteLength;
      } else {
        const take = remaining - (remaining % 2);
        if (take <= 0) {
          break;
        }
        chunks.push(head.subarray(0, take));
        this.micQueue[0] = head.slice(take);
        total += take;
        break;
      }
    }
    const out = new Uint8Array(total);
    let pos = 0;
    for (const c of chunks) {
      out.set(c, pos);
      pos += c.byteLength;
    }
    return out;
  }

  private detectCurrentRoute(): string {
    if (!this.renderer) {
      return 'unknown';
    }
    try {
      // Read the active AudioRenderer's actual output devices (never infer from available devices list).
      const descriptors = this.renderer.getCurrentOutputDevicesSync();
      if (!descriptors || descriptors.length !== 1) {
        return 'unknown';
      }
      switch (descriptors[0].deviceType) {
        case audio.DeviceType.SPEAKER:
          return 'speaker';
        case audio.DeviceType.BLUETOOTH_SCO:
        case audio.DeviceType.BLUETOOTH_A2DP:
          return 'bluetooth';
        case audio.DeviceType.EARPIECE:
        case audio.DeviceType.WIRED_HEADSET:
        case audio.DeviceType.WIRED_HEADPHONES:
        case audio.DeviceType.USB_HEADSET:
          return 'earpiece';
        default:
          return 'unknown';
      }
    } catch (_err) {
      return 'unknown';
    }
  }

  private async applyRoute(requested: string): Promise<string | null> {
    if (requested !== 'speaker' && requested !== 'earpiece' &&
        requested !== 'bluetooth' && requested !== 'default') {
      return null;
    }
    const renderer = this.renderer;
    const session = this.sessionSeq;
    const attach = this.attachSeq;
    const request = ++this.routeRequest;
    this.routeSeq += 1;
    this.routeTrusted = false;
    this.expectedRoute = null;
    this.playQueue = [];
    this.playQueueBytes = 0;
    if (!renderer || !this.running) {
      return null;
    }
    const live = (): boolean => this.running && this.renderer === renderer &&
      this.sessionSeq === session && this.attachSeq === attach && this.routeRequest === request;
    const device = requested === 'earpiece' ? audio.DeviceType.EARPIECE :
      requested === 'speaker' ? audio.DeviceType.SPEAKER : audio.DeviceType.DEFAULT;
    let configured = false;
    try {
      await renderer.setDefaultOutputDevice(device);
      configured = true;
    } catch (_err) {}
    if (!live()) return null;
    const manager = this.routingManager;
    if (manager && (requested !== 'speaker' || !configured)) {
      try {
        await manager.setCommunicationDevice(audio.CommunicationDeviceType.SPEAKER,
          requested === 'speaker');
        if (requested === 'speaker') configured = true;
      } catch (_err) {}
    }
    for (let i = 0; i < 8 && live(); i++) {
      await new Promise<void>((resolve): void => {
        setTimeout((): void => resolve(), 50);
      });
      if (!live()) return null;
      const actual = this.detectCurrentRoute();
      if (configured && actual !== 'unknown' &&
          (requested === 'default' || actual === requested)) {
        this.routeSeq += 1;
        this.expectedRoute = actual;
        this.routeTrusted = true;
        return actual;
      }
    }
    if (live()) {
      this.routeTrusted = false;
      this.expectedRoute = null;
      this.playQueue = [];
      this.playQueueBytes = 0;
      this.scheduleRouteNotify(session, attach, ++this.routeSeq, this.detectCurrentRoute(), true);
    }
    return null;
  }

  private async releaseCapturer(cap: audio.AudioCapturer | null): Promise<void> {
    if (!cap) {
      return;
    }
    try {
      await cap.stop();
    } catch (_err) {
    }
    try {
      await cap.release();
    } catch (_err) {
    }
  }

  private async releaseRenderer(ren: audio.AudioRenderer | null): Promise<void> {
    if (!ren) {
      return;
    }
    try {
      await ren.stop();
    } catch (_err) {
    }
    try {
      await ren.release();
    } catch (_err) {
    }
  }

  private async closeSessionInternal(
    preserveError: boolean,
    bumpSeq: boolean,
    waitOpen?: Promise<void> | null,
  ): Promise<void> {
    if (bumpSeq) {
      this.sessionSeq += 1;
    }
    this.routeSeq += 1;
    this.running = false;
    this.routeTrusted = false;
    this.expectedRoute = null;
    this.micQueue = [];
    this.playQueue = [];
    this.playQueueBytes = 0;
    if (!preserveError) {
      this.lastIoError = null;
    }

    const prevClose = this.pendingClose;
    const inflightOpen = waitOpen === undefined ? this.pendingOpen : waitOpen;

    // Detach ALL committed active references synchronously BEFORE any await.
    const mgr = this.routingManager;
    const cb = this.routeCallback;
    const renCb = this.rendererRouteCallback;
    const intCb = this.interruptCallback;
    const cap = this.capturer;
    const ren = this.renderer;
    this.routingManager = null;
    this.routeCallback = null;
    this.rendererRouteCallback = null;
    this.interruptCallback = null;
    this.capturer = null;
    this.renderer = null;
    this.setKeepScreenOn(false);

    if (mgr && cb) {
      try {
        mgr.off('preferOutputDeviceChangeForRendererInfo', cb);
      } catch (_err) {
      }
    }
    if (ren && renCb) {
      try {
        ren.off('outputDeviceChange', renCb);
      } catch (_err) {
      }
    }
    if (ren && intCb) {
      try {
        ren.off('audioInterrupt', intCb);
      } catch (_err) {
      }
    }

    let resolveMyClose: () => void = (): void => {};
    const myCloseDone = new Promise<void>((resolve): void => {
      resolveMyClose = resolve;
    });
    this.pendingClose = myCloseDone;

    try {
      if (prevClose) {
        await prevClose;
      }
      await this.releaseCapturer(cap);
      await this.releaseRenderer(ren);
      if (inflightOpen) {
        await inflightOpen;
      }
    } finally {
      if (this.pendingClose === myCloseDone) {
        this.pendingClose = null;
      }
      resolveMyClose();
    }
    // Do NOT mutate any other `this.*` field after await (prevents clobbering newer sessions).
  }
}
