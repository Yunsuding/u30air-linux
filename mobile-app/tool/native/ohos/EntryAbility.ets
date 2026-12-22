import { AbilityConstant, Want } from '@kit.AbilityKit';
import { FlutterAbility, FlutterEngine } from '@ohos/flutter_ohos';
import { GeneratedPluginRegistrant } from '../plugins/GeneratedPluginRegistrant';
import { QrScannerBridgePlugin } from '../plugins/QrScannerBridgePlugin';
import { RecordingPlayerBridgePlugin } from '../plugins/RecordingPlayerBridgePlugin';
import { VoiceAudioBridgePlugin } from '../plugins/VoiceAudioBridgePlugin';

export default class EntryAbility extends FlutterAbility {
  private qrPlugin: QrScannerBridgePlugin = new QrScannerBridgePlugin();
  private recordingPlugin: RecordingPlayerBridgePlugin = new RecordingPlayerBridgePlugin();
  private voicePlugin: VoiceAudioBridgePlugin = new VoiceAudioBridgePlugin();

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    super.onCreate(want, launchParam);
    this.voicePlugin.handleIncomingUri(want?.uri);
  }

  onNewWant(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    super.onNewWant(want, launchParam);
    this.voicePlugin.handleIncomingUri(want?.uri);
  }

  configureFlutterEngine(flutterEngine: FlutterEngine) {
    super.configureFlutterEngine(flutterEngine);
    GeneratedPluginRegistrant.registerWith(flutterEngine);
    this.qrPlugin.setAbilityContext(this.context);
    this.voicePlugin.setAbilityContext(this.context);
    flutterEngine.getPlugins()?.add(this.qrPlugin);
    flutterEngine.getPlugins()?.add(this.recordingPlugin);
    flutterEngine.getPlugins()?.add(this.voicePlugin);
  }

  onDestroy(): void {
    this.qrPlugin.setAbilityContext(null);
    this.voicePlugin.setAbilityContext(null);
    super.onDestroy();
  }
}
