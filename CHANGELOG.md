# Sshairy 0.6.1

<!-- zh -->
在 `screen` 和 tmux 里也能使用目录跟随、智能补全和行内 AI，手机互联的终端同样支持。修复了带 `Include` 的 SSH 配置无法导入的问题。

## screen 与 tmux

- 文件面板跟随 `screen`、tmux 内 shell 的当前目录（`6336b27`）。
- 智能补全、历史建议和行内 AI 可以在其中使用。行内 AI 的说明显示在光标旁的浮层里，不写入终端画面（`6336b27`）。
- 在 vim 等其他程序里不会启用。tmux 分屏或处于复制模式时只跟随目录（`6336b27`）。
- 服务器需为 Linux。其中自定义样式的提示符不支持补全和行内 AI，本地终端暂不支持。

## 手机互联

- 镜像终端和经电脑代理连接的终端同样支持上述功能，手机文件面板也会跟随目录（`88843cb`）。
- 需要电脑和手机都更新到 0.6.1，并在电脑上给手机开启「文件」权限。
- 修复电脑正在运行 `screen`、tmux 时打开镜像，手机画面状态与电脑不一致的问题（`88843cb`）。

## 修复

- SSH 配置中的 `Include` 指向配置目录以外时（例如 OrbStack 自动添加的那一行），现在可以正常导入；找不到的 `Include` 只提示，不再阻止导入（`ca08554`，#31）。

感谢 [woodwm](https://github.com/woodwm) 反馈导入问题。

## 下载

- Windows x64 与 ARM64 均提供安装版、无版本号的便携版 EXE，以及供应用内更新使用的 ZIP
- macOS 提供适用于 Apple 芯片和 Intel 的通用 DMG 与 ZIP，使用自签名证书签名
- Linux x64 提供 AppImage 和 deb
- Android 8.0 及以上可选择 `arm64-v8a`、`armeabi-v7a` 或 `x86_64` APK，沿用预览版签名，可直接覆盖安装
- iOS 提供未签名 IPA，需要自行签名后安装
- HarmonyOS 提供未签名 ARM64 HAP，需要自行签名后安装

[查看自 v0.6.0 起的全部提交](https://github.com/Marchen-orz/sshairy/compare/v0.6.0...v0.6.1)
<!-- /zh -->

<!-- en -->
Directory following, completion and inline AI now work inside `screen` and tmux, including in linked terminals on your phone. SSH config files with an `Include` can be imported again.

## screen and tmux

- The file panel follows the directory of the shell inside `screen` or tmux (`6336b27`).
- Completion, history suggestions and inline AI work there. Inline AI notes float beside the cursor instead of being written into the terminal (`6336b27`).
- They stay off in vim and other programs. A split or copy-mode tmux window follows the directory only (`6336b27`).
- The server must run Linux. Custom-styled prompts get no completion or inline AI there, and local terminals are not supported yet.

## Device Link

- Mirrored terminals and terminals proxied through your computer support the same, and the phone's file panel follows the directory too (`88843cb`).
- Update both the computer and the phone to 0.6.1, and turn on the Files permission for the phone on the computer.
- Fixed a mirror opened while the computer was already running `screen` or tmux not matching its screen (`88843cb`).

## Fixes

- An `Include` that points outside the SSH config folder, such as the line OrbStack adds, now imports. A missing `Include` is reported instead of blocking the import (`ca08554`, #31).

Thanks to [woodwm](https://github.com/woodwm) for reporting the import problem.

## Downloads

- Windows x64 and ARM64 each have an installer, a versionless portable EXE, and a ZIP used by in-app updates
- macOS has a universal DMG and ZIP for Apple silicon and Intel, signed with a self-signed certificate
- Linux x64 has an AppImage and a deb
- Android 8.0 and later has separate `arm64-v8a`, `armeabi-v7a`, and `x86_64` APKs signed with the existing preview certificate, so they install over earlier versions
- iOS has an unsigned IPA that you sign yourself before installing
- HarmonyOS has an unsigned ARM64 HAP that you sign yourself before installing

[View all commits since v0.6.0](https://github.com/Marchen-orz/sshairy/compare/v0.6.0...v0.6.1)
<!-- /en -->
