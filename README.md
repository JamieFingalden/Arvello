# Arvello

[中文说明](README.zh-CN.md)

Arvello is a native macOS app that links git worktrees to code review requests — GitHub pull requests, GitLab merge requests and Gitea pull requests.

**Every branch, its own workspace.** When a review lands mid-feature, check out the PR or MR in a separate worktree. Review the changes, then return to your original directory. The sidebar groups worktrees by project and shows each branch, its local changes and its review status.

**Worktrees and reviews know about each other.** Every worktree shows the review request for its branch, and every request shows whether it is already checked out and where. Checking out a request, pushing a fix and returning to your own branch all happen in one window.

The interface is available in English and Simplified Chinese and follows your macOS language.

## Video tour

[![Review a PR in a separate worktree](docs/media/arvello-tour-en.png)](docs/media/arvello-tour-en.mp4)

[**Review a PR in a separate worktree**](docs/media/arvello-tour-en.mp4) · 25 seconds · Silent walkthrough using the Arvello 0.3.0 interface and sample data.

<details>
<summary>Earlier Grove tour and chapter list (3:04)</summary>

3:04 · Recorded with the Chinese interface before the rename from Grove · [Download the 1080p MP4 with optional English subtitles](https://github.com/JamieFingalden/Arvello/raw/refs/heads/main/docs/media/grove-tour.mp4)

Follow a review from checkout to merge, then return to your unfinished work. The tour uses sample data.

| Time | What you'll see |
| --- | --- |
| 00:08 | Open a repository, create a worktree and connect over SSH |
| 00:32 | Find a PR or MR in Workspace and check it out separately |
| 01:04 | Comment on a diff, review AI findings, check CI logs, merge and clean up |
| 01:44 | Stage individual lines, commit and search history |
| 02:08 | Rebase, resolve conflicts, push and open a review request |
| 02:40 | Tag a release and check your activity in Daily |

</details>

## Getting Started

Until the first Arvello release is published, build from source (see [Build](#build)); the download and Homebrew commands below apply from v0.3.0.

Download a DMG from [Releases](https://github.com/JamieFingalden/Arvello/releases), or install through the project's Homebrew tap:

```sh
brew tap JamieFingalden/arvello https://github.com/JamieFingalden/Arvello.git
brew install --cask JamieFingalden/arvello/arvello
```

Release binaries require **Apple Silicon and macOS 14+**. Builds are Apple-notarized once the project's signing secrets are configured; until then they are ad-hoc signed, and if macOS blocks the first launch, follow the [first-launch instructions](docs/getting-started.md#first-launch).

Follow the [Getting Started guide](docs/getting-started.md) to open a repository, create a worktree, and review a PR/MR. See [Homebrew maintenance](docs/release/homebrew.md) for tap publication and updates.

## Requirements

- macOS 14 or later
- `git` — already present on macOS once Xcode Command Line Tools are installed
- `gh` ([GitHub CLI](https://cli.github.com)) — optional; required for GitHub pull requests
- `glab` ([GitLab CLI](https://gitlab.com/gitlab-org/cli)) — optional; required for GitLab merge requests
- A Gitea access token — optional; required for Gitea, Forgejo and Codeberg pull requests. Add the server in Settings.

AI generation is optional. In Arvello settings, choose either a signed-in Codex CLI or an OpenAI Chat Completions-compatible API. The API option accepts a base URL, model name, and API key, so it can be used with OpenAI or compatible providers without a ChatGPT subscription. Arvello stores the API key only in the macOS Keychain.

GitHub and GitLab credentials are managed by their respective CLIs; Arvello does not store a separate copy. Authenticate once with `gh auth login` or `glab auth login`. Gitea has no equivalent CLI, so Arvello stores each Gitea server's access token in the macOS Keychain. Without a platform's credentials, its review and CI/CD features are unavailable; local Git features still work.

In **Settings → Gitea / Forgejo**, enter the HTTPS site URL (including any path prefix) and token, then choose **Test and Save**. Git pushes still use your Git credentials. Replies quote the original comment. Actions runs, jobs and logs depend on server support. Use the web interface to control runs, resolve discussions, create drafts or revoke approvals.

For a self-hosted or internal GitLab, including HTTP and non-standard ports:

```sh
glab auth login --hostname 10.0.0.1 --api-host 10.0.0.1:8929 --api-protocol http
```

Arvello decides which platform a repository belongs to from `origin` alone, so a repo with an internal GitLab origin and a GitHub backup remote will never show the backup repo's pull requests.

## Build

```sh
zsh scripts/build.sh
```

This produces `dist/Arvello.app`. The script generates the icon, compiles a release build, assembles the bundle, and code-signs it. It uses `ARVELLO_SIGN_IDENTITY` if set, then a Developer ID Application certificate, then an Apple Development certificate, and falls back to ad-hoc signing.

### GitHub Actions

[CI](.github/workflows/ci.yml) runs on pushes to `main`, version tags (`v*`), pull requests, and manual dispatches. It runs `swift test`, builds and verifies the app, and packages an Apple Silicon (`arm64`) DMG using macOS 15 with Xcode 26.3. Download the DMG and its SHA-256 checksum from the run's artifact, retained for 14 days. Live API tests and visual render tests remain opt-in.

To publish a release, update `CFBundleShortVersionString` (three numeric components) and increment `CFBundleVersion` in `Support/Info.plist`, commit and push the changes, and wait for the `main` CI to pass. Then push a matching tag on the commit containing the version update, for example:

```sh
git tag -a v0.3.0 -m "Arvello v0.3.0"
git push origin v0.3.0
```

The tag must match the plist version exactly (`v<version>`). The arm64 build must pass before CI creates a GitHub Release with generated notes, the DMG, and its checksum. An existing release is not overwritten; publish fixes under a new version. Manual runs only produce artifacts, even when a tag is selected.

Publishing uses the built-in `GITHUB_TOKEN`. Signing and notarization are optional: when the repository has a Developer ID certificate and an App Store Connect API key configured as secrets, CI signs the app, notarizes and staples the DMG, and drops the first-launch caveat from the cask. Without them, packages are ad-hoc signed and Gatekeeper may require explicit approval. See [Signing and notarization (Chinese)](docs/release/notarization.md).

CI also generates an `arvello.rb` release asset using the DMG's actual checksum. After publishing, update `Casks/arvello.rb` from that asset to make the new version available through the tap; see [Homebrew maintenance](docs/release/homebrew.md).

## What it does

**Project navigation.** Each project has a home page with separate review-request and CI/CD tabs, and a collapsible worktree list in the sidebar. Local and SSH copies of the same project are grouped by `origin`, with each worktree labelled by location. Review-request icons distinguish open, draft, merged, and closed requests, including historical requests linked to a branch.

**Worktrees.** Create one from a new branch, an existing local branch, or a remote branch. Arvello suggests a path next to the repository (`<repo>-worktrees/<branch>`) so worktrees never show up inside each other's `git status`. Lock, unlock, prune, and delete — with a check for uncommitted work before deleting, and an option to remove the branch at the same time.

**Push.** One click when there is a single remote. With several remotes configured (say an internal GitLab as origin and a GitHub backup), the push button becomes a split button: the main area pushes to the branch's own upstream — exactly what `git push` does in a terminal — and the chevron opens a list of the other remotes, each labelled with its destination. Pushing to a non-upstream remote never silently retargets the branch's tracking.

**Tags.** Create a tag from the toolbar, a commit's context menu, or the commit header — annotated by default (with a message), or a lightweight pointer. The sheet suggests the next version number and offers to push right after creating. AI can generate an annotation from the selected commit's committed changes, excluding suspected credential-file contents and uncommitted work. Existing tags are pushed — picking the remote when there are several — or deleted from the same context menu; deletion only touches the local copy, since removing a remote tag requires an explicit push Arvello won't do behind your back.

**Changes.** Per-worktree file list split into staged and unstaged, with a diff viewer that handles renames, binary files, mode-only changes, and merge-conflict combined diffs. Stage, unstage, discard, and commit. Draft commit messages survive switching between worktrees.

**Line-level staging.** Changed two lines but only want to commit one? Tick individual lines in the diff (or the hunk header to take the whole block), then stage, unstage, or discard just those. It works by carving a patch containing only the selected lines out of git's own diff and feeding it to `git apply` — see `Sources/Arvello/Git/PatchBuilder.swift`, where the forward and reverse rules (which use opposite base sides) are spelled out.

**Rebase.** From a worktree's "⋯" menu: pick a target branch (remote or local) and Arvello runs `git rebase --autostash <target>`. Before starting it spells out what will happen — how many commits get replayed, that their SHAs all change, and whether the branch is already pushed. If it stops on a conflict, a banner appears with Continue / Skip / Abort; without that, a conflict would strand you in the terminal.

**Conflict resolution.** When a merge, rebase, cherry-pick, or revert stops on conflicts, a banner offers Continue / Skip / Abort and a "Conflicts" section appears at the top of the change list. Open a conflicted file and the right pane shows it split into `<<<<<<<` blocks: each block can take the current change, the incoming change, or both; every choice is written to disk immediately and can be undone. Once every block is decided, "Mark as resolved" runs `git add`. Files with nothing to merge — deleted on one side, binary — get just "keep" / "delete". The pane spells out which branch "current" and "incoming" actually are, because during a rebase git's ours/theirs are inverted (HEAD sits on the rebase target, so "current" is the other branch) and nobody gets that right from memory. Marking a file resolved first counts the markers still left in it, and each write checks the file on disk against what Arvello last saw so it never clobbers edits made in an external editor at the same time.

**History filtering.** Search commit messages, filter by author (the dropdown is ordered by commit count), limit to a path, and toggle between the current branch and all branches. Search terms are matched literally, not as regexes — searching for `foo(bar)` finds that string. An active filter is spelled out under the bar so a filtered view is never mistaken for missing commits. Long branch names do not crowd out the search field, and long commit bodies can be collapsed or scrolled independently of the file list and diff.

**Review requests (PR / MR).** Browse requests with check results, review state, merge conflicts, and cached AI review verdicts. Read discussions with code excerpts, jump to the relevant diff line, start a line comment, reply, request changes, approve, and merge. Filter discussions by all, unresolved, or resolved; resolved discussions collapse by default and outdated comments are marked. The detail page separates conversation from status and discussion navigation, with collapsible navigation in narrow windows. Labels follow the platform: GitLab uses merge requests and `!123`. Gitea, Forgejo and Codeberg repositories are supported through the Gitea API; features the API does not offer, such as resolving discussions, are hidden for those repositories. Check a PR out as a new worktree — same-repo PRs get a tracking branch you can push back to, fork PRs get a local `pr-<number>` branch fetched via `pull/<number>/head`. Create a request from the current worktree (Arvello pushes the branch first). Merge with squash, merge commit, or rebase, and resolve or reopen discussions where the platform and your permissions allow it.

**AI Review.** Configure project review instructions and choose review areas, with temporary overrides for an individual review. Large diffs are grouped by related files and their results combined; omitted or truncated content is reported, and suspected credential-file contents are excluded from review prompts. Risk findings can be published to GitHub / GitLab discussions, with line locations matched to the diff — but publishing is never silent: manual reviews are never auto-published (publish findings one by one from the review page), and per-project automatic review only generates results and notifies you; posting findings to discussions is a separate per-project opt-in that is off by default. Re-review considers existing discussions, replies, and resolution state to verify whether reported problems remain. With AI configured and enabled, automatic review can be controlled per project: while Arvello is running, it checks every minute and reviews new PRs / MRs; later pushes trigger a notification so you decide whether to re-review. Settings show the last three days of AI calls, including model, trigger, duration, result, and token usage returned by the service, without storing keys, prompts, or source bodies in the log.

**CI/CD.** View pipelines, jobs, and logs from the project home page. After a push, Arvello tracks the pipeline and reports its result through a system notification.

**SSH repositories.** Select a server to see its projects, pending work, and connection status. Discover repositories in a chosen folder, clone a project, or view the last offline snapshot. Reviews and CI/CD work without a local checkout. Use the folder button to browse, search, edit, and transfer files. Use the arrows to compare worktrees across machines, fast-forward, create a checkout, or copy uncommitted changes. See the [remote development guide and limits (Chinese)](docs/remote-development.zh-CN.md).


## Moving from Grove

Arvello was previously called Grove. On first launch, Arvello imports Grove's repositories, servers, preferences and drafts, leaving the originals in place. Install the `arvello` command in Settings; existing `grove://` links still work. Until the first Arvello release, [Grove v0.2.0](https://github.com/JamieFingalden/Arvello/releases/tag/v0.2.0) remains available, and `Casks/grove.rb` keeps installing it.

## Diagnostics

```sh
dist/Arvello.app/Contents/MacOS/Arvello --doctor [path]
```

Prints where `git`, `gh` and `glab` were found, which Gitea servers are configured, the PATH handed to child processes, whether `gh` is authenticated, then the repository's worktrees, their status, their linked PRs, and the open PR list. Most reports of "Arvello can't see my repository" come down to something this makes obvious in one screen.

## Design notes

**Arvello shells out to `git` rather than linking libgit2.** Worktrees are the whole point of this app, and libgit2's support for them has never been complete — `git worktree add` alone has a lot of semantics that would need reimplementing. Shelling out means the behavior matches what the user gets in their terminal, and the porcelain formats have a backward-compatibility guarantee.

**GitHub and GitLab access goes through the platform CLIs (`gh` / `glab`) rather than authenticating with the APIs directly.** Direct authentication would mean implementing OAuth device flow, storing tokens in the Keychain, and handling refresh — reinventing what the CLIs already do, including self-hosted authentication. Arvello does not store separate GitHub or GitLab credentials. Gitea is the exception: it has no comparable CLI, so its client calls the REST API with a token kept in the Keychain. Platform differences — pull requests vs. merge requests, `#` vs. `!`, approval models, pipelines vs. checks — are handled by the `ForgeClient` implementations, while the UI uses a shared model.

**Running commands from a GUI is where the real bugs are.** `Sources/Arvello/Git/ProcessRunner.swift` documents four that this app hit or would have: pipe-buffer deadlock on large output, git blocking on a credential prompt nobody can answer, commands that never terminate, and background grandchildren (`git gc --auto`) holding the stdout pipe open long after git itself exited. `Sources/Arvello/Git/ToolLocator.swift` covers a fifth: apps launched from Finder inherit a PATH that does not contain Homebrew.

## Tests

```sh
swift test
```

The parsers (worktree list, status porcelain v2, for-each-ref, log, unified diff, `gh` JSON) are pure functions covered by unit tests. `ProcessRunner` is covered by tests that fork real processes, because pipe deadlocks and thread-affinity hangs only reproduce against real kernel behavior.

Layout has a separate offscreen render harness that renders the real views to PNGs for visual inspection:

```sh
ARVELLO_RENDER=1 swift test --filter LayoutRenderHarness   # writes /tmp/arvello-render-*.png
```

SwiftUI layout bugs — a view that fails to fill its container, content clipped, elements pushed outside the visible area — are invisible to the compiler and to assertions. You have to look. Skipped by default so it does not slow down normal test runs.
