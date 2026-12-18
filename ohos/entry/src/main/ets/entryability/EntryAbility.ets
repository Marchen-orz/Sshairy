import { FlutterAbility, FlutterEngine } from '@ohos/flutter_ohos';
import MethodChannel, { MethodResult } from '@ohos/flutter_ohos/src/main/ets/plugin/common/MethodChannel';
import MethodCall from '@ohos/flutter_ohos/src/main/ets/plugin/common/MethodCall';
import { asset } from '@kit.AssetStoreKit';
import { util } from '@kit.ArkTS';
import { BusinessError } from '@kit.BasicServicesKit';
import { fileIo, fileUri, picker } from '@kit.CoreFileKit';
import { scanBarcode, scanCore } from '@kit.ScanKit';
import { userAuth } from '@kit.UserAuthenticationKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { window } from '@kit.ArkUI';
import { GeneratedPluginRegistrant } from '../plugins/GeneratedPluginRegistrant';

export default class EntryAbility extends FlutterAbility {
  private keepAliveReason: string = '';
  private suspendId: number = -1;

  private releaseDelay(): void {
    if (this.suspendId < 0) return;
    const id = this.suspendId;
    this.suspendId = -1;
    try {
      backgroundTaskManager.cancelSuspendDelay(id);
    } catch {
      // The system may already have revoked the delay.
    }
  }

  onBackground(): void {
    super.onBackground();
    if (!this.keepAliveReason || this.suspendId >= 0) return;
    try {
      const delay = backgroundTaskManager.requestSuspendDelay(this.keepAliveReason, () => {
        if (this.suspendId === delay.requestId) this.releaseDelay();
      });
      this.suspendId = delay.requestId;
    } catch {
      // Quota exhausted. The normal reconnect path runs on resume.
    }
  }

  onForeground(): void {
    super.onForeground();
    this.releaseDelay();
  }

  onDestroy(): void {
    this.releaseDelay();
    super.onDestroy();
  }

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
    new MethodChannel(executor, 'plugins.flutter.io/file_selector').setMethodCallHandler({
      onMethodCall: (call: MethodCall, result: MethodResult): void => {
        this.pickDocument(call, result);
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

  private async pickDocument(call: MethodCall, result: MethodResult): Promise<void> {
    try {
      const dialog = new picker.DocumentViewPicker(this.context);
      if (call.method === 'getSavePath') {
        const options = new picker.DocumentSaveOptions();
        const name = call.argument('suggestedName') as string;
        if (name) options.newFileNames = [name];
        const saved = await dialog.save(options);
        result.success(saved.length ? new fileUri.FileUri(saved[0]).path : null);
        return;
      }
      const folder = call.method === 'getDirectoryPath' || call.method === 'getDirectoryPaths';
      if (!folder && call.method !== 'openFile') {
        result.notImplemented();
        return;
      }
      const select = new picker.DocumentSelectOptions();
      const multiple = folder ? call.method === 'getDirectoryPaths' : call.argument('multiple') === true;
      select.maxSelectNumber = multiple ? 100 : 1;
      if (folder) select.selectMode = picker.DocumentSelectMode.FOLDER;
      const selected = await dialog.select(select);
      const paths = selected.map((uri: string) => new fileUri.FileUri(uri).path);
      result.success(paths.length === 0 ? null : (folder && !multiple ? paths[0] : paths));
    } catch {
      // A cancelled picker must never fall back to an unselected path.
      result.success(null);
    }
  }

  private biometricTypes(): userAuth.UserAuthType[] {
    const types: userAuth.UserAuthType[] = [];
    for (const type of [userAuth.UserAuthType.FINGERPRINT, userAuth.UserAuthType.FACE]) {
      try {
        userAuth.getAvailableStatus(type, userAuth.AuthTrustLevel.ATL1);
        types.push(type);
      } catch {
        // Missing sensor or no enrollment.
      }
    }
    return types;
  }

  private async authenticate(title: string): Promise<boolean> {
    const types = this.biometricTypes();
    if (types.length === 0) return false;
    const random = await cryptoFramework.createRandom().generateRandom(16);
    const auth = userAuth.getUserAuthInstance({
      challenge: random.data, authType: types, authTrustLevel: userAuth.AuthTrustLevel.ATL1
    }, { title: title });
    return new Promise<boolean>((resolve) => {
      auth.on('result', {
        onResult: (response: userAuth.UserAuthResult): void => {
          resolve(response.result === userAuth.UserAuthResultCode.SUCCESS);
          auth.off('result');
        }
      });
      auth.start();
    });
  }

  private async handleMobile(call: MethodCall, result: MethodResult): Promise<void> {
    try {
      if (call.method === 'scanQr') {
        const scan = await scanBarcode.startScanForResult(this.context, {
          scanTypes: [scanCore.ScanType.QR_CODE], enableMultiMode: false, enableAlbum: true
        });
        result.success(scan.originalValue);
      } else if (call.method === 'canAuthenticateBiometric') {
        result.success(this.biometricTypes().length > 0);
      } else if (call.method === 'authenticateBiometric') {
        result.success(await this.authenticate(call.argument('title') as string));
      } else if (call.method === 'startKeepAlive') {
        this.keepAliveReason = call.argument('subtitle') as string;
        result.success(true);
      } else if (call.method === 'stopKeepAlive') {
        this.keepAliveReason = '';
        this.releaseDelay();
        result.success(null);
      } else if (call.method === 'setKeepScreenOn') {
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
