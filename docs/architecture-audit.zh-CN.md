# Arvello（原 Grove） 架构审计与改进顺序

2026-12-12 · 基线 `8ae47bc` 加当时工作区的 10 个已修改文件、3 个新增测试文件。下文风险和行号描述审计时的快照，文内链接指向重构后的对应模块。实际改动及验证见[进度记录](refactor-progress.zh-CN.md)。范围为原生 macOS Git 工作树管理、评审和相关基础能力。

## 先做什么

先保护用户的分支和输入，再减少后台开销。首个改动限定在本地分支清理，覆盖批量清理及删除工作树时的附带删除。暂缓大规模文件迁移，保留现有 Git、托管平台和 SwiftUI 状态边界。

| 顺序 | 结论 | 证据 | 完成条件 |
| --- | --- | --- | --- |
| P0 · 1 | 有独有提交的分支可进入「清理已合并分支」 | 候选已复现，强删路径由源码确认 | 未证实合并或确认后有变化的分支不进入普通批量删除 |
| P0 · 2 | 工作树删除失败也会丢掉模型里的草稿 | 隔离复现 | 删除失败保留模型、草稿及选中状态 |
| P1 · 3 | 读取状态失败会被表达为干净 | 模型已复现，显示路径由源码确认 | 失败保留最近有效结果，未知状态不显示为干净 |
| P1 · 4 | 提交期间的输入与异步回写可能冲突 | 静态风险 | 慢提交期间不重复执行、不清除后续输入 |
| P1 · 5 | 两棵后台工作树每轮触发 24 或 29 次模拟 SSH 调用 | 进程计数实测 | 先合并操作状态探测，再按实测决定是否调整调度 |
| P2 · 6 | 访问历史和页面保留随已访问目标增长 | 静态观察，内存影响待测 | 关闭后清理失效身份，量化页面开销后再决定保留策略 |

## 关键边界

| 当前责任 | 关键位置 | 应保留的约束 |
| --- | --- | --- |
| 启动、导航、跨仓库任务 | [AppModel](../Sources/Arvello/Stores/AppModel.swift)、[AppNavigationState](../Sources/Arvello/Stores/AppNavigationState.swift) | 仓库身份包含位置。恢复不能覆盖启动过程中用户的主动选择 |
| 仓库快照和工作树实例 | [RepositoryModel.refresh](../Sources/Arvello/Stores/RepositoryModel.swift) | 先读工作树和引用，按存活路径复用模型。仓库内至多同时刷新四棵树，后台树只读状态 |
| 工作区、历史、冲突和提交 | [WorktreeModel](../Sources/Arvello/Stores/WorktreeModel.swift) | 状态、历史和作者有各自请求标识。暂存只刷新变更，保留历史与提交图 |
| 本地与远程 Git | [GitClient](../Sources/Arvello/Git/GitClient.swift)、[CommandTransport](../Sources/Arvello/Git/CommandTransport.swift)、[ProcessRunner](../Sources/Arvello/Git/ProcessRunner.swift) | GitClient 负责 Git 语义，传输层处理位置差异，进程层处理超时、取消和管道 |
| 平台和评审 | [ForgeClient](../Sources/Arvello/Forge/Forge.swift)、[PR 列表](../Sources/Arvello/Stores/RepositoryModel.swift)、[PR 详情](../Sources/Arvello/Views/PullRequestDetailView.swift) | 同来源、同筛选的自动加载共享请求并复用 30 秒内的成功结果。手动刷新可替换旧任务。读取评审差异前后核对提交 |
| 跨项目概览 | [Workspace](../Sources/Arvello/Overview/WorkspaceAggregationService.swift)、[Daily](../Sources/Arvello/Overview/DailyViewModel.swift) | Workspace 按平台项目去重，Daily 按 Git 仓库去重。两者的身份规则和缓存失效条件不同 |

## 1. 本地分支清理

[RefParser](../Sources/Arvello/Git/RefParser.swift) 已提供分支名、OID、上游状态和检出位置。[staleBranches](../Sources/Arvello/Stores/RepositoryModel.swift) 只检查上游消失且未检出。[清理弹窗](../Sources/Arvello/Views/WorktreeCleanupSheets.swift) 保存名称，执行时仍按名称查找，并传入强制删除。[删除工作树](../Sources/Arvello/Stores/RepositoryModel.swift) 勾选同时删分支后也直接强删，与丢弃未提交修改的开关无关。两条路径最终落到 [GitClient.deleteBranch](../Sources/Arvello/Git/BranchCleanup.swift) 的 `git branch -D`。

