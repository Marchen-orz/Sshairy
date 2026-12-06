# Contributing / 贡献指南

感谢你对 Sshairy 的关注，欢迎提交 Issue 和 Pull Request。本项目的 PR 规范比较宽松，只需注意下面几点即可：

## 基本原则

- **改动聚焦**：一个 PR 尽量只解决一个明确的问题或完成一项小功能，避免夹带无关格式化或大范围重构。涉及较大改动或交互调整时，建议先开 Issue 简单沟通一下思路。
- **不要修改版本号和发版日志（CI 会拦截）**：请勿在 PR 中修改 `pubspec.yaml` 里的 `version` 字段、`lib/foundation/app_info.dart` 或 `CHANGELOG.md`，版本号和发版说明由维护者在发版时统一更新。
- **使用特性分支（推荐）**：建议基于最新 `main` 切出单独分支提交 PR，而不是直接从 fork 的 `main` 提交，方便后续补充修改。
- **文案与测试**：
  - 新增或修改的用户可见文案请同步维护中英文 ARB（`lib/l10n/`）。
  - 修复 bug 或新增行为时，欢迎在 `ci_test/` 补充对应测试。
  - 提交前建议本地运行：
    ```bash
    dart run tool/check_imports.dart
    flutter analyze
    flutter test ci_test
    ```
- **安全与隐私**：切勿在代码、日志或测试中提交真实密钥、令牌或个人主机信息。
- 提交记录和标题没有严格的格式要求，写清楚改了什么、为什么改即可。

---

Thanks for contributing to Sshairy! Our PR guidelines are lightweight—just keep these points in mind:

- **Keep PRs focused**: Aim for one bug fix or small improvement per PR, without unrelated reformatting. For larger design or behavior changes, please open an Issue first.
- **Do not edit release metadata (enforced by CI)**: Do not bump `version` in `pubspec.yaml`, modify `lib/foundation/app_info.dart`, or edit `CHANGELOG.md`. Maintainers update versions and changelogs during releases.
- **Topic branches preferred**: Branch off `main` rather than opening a PR directly from your fork's `main`.
- **Localization & checks**: Keep user-facing strings in both `zh` and `en` (`lib/l10n/`), add tests in `ci_test/` when helpful, and run `dart run tool/check_imports.dart`, `flutter analyze`, and `flutter test ci_test` before submitting.
- **No strict commit format**: Clear descriptions of what changed and why are enough.
