# HarmonyOS · 实验性源码构建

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

手机和平板共用移动工作区。SFTP 与设备互联只能访问应用文档目录，配置另存。凭据由 Asset Store Kit 管理，超出系统限制时保存失败。互联可用配对码，暂未接入扫码、系统文件选择器、生物识别和后台保活。

[GitHub Actions](https://github.com/Marchen-orz/Sshairy/actions/workflows/ohos.yml) 已验证 ARM64 Release 原生打包。成功运行后可在 Artifacts 下载未签名 HAP 和 SHA256SUMS，保留 7 天。安装前需要自行签名，尚未完成真机验证。

The HarmonyOS HAP workflow builds an unsigned ARM64 release, checks the archive, native libraries, ArkTS bytecode and Flutter assets, and retains the HAP and SHA256SUMS for seven days. No signed HAP is published. Signing, SSH, SFTP, Device Link and secret persistence still need device verification. Pair by code. QR scanning, system file pickers, biometric lock and background keep-alive are unavailable.
