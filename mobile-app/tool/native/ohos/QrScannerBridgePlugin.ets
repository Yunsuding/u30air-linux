import {
  FlutterPlugin,
  FlutterPluginBinding,
  MethodCall,
  MethodChannel,
  MethodResult,
} from '@ohos/flutter_ohos';
import { scanBarcode, scanCore } from '@kit.ScanKit';
import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';

/**
 * HarmonyOS NEXT 7.0 (`ohos/`) QR scanner plugin template for `io.u30air/qr_scanner`.
 *
 * Register in `EntryAbility` / `GeneratedPluginRegistrant` when building the
 * OpenHarmony SIG Flutter (`flutter_flutter`) target with:
 *   flutter build hap --release -t lib/main_ohos.dart
 */
export class QrScannerBridgePlugin implements FlutterPlugin {
  private static readonly CHANNEL_NAME: string = 'io.u30air/qr_scanner';
  // HarmonyOS ScanKit documented user-cancellation error code.
  private static readonly SCAN_CANCELLED_CODE: number = 1000500002;

  private channel: MethodChannel | null = null;
  private context: common.UIAbilityContext | null = null;
  private inFlight: boolean = false;
  private attachSeq: number = 0;
  private scanSeq: number = 0;

  getUniqueClassName(): string {
    return 'QrScannerBridgePlugin';
  }

  setAbilityContext(context: common.UIAbilityContext | null): void {
    this.context = context;
  }

  onAttachedToEngine(binding: FlutterPluginBinding): void {
    this.attachSeq += 1;
    this.scanSeq += 1;
    this.inFlight = false;
    this.channel = new MethodChannel(binding.getBinaryMessenger(), QrScannerBridgePlugin.CHANNEL_NAME);
    this.channel.setMethodCallHandler({
      onMethodCall: (call: MethodCall, result: MethodResult): void => {
        if (call.method !== 'scanLpaCode') {
          result.notImplemented();
          return;
        }
        this.handleScan(result).catch((): void => {});
      },
    });
  }

  onDetachedFromEngine(_binding: FlutterPluginBinding): void {
    this.attachSeq += 1;
    this.scanSeq += 1;
    this.inFlight = false;
    this.channel?.setMethodCallHandler(null);
    this.channel = null;
    this.context = null;
  }

  private async handleScan(result: MethodResult): Promise<void> {
    if (this.inFlight) {
      result.error('BUSY', '扫码窗口已打开，请先完成当前扫码', null);
      return;
    }
    const ctx = this.context;
    if (!ctx) {
      result.error('NO_CONTEXT', '未绑定 UIAbilityContext', null);
      return;
    }
    const myAttach = this.attachSeq;
    const myScan = ++this.scanSeq;
    this.inFlight = true;
    try {
      const options: scanBarcode.ScanOptions = {
        scanTypes: [scanCore.ScanType.QR_CODE],
        enableMultiMode: false,
        enableAlbum: true,
      };
      const res: scanBarcode.ScanResult = await scanBarcode.startScanForResult(ctx, options);
      if (this.attachSeq !== myAttach) {
        return;
      }
      const raw = (res.originalValue ?? '').trim();
      result.success(raw.length > 0 ? raw : null);
    } catch (err) {
      if (this.attachSeq !== myAttach) {
        return;
      }
      const bErr = err as BusinessError;
      if (bErr && bErr.code === QrScannerBridgePlugin.SCAN_CANCELLED_CODE) {
        result.success(null);
        return;
      }
      result.error('SCAN_FAILED', bErr?.message ?? '扫码失败', null);
    } finally {
      if (this.scanSeq === myScan) {
        this.inFlight = false;
      }
    }
  }
}