**复现。** 在独立仓库将 `base` 指向父提交，候选分支指向子提交，跟踪一个缺失的引用，且没有工作树检出它。`git rev-list --count base..audit-candidate` 返回 1，候选仍出现在 `staleBranches` 中。只验证到候选阶段，未执行强删。直接风险是丢失分支引用及其指向独有提交的常用入口。

**建议实现。** 在仓库层集中生成并执行删除计划，两个界面消费同一份判定。保留原有「同时删除分支」默认关闭的行为。

1. 将「上游消失」作为筛选条件。展示明确的目标分支和判断依据。目标不明确或引用不可读时归入「待核实」。
2. 对普通清理验证分支尖端是否为目标提交的祖先。压缩合并、变基合并可能无法证明祖先关系，先保留并允许用户查看差异。历史 PR 已合并也不能证明分支后来没有新提交。
3. 确认时保存仓库身份、完整引用和 OID。执行前重新读取分支、目标、上游和占用信息。工作树附带删除还要核对路径当前所指分支，在移除成功后重新检查占用。发生变化则停止该项并刷新预览。
4. 普通删除使用 Git 的非强制保护，明确处理 Git 按上游或当前 HEAD 判断与所选目标不同的情况。拒绝时保留分支，不自动改用强删。若保留强删，独立显示风险并单项确认。预检与命令间仍有并发窗口，不能把按名称删除描述成原子操作。
5. 返回逐项的成功、跳过、失败及原因，完成后统一刷新。当前 [deleteBranch](../Sources/Arvello/Stores/RepositoryModel.swift) 每删一条刷新一次整仓，可参考同文件 [远端批处理](../Sources/Arvello/Stores/RepositoryModel.swift) 的刷新时机。

**回归矩阵。** 临时仓库覆盖已合并、上游消失且有独有提交、压缩合并、未知目标、候选被另一棵树检出、确认后同名分支移动、工作树删除成功但分支删除失败。逐项断言引用是否仍存在、OID、工作树目录及返回结果。已有 [RemoteBranchDeletionTests](../Tests/ArvelloTests/RemoteBranchDeletionTests.swift) 主要验证远端删除，不能替代本地用例。

## 2. 删除失败后丢草稿

[removeWorktree](../Sources/Arvello/Stores/RepositoryModel.swift) 捕获错误后仍在第 900 行移除缓存。下一次 [refresh](../Sources/Arvello/Stores/RepositoryModel.swift) 会为仍然存在的路径创建新模型。[提交文本](../Sources/Arvello/Stores/WorktreeModel.swift) 属于旧模型。

**复现。** 在锁定的非主工作树模型中写入「保留草稿」，调用普通删除，不勾选同时删分支。工作树仍在列表里，但再次查到的模型实例已变化，草稿为空。

**修复边界。** 让刷新成功后的存活路径核对统一负责回收。区分未移除、已移除但分支保留、全部成功。失败时弹窗应保留可操作的结果。分别验证锁定、存在未提交改动、删除成功、后续刷新失败。前两项断言对象身份和草稿保持，成功移除后再断言释放。

## 3. 状态读取失败与空状态

[refreshStatus](../Sources/Arvello/Stores/WorktreeModel.swift) 对取消保留旧结果，对其他错误写入 `.empty`。[isClean](../Sources/Arvello/Models/FileChange.swift) 仅判断变更列表为空。[变更页](../Sources/Arvello/Views/ChangesView.swift) 因此可能显示「工作区干净」，[删除弹窗](../Sources/Arvello/Views/WorktreeCleanupSheets.swift) 也会用它判断是否提示风险。普通删除仍受 Git 自身保护。

**复现。** 给模型注入从含未跟踪文件的仓库读取的非空状态，令其刷新路径指向不存在的目录。刷新后 `isClean` 从假变成真。这里验证了模型错误路径，未模拟实际 SSH 断线。

**修复边界。** 将最后一次成功的快照与本次读取结果分开。首次失败显示未知，已有快照标记过期，取消和被取代的请求不发布错误。读取失败时停止依据空结果重置文件选择和差异。需要最新状态的操作先重试，无法确认就保留提示。覆盖首次失败、先成功后失败、取消、旧结果晚到和恢复成功。

