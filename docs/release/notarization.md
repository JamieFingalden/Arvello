# 签名与公证

CI 默认生成临时签名（ad-hoc）的 DMG。仅推送版本标签并配置以下五个 secrets 后，CI 才会改用 Developer ID 签名，并在发布前完成 Apple 公证。用户首次打开时就不会再被 Gatekeeper 拦截。未配置时流程和以前一样，不会失败。

公证需要 [Apple Developer Program](https://developer.apple.com/programs/) 会员资格（99 美元/年）。免费账号的 Apple Development 证书只能用于本机调试，签出的包无法公证。

## 1. 准备 Developer ID Application 证书

1. 在 [Certificates](https://developer.apple.com/account/resources/certificates/list) 新建 **Developer ID Application** 证书，按提示用「钥匙串访问」生成 CSR。
2. 下载并双击安装证书。在「钥匙串访问 → 我的证书」中右键该证书（展开后应带有私钥），导出为 `.p12`，设置导出密码。
3. 转为 base64，复制到剪贴板：

   ```sh
   base64 -i DeveloperID.p12 | pbcopy
   ```

## 2. 准备 App Store Connect API 密钥

公证使用 API 密钥认证，不需要 Apple ID 密码或 App 专用密码。

1. 在 [App Store Connect → 用户和访问 → 集成 → App Store Connect API](https://appstoreconnect.apple.com/access/integrations/api) 生成团队密钥，角色选 **Developer**。
2. 下载 `AuthKey_XXXXXXXXXX.p8`。这个文件只能下载一次。
3. 记下页面上的 **Key ID** 和 **Issuer ID**。

## 3. 配置仓库 secrets

在 GitHub 仓库 **Settings → Secrets and variables → Actions** 中添加：

| Secret | 内容 |
| --- | --- |
| `DEVELOPER_ID_CERT_P12` | 第 1 步得到的 base64 文本 |
| `DEVELOPER_ID_CERT_PASSWORD` | 导出 `.p12` 时设置的密码 |
| `NOTARY_API_KEY` | `.p8` 文件的完整内容，包括 `-----BEGIN PRIVATE KEY-----` 首尾两行 |
| `NOTARY_API_KEY_ID` | Key ID |
| `NOTARY_API_ISSUER_ID` | Issuer ID |

也可以用 `gh` 配置：

```sh
gh secret set DEVELOPER_ID_CERT_P12 < <(base64 -i DeveloperID.p12)
gh secret set DEVELOPER_ID_CERT_PASSWORD
gh secret set NOTARY_API_KEY < AuthKey_XXXXXXXXXX.p8
gh secret set NOTARY_API_KEY_ID --body XXXXXXXXXX
gh secret set NOTARY_API_ISSUER_ID --body xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx
```

五项必须全部配置。缺任何一项，CI 都会回退到临时签名。

## CI 做了什么

1. 把证书导入一个临时钥匙串，作业结束时删除。
2. `scripts/build.sh` 读取 `ARVELLO_SIGN_IDENTITY`，以 Hardened Runtime 和安全时间戳签名 App。
3. 打包后签名 DMG，用 `notarytool submit --wait` 提交公证，等待最长 20 分钟。
4. `stapler staple` 把公证票据钉进 DMG，离线安装也能通过校验，然后用 `spctl` 复核。
5. 钉票据之后才计算 SHA-256，因为 stapler 会改写 DMG。生成的 `arvello.rb` 会去掉「仍要打开」的提示。

普通分支、手动构建和所有 pull request 均跳过证书导入和公证。

## 本地构建

钥匙串中有 Developer ID Application 证书时，`scripts/build.sh` 会优先使用它，其次是 Apple Development 证书，最后才用临时签名。也可以显式指定：

```sh
ARVELLO_SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" zsh scripts/build.sh
```

本地构建只签名，不提交公证。需要手动公证时：

```sh
xcrun notarytool submit dist/Arvello-0.3.0.dmg --key AuthKey_XXXXXXXXXX.p8 \
  --key-id XXXXXXXXXX --issuer xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx --wait
xcrun stapler staple dist/Arvello-0.3.0.dmg
```

## 排查

- **公证被拒（Invalid）**：运行 `xcrun notarytool log <submission-id> --key ... --key-id ... --issuer ...` 查看原因。常见原因是某个可执行文件没有启用 Hardened Runtime，或缺少安全时间戳。
- **`errSecInternalComponent`**：通常是钥匙串分区列表没有设置，检查 CI 中的 `set-key-partition-list` 一步。
- **证书过期**：Developer ID 证书有效期 5 年。到期前签名的已公证安装包仍然可以打开，新构建需要换证书并更新 secret。
