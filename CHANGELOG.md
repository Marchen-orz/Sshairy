# Sshairy 0.5.1

<!-- zh -->
可以为主机设置到期时间，临近到期时收到提醒。SSH 认证失败后，可直接重新输入密码或换一种认证方式。

## 主机到期

- 主机表单新增到期时间，精确到秒，可手动输入或用日期选择器设置，默认无期限（`ffd387c`）。
- 7 天内到期或已过期的主机，名称旁会显示剩余时间或「已过期」。列表上方汇总数量，点开可查看全部并进入编辑（`ffd387c`）。
- 启动时如有这类主机，会自动打开到期列表（`ffd387c`）。

## SSH 连接

- 认证失败后会弹出窗口，可重新输入密码，或改用私钥、私钥加密码、SSH Agent，无需先去编辑主机（`62bed83`）。
- 勾选「记住」后，新的密码和认证方式只在认证成功后保存（`62bed83`）。

## 修复

- 修复 Linux 上无法正常拖动窗口的问题（`84157f0`）。

## 下载

- Windows x64 与 ARM64 均提供安装版、无版本号的便携版 EXE，以及供应用内更新使用的 ZIP
- macOS 提供适用于 Apple 芯片和 Intel 的通用 DMG 与 ZIP，使用自签名证书签名
- Linux x64 提供 AppImage 和 deb
- Android 8.0 及以上可选择 `arm64-v8a`、`armeabi-v7a` 或 `x86_64` APK，沿用预览版签名，可直接覆盖安装
- iOS 提供未签名 IPA，需要自行签名后安装
- HarmonyOS 提供未签名 ARM64 HAP，需要自行签名后安装

[查看自 v0.5.0 起的全部提交](https://github.com/Marchen-orz/sshairy/compare/v0.5.0...v0.5.1)
<!-- /zh -->

<!-- en -->
Set an expiry time on a host and get reminded as it approaches. When SSH authentication fails, re-enter the password or switch methods on the spot.

## Host expiry

- The host form has an expiry time, accurate to the second. Type it or use the date picker; hosts have no expiry by default (`ffd387c`).
- Hosts that have expired or expire within 7 days show the time left or "Expired" next to their name. A line above the list counts them and opens the full list, where you can edit each host (`ffd387c`).
- The expiry list opens at startup when any host needs attention (`ffd387c`).

## SSH connections

- When authentication fails, a dialog lets you re-enter the password or switch to a private key, a key plus password, or the SSH agent, without editing the host first (`62bed83`).
- With Remember checked, the new password and method are saved only after authentication succeeds (`62bed83`).

## Fixes

- Fixed window dragging on Linux (`84157f0`).

## Downloads

- Windows x64 and ARM64 each have an installer, a versionless portable EXE, and a ZIP used by in-app updates
- macOS has a universal DMG and ZIP for Apple silicon and Intel, signed with a self-signed certificate
- Linux x64 has an AppImage and a deb
- Android 8.0 and later has separate `arm64-v8a`, `armeabi-v7a`, and `x86_64` APKs signed with the existing preview certificate, so they install over earlier versions
- iOS has an unsigned IPA that you sign yourself before installing
- HarmonyOS has an unsigned ARM64 HAP that you sign yourself before installing

[View all commits since v0.5.0](https://github.com/Marchen-orz/sshairy/compare/v0.5.0...v0.5.1)
<!-- /en -->
