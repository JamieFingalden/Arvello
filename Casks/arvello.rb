cask "arvello" do
  version "0.3.1"
  sha256 "3f70ca09f950e10783bd7986298e97a7d38c4d258d85c5d60ce883f0d559034f"

  url "https://github.com/JamieFingalden/Arvello/releases/download/v#{version}/Arvello-#{version}-arm64.dmg"
  name "Arvello"
  desc "Native Git worktree and code review manager"
  homepage "https://github.com/JamieFingalden/Arvello"

  depends_on arch: :arm64
  depends_on macos: :sonoma

  app "Arvello.app"

  caveats <<~EOS
    This build is ad-hoc signed and not notarized by Apple. If macOS blocks the
    first launch, verify the download, then choose "Open Anyway" in
    System Settings → Privacy & Security.
    此版本使用临时签名，未经 Apple 公证。首次打开被拦截时，请核对下载来源，
    再到「系统设置 → 隐私与安全性」选择「仍要打开」。

    GitHub pull requests need gh, GitLab merge requests need glab, and Gitea
    servers are added in Settings. Local Git features only need git.
    GitHub PR 需要 gh，GitLab MR 需要 glab，Gitea 服务器在设置中添加；本地 Git 功能只需要 git。
    Getting started: https://github.com/JamieFingalden/Arvello/blob/main/docs/getting-started.md
  EOS
end
