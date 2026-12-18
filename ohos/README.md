# HarmonyOS · 实验版 · ARM64 HAP

使用 [OpenHarmony-SIG Flutter](https://gitcode.com/openharmony-sig/flutter_flutter/tree/oh-3.47.9-candidate.0) 3.47.9（Dart 3.13.7）、Python 3.10+ 和 DevEco Studio，安装 HarmonyOS API 26 SDK（最低兼容 API 17）。按社区说明配置 HOS_SDK_HOME、JDK、Node、ohpm、hvigor 和 hdc。请保留 Git 标签，浅克隆可能使 Flutter 版本被识别为 0.0.0。

Use the community SDK alongside upstream Flutter. Install DevEco Studio with HarmonyOS API 26 and JDK 21, then configure the native tools following the SDK guide. Run these PowerShell commands from the repository root. Adjust the SDK path for your machine.

```powershell
git clone --branch oh-3.47.9-candidate.0 --single-branch https://gitcode.com/openharmony-sig/flutter_flutter.git D:/dev/flutter-ohos
git -C D:/dev/flutter-ohos checkout 61dd07a40bf7eaadbc296753584f4e2524bbaf9d
$env:FLUTTER_OHOS_STORAGE_BASE_URL = 'https://repo.huaweicloud.com/flutter-ohos'
$f = 'D:/dev/flutter-ohos/bin/flutter.bat'
& $f doctor -v
python -X utf8 tool/prepare_ohos.py $f
Set-Location build/ohos-workspace
& $f pub get
& $f test --no-pub ohos/form_factor_test.dart
& $f build hap --release --no-codesign --target-platform ohos-arm64
```

在 DevEco Studio 打开生成目录下的 ohos 工程，配置本地签名后运行。每次修改源码后从仓库根目录重新准备工作区，生成目录内的改动可能被覆盖。不要提交证书或签名配置。

Open the generated ohos project in DevEco Studio and configure local signing for device deployment. Re-run preparation after source changes. The generated workspace is disposable. Keep signing credentials outside the repository.

The preparation script copies the locked flutter_riverpod and xterm2 packages into the build directory. Riverpod uses the SDK's HarmonyOS-aware Material library, and terminal shortcuts share Android's key bindings. The original Pub cache and project lockfile stay unchanged.

Without DevEco Studio, skip the native pub get and HAP steps after preparation. Use the test command above and `& $f build bundle --no-pub` for a Flutter-only check.

## 验证范围 · Scope

v0.4.4 之后的版本随其他平台在 [Releases](https://github.com/Marchen-orz/Sshairy/releases/latest) 提供 `sshairy-<version>-ohos-arm64-unsigned.hap`。安装前需使用自己的证书和匹配设备的调试 Profile 签名。也可以按上文从源码构建并通过 DevEco Studio 调试。

手机和平板共用移动工作区。凭据使用 Asset Store Kit。设备互联支持配对码和系统扫码，文件访问受系统选择器授权限制。生物识别依赖设备支持及录入状态。后台仅申请系统允许的短时延迟挂起，连接仍可能中断。检查更新会打开发布页，新包仍需签名。

[GitHub Actions](https://github.com/Marchen-orz/Sshairy/actions/workflows/ohos.yml) includes HarmonyOS in releases after v0.4.4 and checks the unsigned ARM64 HAP, native libraries, ArkTS bytecode and Flutter assets. Sign with your own certificate and a matching debug profile before installing. Device testing is pending for SSH, SFTP, secret storage, pairing by code or QR, file selection and biometric unlock. Background suspension can only be delayed briefly. Updates open the release page and require signing again.
