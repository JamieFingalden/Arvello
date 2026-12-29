# Getting Started with Arvello

[中文](getting-started.zh-CN.md) · [Back to README](../README.md)

This guide covers v0.3.0: install Arvello, create a worktree, commit a change, and check out a PR/MR without interrupting your current work. Until the first Arvello release and cask are available, build from source or download [Grove v0.2.0](https://github.com/JamieFingalden/Arvello/releases/tag/v0.2.0).

## 1. Install

Release DMGs support Apple Silicon (M-series Macs) and macOS 14 or later. A prebuilt Intel package is not currently available.

### Moving from Grove

Quit Grove before launching Arvello. On first launch, Arvello imports repositories, servers, preferences and drafts, leaving the originals intact. It uses the existing Keychain entry for the AI key. macOS may ask you to approve access again. The two apps then store preferences separately. Install `arvello` in Settings and update scripts that call `grove`. Arvello accepts existing `grove://` links and creates new links with `arvello://`. Homebrew users should install the new cask separately.

### Homebrew

With [Homebrew](https://brew.sh) installed:

```sh
brew tap JamieFingalden/arvello https://github.com/JamieFingalden/Arvello.git
brew install --cask JamieFingalden/arvello/arvello
```

This is a project-maintained third-party tap. Homebrew downloads the versioned DMG from Arvello's GitHub Release and verifies its SHA-256 checksum.

### Download a DMG

1. Open [Arvello Releases](https://github.com/JamieFingalden/Arvello/releases).
2. Download `Arvello-<version>-arm64.dmg`.
3. Open the DMG and drag `Arvello.app` to Applications.

To verify the download, also download the matching `.dmg.sha256` file and run this in your download directory:

```sh
shasum -a 256 -c Arvello-0.3.0-arm64.dmg.sha256
```

Replace the version if necessary. The result should be `OK`.

### First launch

Notarized builds open normally; skip this section if macOS does not block the launch. Builds published before the project's signing secrets were configured use ad-hoc signing and are not Apple-notarized:

1. Open Arvello from Applications once.
2. If macOS cannot verify the developer or check the app for malware, confirm that you downloaded it from the project's Release and that the checksum matches.
3. Go to **System Settings → Privacy & Security**, find the blocked Arvello launch, click **Open Anyway**, and confirm.

This adds an exception for Arvello; you do not need to disable Gatekeeper. If macOS reports damage or malware, or does not offer Open Anyway, keep the alert and [report the issue](https://github.com/JamieFingalden/Arvello/issues). See [Apple's instructions](https://support.apple.com/en-us/102445).

## 2. Prepare Git and platform access

Check Git in Terminal:

```sh
git --version
```

If developer tools are missing, run `xcode-select --install`, finish installation, and try again. Local Git features do not require a GitHub/GitLab login or AI configuration.

For GitHub PRs:

```sh
brew install gh
gh auth login
gh auth status
```

For GitLab MRs:

```sh
brew install glab
glab auth login
glab auth status
```

Install only the CLI for the platform you use. Reopen Arvello after authentication. The platform CLIs manage your credentials; Arvello does not keep a separate copy of those credentials.

For Gitea, Forgejo or Codeberg, open **Settings → Gitea / Forgejo**, enter the HTTPS site URL and access token, and choose **Test and Save**. Arvello stores the token in macOS Keychain. Git pushes still use Git credentials.

## 3. Open a repository

1. Click **Open Repository…**, or press `⌘O`.
2. Select the root directory of an existing local Git repository. Clone it with your usual `git clone` command first if necessary.
3. Select a worktree in the sidebar to see its branch, changes, and history.

Arvello follows your macOS language preference and supports English and Simplified Chinese. Start with a repository that already has at least one commit. Arvello operates on the same repository used by your terminal and editor.

## 4. Create a worktree

1. Select the repository and click **New Worktree**.
2. Choose **New Branch** and enter an unused name, such as `feature/arvello-demo`.
3. Choose the starting branch, or leave the field empty to use the default branch or HEAD shown in the sheet.
4. Keep the suggested sibling directory. For `/Projects/demo`, an example is `/Projects/demo-worktrees/feature-arvello-demo`.
5. Click **Create**, then open that new directory in your editor.

Each worktree has its own files and uncommitted changes. Your original work stays where it was. Worktrees share Git history and branches, and Git prevents checking out the same branch in two worktrees at once. Uncommitted files from another worktree are not copied into the new one.

## 5. Stage and commit

1. Edit a file in the new worktree directory.
2. Select that worktree in Arvello and inspect its diff under **Unstaged**. Press `⌘R` to refresh if needed.
3. Stage the file with **Stage**, or select individual changed lines in the diff and stage those.
4. Check **Staged**, enter a commit message, and click **Commit**.
5. When ready to publish your branch, check the destination and click **Push**. Follow the remote selection prompt for a first push or a repository with multiple remotes.

If Git reports a missing identity, set `git config user.name` and `git config user.email` in that repository and retry. AI-generated messages are optional; manual commits work without AI.

## 6. Check out a PR/MR without switching away

1. Authenticate the platform CLI and open a repository whose `origin` points to that platform.
2. Open the repository's review-request page and select a PR/MR.
3. Choose the action to check it out as a new worktree, also available in the list's context menu.
4. Read, run, or edit its code in the separate directory. Your original worktree stays in place.
5. Select your original worktree in the sidebar to continue your feature.

For a same-repository request, you can push back to its branch when your permissions allow it. Fork requests use a local review branch; checking one out does not grant permission to push to the fork.

After review, commit or otherwise save anything you need before removing the worktree through its menu. Removing the branch is a separate option. Avoid deleting a directory that still contains work you need.

## 7. Optional AI features

In Arvello settings, enable AI and choose a signed-in Codex CLI or configure a Chat Completions-compatible API URL, model, and key. API keys are stored in macOS Keychain.

Using these features sends the relevant code context to your configured service and may incur service charges. You can complete the entire local Git walkthrough before enabling AI.

## Updates, uninstalling, and troubleshooting

For a Homebrew installation:

```sh
brew update
brew upgrade --cask JamieFingalden/arvello/arvello
```

To uninstall:

```sh
brew uninstall --cask JamieFingalden/arvello/arvello
```

The cask has no `zap` action that deletes user data. Uninstalling does not actively remove your Git repositories or worktrees. For a DMG installation, download a new Release and replace the app in Applications.

| Problem | Check first |
| --- | --- |
| Missing PRs/MRs | Run `gh auth status` / `glab auth status` and check `origin` with `git remote -v`. Arvello detects the platform from `origin`. |
| CLI works but Arvello does not | Quit and reopen Arvello. Confirm the CLI is in a standard Homebrew location; attach diagnostic output if it still fails. |
| No remote branches | Fetch first. A repository without a remote can still have local worktrees. |
| Branch already checked out | Open its existing worktree, or use another branch for the new worktree. |
| Homebrew cannot find the cask | Confirm the published tap contains `Casks/arvello.rb`, run `brew update`, and use the full `JamieFingalden/arvello/arvello` name. |

For diagnostics:

```sh
/Applications/Arvello.app/Contents/MacOS/Arvello --doctor /absolute/path/to/your/repository
```

When opening an [issue](https://github.com/JamieFingalden/Arvello/issues), include the Arvello version, macOS version, steps, and error message. Diagnostics may contain repository paths and remote URLs; redact private details before sharing.
