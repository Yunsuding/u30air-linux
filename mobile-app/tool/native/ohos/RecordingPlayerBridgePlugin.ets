import {
  FlutterPlugin, FlutterPluginBinding, MethodCall, MethodChannel, MethodResult,
} from '@ohos/flutter_ohos';
import { media } from '@kit.MediaKit';
import { fileIo } from '@kit.CoreFileKit';

export class RecordingPlayerBridgePlugin implements FlutterPlugin {
  private channel: MethodChannel | null = null;
  private player: media.AVPlayer | null = null;
  private file: fileIo.File | null = null;
  private pending: MethodResult | null = null;
  private generation: number = 0;
  private progress: number = -1;
  private timeout: number = -1;

  getUniqueClassName(): string {
    return 'RecordingPlayerBridgePlugin';
  }

  onAttachedToEngine(binding: FlutterPluginBinding): void {
    this.channel = new MethodChannel(binding.getBinaryMessenger(), 'io.u30air/recording_player');
    this.channel.setMethodCallHandler({
      onMethodCall: (call: MethodCall, result: MethodResult): void => {
        const isPlay = call.method === 'play';
        this.handle(call, result).catch((): void => {
          if (isPlay && this.pending === result) {
            this.fail(this.generation);
            return;
          }
          if (!isPlay) {
            this.release().catch((): void => {});
            try {
              result.error('PLAYBACK_ERROR', '无法操作录音播放器', null);
            } catch (_err) {}
          }
        });
      },
    });
  }

  onDetachedFromEngine(_binding: FlutterPluginBinding): void {
    this.channel?.setMethodCallHandler(null);
    this.channel = null;
    this.release().catch((): void => {});
  }

  private async handle(call: MethodCall, result: MethodResult): Promise<void> {
    const active = this.player;
    switch (call.method) {
      case 'getCapabilities':
        result.success({ wav: true, amr: false, awb: false });
        return;
      case 'play':
        await this.play(String(call.argument('path') ?? ''), result);
        return;
      case 'stop':
        await this.release();
        break;
      case 'pause':
        if (active && active.state === 'playing') await active.pause();
        break;
      case 'resume':
        if (!active || active.state !== 'paused') {
          result.error('PLAYBACK_ERROR', '录音未暂停', null);
          return;
        }
        await active.play();
        break;
      case 'seek':
        if (active) active.seek(Math.max(0, Number(call.argument('positionMs') ?? 0)));
        break;
      default:
        result.notImplemented();
        return;
    }
    result.success(null);
  }

  private async play(path: string, result: MethodResult): Promise<void> {
    const seq = this.generation + 1;
    await this.release();
    if (seq !== this.generation || !this.channel) {
      result.error('CANCELLED', '播放已取消', null);
      return;
    }
    if (!path.toLowerCase().endsWith('.wav')) {
      result.error('UNSUPPORTED_FORMAT', '仅支持 WAV 录音', null);
      return;
    }
    this.pending = result;
    this.timeout = setTimeout((): void => this.fail(seq), 15000);
    try {
      const file = fileIo.openSync(path, fileIo.OpenMode.READ_ONLY);
      this.file = file;
      const stat = fileIo.statSync(file.fd);
      const player = await media.createAVPlayer();
      if (seq !== this.generation) {
        await player.release();
        return;
      }
      this.player = player;
      player.on('error', (): void => this.fail(seq));
      player.on('stateChange', (state: media.AVPlayerState): void => {
        if (seq !== this.generation) return;
        if (state === 'initialized') {
          this.prepare(player, seq).catch((): void => this.fail(seq));
        } else if (state === 'completed') {
          this.release().catch((): void => {});
          this.channel?.invokeMethod('onCompleted', null);
        } else if (state === 'error') {
          this.fail(seq);
        }
      });
      player.fdSrc = { fd: file.fd, offset: 0, length: stat.size };
    } catch (_err) {
      this.fail(seq);
    }
  }

  private async prepare(player: media.AVPlayer, seq: number): Promise<void> {
    await player.prepare();
    if (seq !== this.generation) return;
    await player.play();
    if (seq !== this.generation) return;
    clearTimeout(this.timeout);
    this.timeout = -1;
    this.progress = setInterval((): void => {
      if (seq !== this.generation || player.state !== 'playing') return;
      this.channel?.invokeMethod('onProgress', {
        positionMs: player.currentTime, durationMs: player.duration, playing: true,
      });
    }, 250);
    const pending = this.pending;
    this.pending = null;
    pending?.success(Math.max(0, player.duration));
  }

  private fail(seq: number): void {
    if (seq !== this.generation) return;
    const pending = this.pending;
    this.pending = null;
    this.release().catch((): void => {});
    if (pending) {
      pending.error('UNSUPPORTED_FORMAT', '无法解码录音', null);
    } else {
      this.channel?.invokeMethod('onError', { code: 'PLAYBACK_ERROR', message: '录音播放失败' });
    }
  }

  private async release(): Promise<void> {
    this.generation++;
    if (this.timeout !== -1) clearTimeout(this.timeout);
    if (this.progress !== -1) clearInterval(this.progress);
    this.timeout = -1;
    this.progress = -1;
    const old = this.player;
    const file = this.file;
    const pending = this.pending;
    this.pending = null;
    this.player = null;
    this.file = null;
    try {
      pending?.error('CANCELLED', '播放已取消', null);
    } catch (_err) {}
    try {
      if (old) await old.release();
    } catch (_err) {
    } finally {
      if (file) {
        try {
          fileIo.closeSync(file);
        } catch (_err) {}
      }
    }
  }
}
