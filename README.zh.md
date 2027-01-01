<div align="center">

<img src="media/zh/cover.png" alt="Sshairy · Windows / macOS / Linux / Android / iOS / HarmonyOS（实验性）" width="100%">

[官网](https://sshairy.marchen.top/zh/) · [使用场景](#使用场景) · [功能](#功能) · [Airy](#airy) · [手机互联](#手机互联) · [主题](#主题) · [性能](#性能) · [初衷](#初衷) · [获取](#获取) · [English](README.md)

![预览版](https://img.shields.io/badge/preview-0.6.1-2E6EF7?style=flat-square&labelColor=1F3A5F)
![平台](https://img.shields.io/badge/platforms-Windows%20%7C%20macOS%20%7C%20Linux%20%7C%20Android%20%7C%20iOS%20%7C%20HarmonyOS%20%28experimental%29-2E6EF7?style=flat-square&labelColor=1F3A5F)
[![Flutter](https://img.shields.io/badge/Flutter-native-5AB6FF?style=flat-square&labelColor=1F3A5F)](https://flutter.dev)
![AI](https://img.shields.io/badge/AI-Airy-3CC9A7?style=flat-square&labelColor=1F3A5F)
[![LINUX DO](https://img.shields.io/badge/community-LINUX%20DO-F5A623?style=flat-square&labelColor=1F3A5F)](https://linux.do)

</div>

**Sshairy** 是一款跨平台 SSH 客户端，覆盖 **Windows、macOS、Linux、Android、iOS**，并提供 **HarmonyOS（鸿蒙）实验版**。在电脑上用分屏终端管理多台服务器，在手机上直接连接，或通过设备互联接手电脑上的会话。

- **AI 就在终端里**：在终端提示符下直接输入需求，Airy 会以 ✦ 行分步说明并将命令填好等你回车；命令执行失败时行旁会出现修复图标，输入时补全建议会以灰字直接接在光标后
- **手机随时接手**：镜像电脑会话、通过电脑代理连接主机、双向互传文件，Airy 的操作请求在手机上一点即可批准
- **一套工具，多个客户端**：Airy 内置的 42 个工具经你授权后，同样可供 Claude Code、Codex 等 MCP 客户端调用

<table>
<tr>
<td><img src="media/zh/qq-group.jpg" alt="Sshairy 交流反馈群 QQ 二维码（群号 1042344464）" width="160"></td>
<td>
<b>交流反馈</b><br><br>
欢迎扫码或搜索群号 <code>1042344464</code> 加入 <b>Sshairy 交流反馈群</b>（QQ），反馈问题、提出建议或交流使用体验；也可在 <a href="https://github.com/Marchen-orz/sshairy/issues">GitHub Issues</a> 提交
</td>
</tr>
</table>

<img src="media/zh/preview.gif" alt="Sshairy 演示：快速启动、一个窗口管理所有服务器、灰字补全、行内 AI 任务、Airy 审批、手机互联、主题和实测性能" width="100%">

<img src="media/zh/workspace.png" alt="Sshairy 窗口：两台服务器上的三个终端分屏、实时监控卡片和进行中的文件传输" width="100%">

## 使用场景

### 一句话，终端自己查

在终端提示符下写下需求，点击 Airy 图标。Airy 会自动排查日志、定位已停止的容器，并逐步填好所需命令；你可以逐条按回车执行，也可以开启自动执行，交由它完成剩余步骤。

<img src="media/zh/case-task.gif" alt="行内 AI 任务：提示符里的一句话变成 ✦ 行和命令，逐条回车，找到并重启崩溃的容器" width="100%">

### 打错了一键修，没打完帮你补

服务名拼错导致命令失败后，下一行提示符旁会出现修复图标。点击一下，Airy 便会指出错误原因并填好正确命令。输入命令时稍作停顿，灰字补全会直接接在光标后，按 `→` 即可采纳。

在 macOS 的命令行提示符下，按 `⌥←` 或 `⌥→` 逐词移动光标，按 `⌘←` 或 `⌘→` 跳到行首或行尾。只想采纳灰字中的下一个词时，按 `⌃⌘→`。

<img src="media/zh/case-fix.gif" alt="systemctl restart 失败后出现修复图标，Airy 填好正确命令；随后 AI 灰字在光标后补全下一条命令" width="100%">

### 不在电脑前，手机上也能批

离开工位时，手机可实时镜像电脑端终端。当 Airy 请求重启容器时，手机会弹出审批提示，轻点一下即可批准。

<img src="media/zh/case-link.gif" alt="手机镜像电脑终端，收到 Airy 重启容器的请求，一点批准，电脑继续完成任务" width="100%">

## 功能

<img src="media/zh/features.png" alt="主机库、带 AI 灰字的补全、双栏 SFTP、实时监控与端口转发" width="100%">

<table>
<tr><td><b>连接</b></td><td>主机分组、标签、置顶与搜索；支持密码与密钥认证、内置 Ed25519 密钥生成，支持跳板机与代理</td></tr>
<tr><td><b>终端</b></td><td>多标签页、拖拽分屏、本地 Shell、终端搜索、断线重连与布局恢复</td></tr>
<tr><td><b>文件</b></td><td>双栏 SFTP、双向目录同步、内置浮动文本编辑器、传输队列、单文件断点续传、冲突处理及外部编辑器联动</td></tr>
<tr><td><b>监控</b></td><td>通过 SSH 实时查看 CPU、内存、磁盘与进程，服务端无需安装任何组件</td></tr>
<tr><td><b>工具</b></td><td>本地、远程、动态端口转发；命令片段、1,453 套 Shell 命令补全规则与 AI 灰字补全</td></tr>
<tr><td><b>同步</b></td><td>电脑与手机端均支持端到端加密的 WebDAV 多端同步（坚果云、Nextcloud、群晖等，支持按类同步、三方合并与历史版本回滚，可同目录互通或分目录隔离）；手机端也支持通过电脑互联同步</td></tr>
<tr><td><b>体验</b></td><td>现代原生界面，分屏、标签页与面板切换顺手流畅；支持主机密钥校验、系统凭据存储、中英文界面与自定义快捷键</td></tr>
<tr><td><b>手机</b></td><td>Android / iOS 预览版：全屏触控终端、命令草稿箱、双栏 SFTP、Airy 与生物识别应用锁（Android 支持后台保活）</td></tr>
</table>

## Airy

Airy 既常驻于终端侧栏，也深度融入终端内部，配备 **42 个工具**，可管理主机、远程文件、命令、会话、布局与设置。支持接入你自己的 Anthropic 或 OpenAI 兼容模型，放权到什么程度完全由你决定。

- **Agent**：根据你的描述分步拆解并处理任务
- **行内任务**：直接在终端提示符下提出需求，✦ 行会说明每一步思路，并将下一条命令填好等你回车；也可针对当前任务开启自动执行
- **AI 补全**：以灰字接在光标后，按 `→` 即可采纳；在空提示符下还能预测下一条命令
- **一键修复**：在执行失败的命令旁显示修复图标，点击即可查看原因并给出修复命令

<img src="media/zh/task.png" alt="终端里的行内 AI 任务：✦ 行说明每一步，重启命令停在「自动执行」开关旁等你回车；旁边是一条失败的 systemctl 命令和 Airy 的修复" width="100%">

提供四档权限，覆盖从只看不动到完全放手：**观察、确认、自动确认、全自动**。默认为「确认」模式，每次操作前都会展示目标主机与具体内容，经你批准后再执行。

<img src="media/zh/airy.png" alt="Airy 诊断一个出错的接口，在重启容器前请求批准，旁边是 Claude Code 的 MCP 连接确认" width="100%">

## MCP / Skill

在 **设置 → MCP / Skill** 中选择审批档位，再开启 Claude Code、Codex、Zcode、DeepSeek Harness 或 Antigravity（`agy` CLI 和 IDE）对应的开关。开启后会自动安装连接配置与 Skill；客户端首次接入时，需在 Sshairy 内确认授权。MCP 与内置 Airy 共用同一套工具集，涵盖 SSH 命令与后台任务、文件管理与传输、终端上下文、工作区、主机、设置及端口转发。

**主机确认**在每次会话中对每台主机仅询问一次。**模型审核**还会逐次审核符合条件的工具调用。**范围内自动**在选定主机上直接执行，无需主机确认与模型审核。默认情况下，访问已有终端和授权访问本地文件仍需确认。你可以在 MCP 设置中查看审计记录，随时撤销客户端接入权限。

如需无人值守，打开 **设置 → AI → 自动模式免审批** 并确认风险。MCP 仍限于已勾选的目标，访问本地文件需勾选本机。此开关也会让 **全自动** 模式下的 Airy 访问所有可用主机和本机。两者都能直接执行命令、删除文件和传输数据，无需逐次确认。开关默认关闭，开启后重启仍生效。

## 手机互联

扫码或在局域网内发现电脑即可完成配对，互联通道全程采用端到端加密

- **镜像**：在手机上实时查看并操作电脑端终端；电脑上已打开但尚未连接的标签页会显示为「待连接」，轻点即可由电脑发起连接
- **代理**：从手机通过电脑中转连接主机，直接复用电脑上保存的凭据
- **文件与剪贴板**：支持已共享文件与剪贴板文本的双向传输，也可直接打开镜像会话对应的远程文件
- **审批**：在手机端直接处理 Airy 与 MCP 的操作审批请求
- **同步**：将主机列表、命令片段、主机信任记录与 AI 配置同步至手机；同步已保存的密码时需在电脑端确认

<img src="media/zh/link.png" alt="电脑上的手机互联面板显示配对码，旁边两部手机：一部在互联页显示待批的 Airy 请求，另一部镜像电脑终端" width="100%">

<img src="media/zh/case-pair.gif" alt="手机扫电脑上的配对码完成互联；点同步配置，主机、片段和信任密钥同步过来，6 个已保存的密码先在电脑上确认，随后手机主机页出现同步来的主机" width="100%">

<img src="media/zh/case-handoff.gif" alt="手机点开电脑上待连接的标签，电脑连接、手机镜像；长按主机在电脑上新开标签，手机输入的命令两边同时执行" width="100%">

## 主题

提供冰蓝薄荷、薄荷绿、紫罗兰、落日橙、深海蓝、樱花粉六套配色，贯穿界面、终端与 Airy 形象，完整适配浅色与深色模式

<img src="media/zh/themes.png" alt="同一个窗口在六套主题、浅色与深色下的样子，以及各自的 Airy" width="100%">

## 性能

**0.62 秒启动，空闲内存 131 MiB**，与 Netcatty 相比，空闲内存降低约 **71%**，启动速度快约 **4 倍**

<img src="media/zh/performance.png" alt="十款 SSH 客户端的启动时间与空闲内存，从低到高排列" width="100%">

<details>
<summary>完整对比</summary>

<!-- benchmark-table -->

| 客户端 | 启动 | 空闲内存 | 磁盘占用 |
|---|---:|---:|---:|
| **Sshairy** | **0.62 秒** | **131.3 MiB** | **97.4 MiB** |
| Netcatty | 2.60 秒 | 446.8 MiB | 471.8 MiB |
| FinalShell | 7.55 秒 | 333.9 MiB | 189.4 MiB |
| WindTerm | 1.33 秒 | 73.9 MiB | 75.8 MiB |
| electerm | 2.98 秒 | 414.6 MiB | 365.9 MiB |
| Wave Terminal | 2.34 秒 | 500.2 MiB | 616.1 MiB |
| Tabby | 1.91 秒 | 480.8 MiB | 481.4 MiB |
| Termius | 9.74 秒 | 1115.3 MiB | 557.8 MiB |
| MobaXterm | 3.54 秒 | 104.4 MiB | 47.1 MiB |
| Xshell | 3.01 秒 | 35.8 MiB | 102.6 MiB |

<!-- /benchmark-table -->

</details>

**下载体积 27 MiB，解压后 97.4 MiB，单进程原生运行**，内置 1,453 套 Shell 命令补全规则

<img src="media/zh/footprint.png" alt="十款 SSH 客户端的下载体积，以及 Sshairy 应用目录的构成" width="100%">

## 初衷

这些年用过不少 SSH 客户端，总觉得差点意思。后来长期用 FinalShell，操作相对顺手，但启动慢、界面不够现代、占用偏高，也缺乏 AI 能力，这些问题一直困扰着我，相信也有不少人有同感。

最近得闲，于是我下定决心自己做一款占用低、AI 真正融入工作流、界面现代、交互流畅的 SSH 客户端。我把它命名为 Sshairy，取自 SSH + Airy 的结合（这个名字也很巧妙地蕴含了“Ai”“hair”等单词——hair 算是个意外，不过程序员常常与“hair”有些渊源 Orz...），意在打造一款轻量、现代、流畅易用的 SSH 客户端。

Sshairy 花了我不少心血，也借鉴了同类软件里做得好的地方。目前主要自用，仍有不少不足；希望能在开源社区的共同维护下，把它做得越来越好~

## 获取

安装包可在 [GitHub Releases](https://github.com/Marchen-orz/sshairy/releases) 下载，版本更新记录见 [更新日志](CHANGELOG.md)

| 平台 | 安装包 |
|---|---|
| Windows（x64 / ARM64） | `setup.exe`（当前用户安装版），`portable.exe`（绿色便携版，免安装直接运行） |
| macOS（Apple 芯片与 Intel） | 通用 DMG 或 ZIP（早期构建） |
| Linux x64 | AppImage 或 `.deb`（早期构建） |
| Android 8.0 及以上 | 提供 `arm64-v8a`、`armeabi-v7a` 和 `x86_64` 三种架构的预览版 APK |
| iOS 15 及以上 | 未签名 `.ipa`（需自行签名或通过侧载工具安装） |
| HarmonyOS 5.0.5+ (API 17) | 从 v0.4.4 之后的版本起随其他平台统一发布未签名 ARM64 HAP · [安装前需自行签名](ohos/README.md)，实验版待真机验证 |

桌面端安装包暂未进行代码签名。Windows 首次运行时可能触发 SmartScreen 提示（点击「更多信息 → 仍要运行」即可）；macOS 可右键点击应用选择「打开」，或在「系统设置 → 隐私与安全性」中放行；Android 预览版 APK 使用开发签名，iOS 提供未签名 `.ipa`，需自行签名安装。

从源码构建需要 Flutter 3.47.9 / Dart 3.13.7，Windows 平台还需安装 Visual Studio 的 **使用 C++ 的桌面开发**工作负载：

```sh
flutter pub get
flutter run -d windows
```

打包 Windows 安装程序（需安装 [Inno Setup 6](https://jrsoftware.org/isinfo.php)；如未安装，可附加 `-SkipInstaller` 参数仅生成便携包）：

```powershell
./tool/package_windows.ps1
```

在 macOS 或 Linux 上运行 `bash tool/package_unix.sh`，即可生成 DMG/ZIP 或 AppImage/deb 安装包

## Star History

<a href="https://www.star-history.com/?repos=marchen-orz%2Fsshairy&type=date&legend=top-left">
 <picture>
   <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/chart?repos=marchen-orz/sshairy&type=date&theme=dark&legend=top-left" />
   <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/chart?repos=marchen-orz/sshairy&type=date&legend=top-left" />
   <img alt="Star History Chart" src="https://api.star-history.com/chart?repos=marchen-orz/sshairy&type=date&legend=top-left" />
 </picture>
</a>

## 许可证

[MIT](LICENSE)

<div align="center">

[English](README.md) · [中文](README.zh.md)

</div>
