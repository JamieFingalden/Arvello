# 安全策略

## 私密报告漏洞

请通过 [Arvello 的 GitHub Security Advisories](https://github.com/JamieFingalden/Arvello/security/advisories/new) 私密报告。提供受影响的 Arvello 与 macOS 版本、复现步骤、预期与实际结果，以及可能暴露的数据或权限。请用虚构凭据和最小示例仓库复现。

若未看到私密报告入口，可参考 [GitHub 私密报告说明](https://docs.github.com/en/code-security/how-tos/report-and-fix-vulnerabilities/report-privately)，在公开 Issue 中仅询问私密联系方式。请勿在 Issue、PR 或截图里披露漏洞细节、真实密钥或私有代码。

## 安全边界

- Arvello 以当前用户权限调用 Git。GitHub 和 GitLab 认证交给 `gh` 和 `glab`，远程连接使用系统 `ssh` 的密钥、代理和主机信任配置。仅打开可信仓库，注意本地 Hook 和远程命令的执行权限。
- Gitea、Forgejo 和 Codeberg 通过 HTTPS 访问。测试连接会把令牌发往填写的服务器，请先核对地址。令牌保存在 macOS 钥匙串，不参与配置导出；移除服务器时同时删除对应令牌。
- OpenAI 兼容 API 的密钥保存在 macOS 钥匙串。测试连接会将密钥发送至所填服务，启用 AI 生成或审查后，相关代码与上下文也可能发送给服务商。请先核对地址和数据使用政策，非本机地址请使用 HTTPS。
- AI 调用日志仅保留最近三天的调用元数据及用量，不保存密钥、提示词和模型正文。分享日志或 `--doctor` 输出前仍需检查仓库名、路径、主机和账号信息。
- AI 审查会按路径排除疑似凭据文件的内容。进入 diff 预算处理的文本还会按内容脱敏，包括 PEM 私钥、已知令牌、Bearer 凭据和常见密钥赋值。规则可能漏掉自定义格式、拆分的密钥及 diff 以外的敏感信息。请在发送前检查改动，发现泄露后立即撤销或轮换相关凭据。
