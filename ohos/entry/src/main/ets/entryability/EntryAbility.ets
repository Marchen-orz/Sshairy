import { FlutterAbility, FlutterEngine } from '@ohos/flutter_ohos';
import MethodChannel, { MethodResult } from '@ohos/flutter_ohos/src/main/ets/plugin/common/MethodChannel';
import MethodCall from '@ohos/flutter_ohos/src/main/ets/plugin/common/MethodCall';
import { asset } from '@kit.AssetStoreKit';
import { util } from '@kit.ArkTS';
import { BusinessError } from '@kit.BasicServicesKit';
import { fileIo } from '@kit.CoreFileKit';
import { window } from '@kit.ArkUI';
import { GeneratedPluginRegistrant } from '../plugins/GeneratedPluginRegistrant';

export default class EntryAbility extends FlutterAbility {
  configureFlutterEngine(engine: FlutterEngine): void {
    super.configureFlutterEngine(engine);
    GeneratedPluginRegistrant.registerWith(engine);
    const executor = engine.getDartExecutor();
    new MethodChannel(executor, 'plugins.flutter.io/path_provider').setMethodCallHandler({
      onMethodCall: (call: MethodCall, result: MethodResult): void => {
        try {
          switch (call.method) {
            case 'getApplicationSupportDirectory':
              result.success(this.context.filesDir + '/support');
              return;
            case 'getApplicationDocumentsDirectory':
            case 'getDownloadsDirectory':
              // Link and SFTP must never expose the support directory.
              const documents = this.context.filesDir + '/documents';
              if (!fileIo.accessSync(documents)) fileIo.mkdirSync(documents, true);
              result.success(documents);
              return;
            case 'getTemporaryDirectory':
            case 'getApplicationCacheDirectory':
              result.success(this.context.cacheDir);
              return;
            default:
              result.notImplemented();
          }
        } catch {
          result.error('DIRECTORY_UNAVAILABLE', 'Directory unavailable', null);
        }
      }
    });
    new MethodChannel(executor, 'dev.sshairy.sshairy/assets').setMethodCallHandler({
      onMethodCall: (call: MethodCall, result: MethodResult): void => {
        this.handleAsset(call, result);
      }
    });
    new MethodChannel(executor, 'dev.sshairy.sshairy/mobile_platform').setMethodCallHandler({
      onMethodCall: (call: MethodCall, result: MethodResult): void => {
        this.handleMobile(call, result);
      }
    });
  }

  private async handleMobile(call: MethodCall, result: MethodResult): Promise<void> {
    try {
      if (call.method === 'setKeepScreenOn') {
        const main = await window.getLastWindow(this.context);
        await main.setWindowKeepScreenOn(call.argument('on') as boolean);
        result.success(null);
      } else if (call.method === 'openUrl') {
        const uri = call.argument('url') as string;
        if (!/^https?:\/\//i.test(uri)) {
          result.success(false);
          return;
        }
        await this.context.startAbility({ action: 'ohos.want.action.viewData', uri: uri });
        result.success(true);
      } else {
        result.notImplemented();
      }
    } catch {
      result.error('UNAVAILABLE', 'Operation unavailable', null);
    }
  }

  private async handleAsset(call: MethodCall, result: MethodResult): Promise<void> {
    try {
      const encoder = new util.TextEncoder();
      const attrs: asset.AssetMap = new Map();
      attrs.set(asset.Tag.ALIAS, encoder.encodeInto(call.argument('key') as string));
      switch (call.method) {
        case 'read':
          attrs.set(asset.Tag.RETURN_TYPE, asset.ReturnType.ALL);
          const rows = await asset.query(attrs);
          const bytes = rows[0].get(asset.Tag.SECRET) as Uint8Array;
          result.success(util.TextDecoder.create('utf-8', { fatal: true }).decodeToString(bytes));
          return;
        case 'write':
          attrs.set(asset.Tag.SECRET, encoder.encodeInto(call.argument('value') as string));
          attrs.set(asset.Tag.ACCESSIBILITY, asset.Accessibility.DEVICE_UNLOCKED);
          attrs.set(asset.Tag.CONFLICT_RESOLUTION, asset.ConflictResolution.OVERWRITE);
          await asset.add(attrs);
          result.success(null);
          return;
        case 'delete':
          await asset.remove(attrs);
          result.success(null);
          return;
        default:
          result.notImplemented();
      }
    } catch (e) {
      if ((e as BusinessError).code === asset.ErrorCode.NOT_FOUND && call.method !== 'write') {
        result.success(null);
      } else {
        result.error('ASSET_UNAVAILABLE', 'Secure storage unavailable', null);
      }
    }
  }
}
