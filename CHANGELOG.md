# 更新日志

按 [Keep a Changelog](https://keepachangelog.com/zh-CN/1.1.0/) 整理。已发布版本的日期取自 Git 标签。

## [Unreleased]

## [0.3.1] - 2026-12-31

### 修复

- 添加或编辑远程服务器时，使用系统 SSH 校验主机指纹。选择或输入 `~/.ssh/config` 中的别名后，账号和端口留空即可沿用配置。
- 侧栏「远程主机」下始终显示「连接远程服务器」入口，添加第一台后可以继续添加其他服务器，分别查看连接状态。

## [0.3.0] - 2026-12-29

### 新增

- 界面支持简体中文和英文，跟随 macOS 语言设置。新增中英文工作树评审短演示。
- 历史页可从分支菜单查看所有分支的提交图，保留分叉和合并连线。长分支名自动省略，悬停提交标题可查看标题和正文。
- 设置可添加 Gitea、Forgejo 和 Codeberg 服务器。支持工作树与 PR 关联、查看差异、讨论、审批和合并。Actions 运行记录、任务与日志按服务器接口提供只读访问。
- 发布标签的 CI 可按密钥配置启用 Developer ID 签名和 Apple 公证。
- 可从 Arvello 菜单或设置检查 GitHub Releases，打开下载页或复制 Homebrew 升级命令。
- 设置中显示 glab 状态，支持测试 AI 连接。空仓库页可重新检测 GitHub 和 GitLab 工具。
- 增加 MIT-NC 许可、贡献与安全说明，以及 Issue 和 PR 模板。

### 变更

- Grove 更名为 Arvello。命令行入口改为 `arvello`，新链接使用 `arvello://`，继续识别 `grove://`。
- 应用标识改为 `io.github.jamiefingalden.Arvello`，首次启动时迁移旧偏好并保留已有设置。
- 勾选修改上次提交时自动填充空草稿。历史加载发生异常时可原地重试。
- 补充索引锁、提交身份、Hook、签名和 Git LFS 错误的中文处理建议。

### 安全

- Gitea 访问令牌按 HTTPS 站点分别存入钥匙串。应用启动时只检查 AI 密钥是否存在，使用时再读取。
- API 密钥改为显式保存，非本机明文 HTTP 地址会显示警告。
- AI diff 在预算裁剪前脱敏疑似凭据，并提示替换数量。

### 从未发布的 Grove 0.2.1 延续的改动

- 提供中英文快速入门，涵盖 Homebrew 安装、首次启动、工作树和 PR/MR 检出。
- CI 根据 DMG 的 SHA-256 生成 Homebrew Cask 文件并将其附到 Release。

## [0.2.0] - 2026-10-10

### 新增

- 支持查看 CI/CD 流水线、任务和日志，推送后可跟踪执行结果。
- 支持通过 SSH 管理远程仓库、创建和推送标签、使用 AI 生成附注说明。

### 变更

- 重排评审详情页，支持在讨论与代码之间跳转、筛选讨论和处理行内意见。
- 大型 diff 可分组审查，AI 重审会结合历史讨论。按项目启用后可自动审查新请求。

[Unreleased]: https://github.com/JamieFingalden/Arvello/compare/v0.3.1...HEAD
[0.3.1]: https://github.com/JamieFingalden/Arvello/releases/tag/v0.3.1
[0.3.0]: https://github.com/JamieFingalden/Arvello/releases/tag/v0.3.0
[0.2.0]: https://github.com/JamieFingalden/Arvello/releases/tag/v0.2.0