## 4. 提交期间的并发与草稿归属

[CommitBox](../Sources/Arvello/Views/ChangesView.swift) 在生成 AI 文本时禁用编辑器，提交按钮则看 `canCommit`。[commit](../Sources/Arvello/Stores/WorktreeModel.swift) 先取消息，再等待 Git，成功后清空当前文本。入口没有对正在提交的任务做互斥，成功后也没有区分原稿和等待期间的输入。慢钩子、远程提交或 AI 回写可能放大这个时间窗口。尚未在真实窗口复现。

优先用能暂停和恢复的测试传输模拟慢提交。验证快速按两次快捷键只触发一次写操作，等待期间的新文本不会被清空，失败保留原稿，AI 生成晚到不会覆盖后续编辑。由模型管理提交中的任务和草稿版本，按钮和快捷键共享同一规则。可复用现有请求标识思想，写操作不能仅靠取消旧任务避免重复执行。

## 5. 刷新成本与重复逻辑

本地 [RepositoryFileWatcher](../Sources/Arvello/Git/RepositoryFileWatcher.swift) 已将 350 毫秒窗口内的事件合并并串行消费。[refreshFileChanges](../Sources/Arvello/Stores/RepositoryModel.swift) 按路径过滤，普通保存只更新目标树，仓库级事件不加载平台元数据。这些行为应由 [RepositoryFileWatcherTests](../Tests/ArvelloTests/RepositoryFileWatcherTests.swift) 继续保护。

远端 [AppModel](../Sources/Arvello/Stores/AppModel.swift) 在每轮结束后等待 10 秒，再并发刷新空闲仓库。已有整轮防重入和仓库内并发限制，仓库之间没有统一并发上限。选中树还会走 [完整刷新](../Sources/Arvello/Stores/WorktreeModel.swift)，下面的计数未包含该部分。

**计数实验。** 参照 [RemoteWorktreeTests](../Tests/ArvelloTests/RemoteWorktreeTests.swift)，用本地脚本代替 SSH 可执行文件，每次追加一条记录，再在本机执行传入命令。一个仓库、两棵工作树、无当前选中、没有 origin，连续两次调用 `repository.refresh(loadForgeMetadata: false)`。加入本地 main 引用后再重复两次。

| 条件 | 基本元数据 | 默认分支探测 | status 与 git-dir | 操作标记探测 | 每轮总数 |
| --- | ---: | ---: | ---: | ---: | ---: |
| 无 main、master、develop | 6 | 7 | 4 | 12 | 29、29 |
| 有本地 main | 6 | 2 | 4 | 12 | 24、24 |

[currentOperation](../Sources/Arvello/Git/GitClient+Queries.swift) 对每棵树检查六个标记，远端每次存在性检查都启动进程。建议在传输层提供成组查询，保留变基优先级和路径转义，区分命令失败与标记不存在。目标是每棵树一次标记查询，两组基线分别降至 19 和 14 次以内。该目标只反映模拟进程数，未测实际网络延迟、复用连接数或能耗。

[defaultBranch](../Sources/Arvello/Git/GitClient+Queries.swift) 在 origin/HEAD 不存在时逐个探测常见引用。可在仓库刷新路径复用本轮已读的完整引用信息，保留独立调用时的行为。先验证同名本地与远端引用、远端名字含斜杠、默认分支变化等边界，再决定是否优化。

另有一处适合小步复用的重复逻辑。[Workspace](../Sources/Arvello/Views/OverviewViews.swift) 和 [Daily](../Sources/Arvello/Views/OverviewViews.swift) 都在视图中每 100 毫秒等待上次刷新结束，再按设置每 300 秒刷新。可提取一个可取消的刷新循环，保留各自的来源键和发布规则。用快速切页、关闭自动刷新、手动刷新中途切换仓库验证不会重复拉取或错过最后一次刷新。

## 6. 状态恢复、缓存和 SwiftUI 生命周期

