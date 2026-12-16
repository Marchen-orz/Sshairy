# Sshairy 0.4.4

<!-- zh -->
修复 macOS 上 Airy 光标显示错位和终端方向键导航问题。手机端可切换界面风格，侧边面板可拖动收起。

## macOS

- Airy 输入框的光标和选区高亮恢复正常，不再停在行尾。终端连接或刷新状态时不再抢走正在编辑的输入框焦点（#19）。
- 在 shell 提示符下，`⌥←` / `⌥→` 按词移动，`⌘←` / `⌘→` 跳到行首或行尾，不再插入 `;3D` 之类的字符。逐词采纳灰字补全改为 `⌃⌘→`（#18）。

## 外观

- 手机端「我的」页可实时切换晴空、积云和凝露，导航、卡片、底部弹窗和终端按键栏都随风格调整。
- 侧边面板拖过一半即可收起，拖回来会重新展开。凝露标签页加了阴影，积云、凝露和手机端的输入框统一为凹入样式。
- 隐私遮罩改为磨砂效果，完全盖住底下的字符。手机端切换隐私模式更流畅。

## 下载

- Windows x64 与 ARM64 均提供安装版、无版本号的便携版 EXE，以及供应用内更新使用的 ZIP
- macOS 提供适用于 Apple 芯片和 Intel 的通用 DMG 与 ZIP，使用自签名证书签名
- Linux x64 提供 AppImage 和 deb
- Android 8.0 及以上可选择 `arm64-v8a`、`armeabi-v7a` 或 `x86_64` APK，沿用预览版签名，可直接覆盖安装
- iOS 提供未签名 IPA，需要自行签名后安装

[查看自 v0.4.3 起的全部提交](https://github.com/Marchen-orz/sshairy/compare/v0.4.3...v0.4.4)
<!-- /zh -->

<!-- en -->
Fixes the Airy caret and terminal arrow-key navigation on macOS. Switch interface styles on your phone and drag side panels closed.

## macOS

- The Airy caret and selection highlight follow the text again instead of staying at the end of the line. Terminal connection and status updates no longer take focus from the field you are editing (#19).
- At a shell prompt, `⌥←` / `⌥→` move by word and `⌘←` / `⌘→` jump to the start or end of the line instead of inserting text such as `;3D`. Accepting one word of a suggestion moves to `⌃⌘→` (#18).

## Appearance

- Switch between Clear, Cumulus and Dew live from the Me tab on your phone. Navigation, cards, bottom sheets and the terminal key bar follow the style.
- Drag a side panel past halfway to close it, or back to reopen it. Dew tabs gain shadows, and text fields share the same inset look in Cumulus, Dew and on mobile.
- The privacy mask is now frosted and fully hides the characters underneath. Toggling privacy mode on mobile is smoother.

## Downloads

- Windows x64 and ARM64 each have an installer, a versionless portable EXE, and a ZIP used by in-app updates
- macOS has a universal DMG and ZIP for Apple silicon and Intel, signed with a self-signed certificate
- Linux x64 has an AppImage and a deb
- Android 8.0 and later has separate `arm64-v8a`, `armeabi-v7a`, and `x86_64` APKs signed with the existing preview certificate, so they install over earlier versions
- iOS has an unsigned IPA that you sign yourself before installing

[View all commits since v0.4.3](https://github.com/Marchen-orz/sshairy/compare/v0.4.3...v0.4.4)
<!-- /en -->
