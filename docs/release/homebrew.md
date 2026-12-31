# Homebrew 自有 tap 维护

Arvello 使用本仓库根目录的 `Casks/arvello.rb` 作为 Cask。直接复用 Arvello 仓库，无需另建 `homebrew-tap` 仓库，也无需跨仓库访问密钥。

## 用户安装入口

以下命令应在 `Casks/arvello.rb` 已提交并推送到仓库默认分支后对外公布：

```sh
brew tap JamieFingalden/arvello https://github.com/JamieFingalden/Arvello.git
brew install --cask JamieFingalden/arvello/arvello
```

必须保留第一行的显式仓库 URL。省略 URL 的 `brew tap JamieFingalden/arvello` 会寻找另一个名为 `homebrew-arvello` 的仓库。

这是第三方 tap，没有申请 Homebrew 官方 Cask 收录。是否公证取决于仓库是否配置了签名 secrets（见[签名与公证](notarization.md)）。无论哪种情况，Cask 都不执行移除隔离属性或修改系统安全设置的脚本。首次打开说明见[快速入门](../getting-started.zh-CN.md#首次打开)。

## 当前版本

[Arvello Cask](../../Casks/arvello.rb) 对应 [v0.3.1](https://github.com/JamieFingalden/Arvello/releases/tag/v0.3.1)。从 Release 下载的 `Arvello-0.3.1-arm64.dmg`、校验文件和 Cask 记录的 SHA-256 一致。

```text
3f70ca09f950e10783bd7986298e97a7d38c4d258d85c5d60ce883f0d559034f
```

[旧版 Cask](../../Casks/grove.rb) 保留 Grove v0.2.0。后续更新请等正式 DMG 发布后再回写 Cask，使用对应 Release 附件中的校验值。

## 发布并更新 tap（以 v0.3.1 为例）

1. 确认 `Support/Info.plist` 中应用版本为 `0.3.1`、构建号为 `12`。应用版本不带 `v`，Git 标签带 `v`。
2. 将版本修正、Cask 和 CI 修改提交到发布提交，推送并等待分支 CI 通过。
3. 将 `v0.3.1` 标签指向该发布提交后推送，等待标签 CI 成功。若某标签已经发布 Release，则使用新版本，不覆盖已有发行包。
4. 标签 CI 使用 [Arvello 模板](../../Support/arvello.rb.in) 生成 DMG、`.sha256` 和 `arvello.rb` 三个文件，发布到同一个 GitHub Release。`arvello.rb` 的版本和校验值来自这次构建。
5. 用发布附件中的 `arvello.rb` 更新仓库里的 `Casks/arvello.rb`，首次发布时新建该文件，保留 `Casks/grove.rb` 对应的旧版安装包。后续核对版本和 SHA-256。可以先下载到独立目录：

```sh
mkdir -p dist/tap-0.3.1
gh release download v0.3.1 --repo JamieFingalden/Arvello --dir dist/tap-0.3.1 --pattern arvello.rb --pattern '*.sha256'
ruby -c dist/tap-0.3.1/arvello.rb
```

确认它指向 `v0.3.1/Arvello-0.3.1-arm64.dmg`、版本与 DMG 校验文件一致后，复制并提交到默认分支：

```sh
cp dist/tap-0.3.1/arvello.rb Casks/arvello.rb
```

6. 从干净的安装环境执行安装、启动和卸载检查，再公布 Homebrew 安装入口和发布文章。已有 Arvello 的电脑可执行升级检查，避免覆盖日常使用中的应用。

```sh
brew update
brew upgrade --cask JamieFingalden/arvello/arvello
```

后续版本采用相同流程。无需修改 Cask 中的下载 URL 模板，也无需额外的自动提交机器人；main 分支的 CI 会在每次推送时校验 `Casks/arvello.rb` 的版本与最新已发布 Release 一致，忘记第 5 步回写会在下一次 push 时被直接拦下（发布完成前的中间态不受影响——校验对象是已建成的 Release，不是标签）。

## 检查范围

- Cask 只声明实际支持的 Apple Silicon 和 macOS 14+。
- `gh`、`glab` 和 AI 都是可选项，不作为强制安装依赖。
- 使用固定版本 URL 和 SHA-256，不使用 `version :latest` 或 `sha256 :no_check`。
- 不配置 `zap`，避免卸载时主动删除用户数据。
- 官方仓库的 Gatekeeper 审核会拒绝未公证包；不要把未通过官方审核与自有 tap 的安装测试混为一谈。

参考：[第三方 tap](https://docs.brew.sh/Taps)、[Cask Cookbook](https://docs.brew.sh/Cask-Cookbook)、[官方 Cask 接收条件](https://docs.brew.sh/Acceptable-Casks)。