| 状态 | 当前行为 | 建议与验证 |
| --- | --- | --- |
| 导航 | [selected / restore](../Sources/Arvello/Stores/AppNavigationState.swift) 存储仓库身份和工作树路径，`visited` 只追加唯一选中项 | 关闭仓库或成功确认工作树消失后移除失效身份。临时读取失败不能视为删除 |
| 页面 | [RootView](../Sources/Arvello/Views/RootView.swift) 枚举访问记录，存在的页面隐藏后仍挂载。[保留页修饰器](../Sources/Arvello/Views/RootView.swift) 禁止非活跃页交互 | 已关闭的仓库查不到模型时不会创建详情视图。访问记录增长本身无法证明内存泄漏 |
| 提交草稿 | 目前随工作树模型存在，切换页面保留，重启未恢复 | 先解决第 2、4 项。再按位置、仓库、工作树及分支区分草稿。路径复用或分支变化时提示恢复，禁止自动套用旧稿。提交成功后仅移除对应版本 |
| 历史与差异 | [WorktreeDetailView](../Sources/Arvello/Views/WorktreeDetailView.swift) 首次访问后保留历史页，模型持有提交、提交图和差异 | 后续可保存分栏、筛选条件和文件路径，恢复前核验文件与提交仍存在。不要持久化整个 Diff 或视图树 |
| Daily 与 Workspace | [OverviewCache](../Sources/Arvello/Overview/OverviewCache.swift) 共用快照读写，来源筛选和过期判断各自负责 | 保留来源校验、旧快照标记与错误隔离。复用 [OverviewTests](../Tests/ArvelloTests/OverviewTests.swift) 验证混合平台与失败降级 |

**待测量。** 在同一构建和固定合成仓库上，分别访问 1、10、50 棵工作树的变更和历史，返回第一棵，重复两轮，再关闭仓库。各阶段记录稳定后常驻内存、存活模型数、主线程视图更新时间、Git 调用数及返回耗时。先排除关闭后仍被任务持有的对象，再判断是否需要限制保留页面数量。若需回收，先保护未提交输入和正在编辑的内容。保留 [RetainedPageTests](../Tests/ArvelloTests/RetainedPageTests.swift) 的快捷键与焦点约束。

## 后续改动如何分批

每批单独验证，行为修改与纯文件移动分开。前一批的回归测试保留到下一批。

| 批次 | 内容 | 验证重点 |
| --- | --- | --- |
| A | 第 1 项。先补本地清理回归，再在仓库层统一候选判定和执行结果 | 本地删除矩阵、远端删除、锁定与主工作树保护 |
| B | 依次处理第 2、3、4 项，每项单独验证 | 失败不丢草稿、状态可信、慢提交互斥。复跑文件操作、冲突、历史和导航测试 |
| C | 第 5 项。先合并远端操作探测，再单独评估默认分支探测和概览循环 | 重跑表中四轮、SSH 路径转义、变基和冲突优先级、外部编辑刷新 |
| D | 第 6 项。先测量再处理失效页面，先恢复提交草稿再扩展到历史筛选 | 跨重启、同路径不同服务器、分支切换、关闭重开、显式导航优先 |
| E | 随功能提取独立模块，优化侧边栏和 Workspace | 长分支名、窄窗口、位置标识、异常优先、待办去重，保证未激活页面不抢焦点 |

**拆分顺序。** 首选从 [Sheets.swift](../Sources/Arvello/Views/WorktreeCleanupSheets.swift) 独立出工作树与分支弹窗，保留 RootView 路由。再沿 [PullRequestDetailView](../Sources/Arvello/Views/PullRequestDetailView.swift) 将列表、讨论、评审操作分离，避免产生第二份 PR 或 Diff 状态。AppModel 的远程轮询与 AI 任务各有独立生命周期，等对应测试覆盖取消和关闭再提取。保留现有导航、错误报告和缓存能力，暂不引入全局操作中心或统一缓存框架。

## 验证记录

- 工作区统计为 78 个业务 Swift 文件、30,365 行，50 个测试 Swift 文件。行数仅用于定位阅读范围。
- Apple Swift 6.4.2，arm64。执行 `swift test`，XCTest 共 527 项，502 通过、25 跳过、0 失败，约 64 秒。未额外启用真实平台或离屏渲染套件。
- 另在临时 Swift 包副本中执行上述三项行为复现和 SSH 计数。复现断言描述当前错误行为，未加入项目测试。正式修复时改为断言期望行为。未改动实际仓库的分支、工作树或业务代码。
- 后续每批至少重跑相关套件与默认测试。涉及界面再运行 `ARVELLO_RENDER=1 swift test --filter LayoutRenderHarness` 并检查生成图。真实 SSH 延迟、大规模内存与 SwiftUI 重绘频率仍需专项测量。
