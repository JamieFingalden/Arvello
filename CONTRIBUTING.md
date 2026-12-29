# 参与 Arvello 开发

Arvello 是原生 macOS Git 客户端。开始前请阅读 [MIT-NC 许可](LICENSE)，商业使用须事先取得版权持有人的书面授权。安全问题请按[安全策略](SECURITY.md)私密报告。

## 准备环境

使用 macOS 14 或更高版本，安装带 Swift 6 的 Xcode 或命令行工具，并确认终端能运行 `git`。本地开发无需登录托管平台。验证 GitHub 或 GitLab 功能时，分别使用 `gh` 或 `glab` 登录测试账号。

在仓库根目录运行以下命令。

```sh
swift build
swift test
swift run Arvello
```

调试单个用例时可运行 `swift test --filter Batch1FoundationTests`。提交 PR 前请运行完整测试，注明无法验证的环境和原因。

## 准备小步 PR

- 每个 PR 解决一个问题。先描述复现步骤和预期结果，再说明改动如何解决根因。大范围调整请先在 Issue 讨论。
- 复用项目实现和系统框架，保持零第三方依赖。注释和日志使用中文，文本保存为 UTF-8 无 BOM。
- 修复缺陷时补充可复现的回归测试。涉及 Git 写操作时使用临时仓库，测试后清理。界面变化请附截图或录屏。
- 检查差异，排除无关格式化和本地配置。提交前移除凭据、私有仓库路径以及截图中的敏感信息。
