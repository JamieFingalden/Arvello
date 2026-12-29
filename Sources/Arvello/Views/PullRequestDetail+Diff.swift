import AppKit
import SwiftUI

extension PullRequestDetailView {
    // MARK: - 代码改动

    var codeSection: some View {
        VStack(spacing: 0) {
            codeToolbar
            Divider()
            codeBody
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ArvelloStyle.content)
    }

    private var codeToolbar: some View {
        HStack(spacing: ArvelloStyle.Space.sm) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) {
                    isFileListCollapsed.toggle()
                }
            } label: {
                Image(systemName: "sidebar.left")
                    .font(.system(size: 12))
                    .foregroundStyle(isFileListCollapsed ? .secondary : .primary)
                    .frame(width: ArvelloStyle.toolHitArea, height: ArvelloStyle.toolHitArea)
            }
            .buttonStyle(.borderless)
            .modifier(ArvelloRowHover())
            .help(isFileListCollapsed ? String(localized: "展开变更文件列表") : String(localized: "收起变更文件列表 (最大化代码宽度)"))

            if let file = selectedDiffFile {
                Text(file.displayPath)
                    .font(.system(size: 11.5, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(file.displayPath)

                if diffFiles.count > 1 {
                    HStack(spacing: 2) {
                        Button { selectPreviousFile() } label: {
                            Image(systemName: "chevron.up").font(.system(size: 10))
                        }
                        .disabled(!canSelectPreviousFile)
                        .help("上一个变更文件")

                        Button { selectNextFile() } label: {
                            Image(systemName: "chevron.down").font(.system(size: 10))
                        }
                        .disabled(!canSelectNextFile)
                        .help("下一个变更文件")
                    }
                    .buttonStyle(.borderless)
                }
            }

            if isLoadingDiff {
                ProgressView().controlSize(.mini)
                Text("正在加载代码…").font(ArvelloStyle.caption).foregroundStyle(.secondary)
            }

            Spacer(minLength: ArvelloStyle.Space.sm)

            if !diffFiles.isEmpty {
                DiffReadingControls()
            }

            if didFailDiff {
                Button("重试") { Task { await reloadDiff() } }
                    .buttonStyle(.borderless)
                    .font(ArvelloStyle.caption)
            }
        }
        .padding(.horizontal, ArvelloStyle.Space.md)
        .frame(height: 36)
        .background(ArvelloStyle.secondarySurface)
    }

    @ViewBuilder
    private var codeBody: some View {
        if isLoadingDiff {
            ArvelloLoadingState(title: String(localized: "正在加载代码改动…"))
        } else if didFailDiff {
            ArvelloEmptyState(title: String(localized: "代码改动加载失败"), systemImage: "exclamationmark.triangle",
                            description: diffLoadError ?? String(localized: "可以重试，或者暂时在浏览器里查看。"), isError: true) {
                Button("重试") { Task { await reloadDiff() } }
            }
        } else if diffFiles.isEmpty {
            ArvelloEmptyState(title: String(localized: "没有代码改动"), systemImage: "equal.circle",
                            description: String(localized: "这个请求可能只修改了提交记录，或者服务端没有返回 diff。"))
        } else if isFileListCollapsed {
            if let file = selectedDiffFile {
                DiffContentView(
                    files: [file],
                    showsFileHeaders: true,
                    onDiscussLine: { file, line, oldSide in
                        if let location = ReviewLocation(file: file, line: line, isOldSide: oldSide) {
                            openDiscussion(location: location)
                        }
                    },
                    focusedLineID: focusedDiffLineID
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ArvelloEmptyState(title: String(localized: "选择一个文件"), systemImage: "doc.text", description: String(localized: "从列表选择一个文件查看 Diff。"))
            }
        } else {
            GeometryReader { geometry in
                let defaultFileListWidth: CGFloat = min(max(200, geometry.size.width * 0.22), 280)
                HSplitView {
                    List(diffFiles, selection: $session.value.file) { file in
                        DiffFileRow(file: file)
                            .tag(file.id)
                    }
                    .listStyle(.inset)
                    .frame(
                        minWidth: 180,
                        idealWidth: defaultFileListWidth,
                        maxWidth: max(defaultFileListWidth, geometry.size.width * 0.4),
                        maxHeight: .infinity
                    )

                    if let file = selectedDiffFile {
                        DiffContentView(
                            files: [file],
                            showsFileHeaders: true,
                            onDiscussLine: { file, line, oldSide in
                                if let location = ReviewLocation(file: file, line: line, isOldSide: oldSide) {
                                    openDiscussion(location: location)
                                }
                            },
                            focusedLineID: focusedDiffLineID
                        )
                        .frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity)
                        .layoutPriority(1)
                    } else {
                        ArvelloEmptyState(title: String(localized: "选择一个文件"), systemImage: "doc.text", description: String(localized: "从列表选择一个文件查看 Diff。"))
                    }
                }
            }
        }
    }

    private var selectedDiffFileIndex: Int? {
        guard let id = session.value.file else { return nil }
        return diffFiles.firstIndex(where: { $0.id == id })
    }

    private var canSelectPreviousFile: Bool {
        guard let idx = selectedDiffFileIndex else { return false }
        return idx > 0
    }

    private var canSelectNextFile: Bool {
        guard let idx = selectedDiffFileIndex else { return false }
        return idx < diffFiles.count - 1
    }

    private func selectPreviousFile() {
        guard let idx = selectedDiffFileIndex, idx > 0 else { return }
        session.value.file = diffFiles[idx - 1].id
    }

    private func selectNextFile() {
        guard let idx = selectedDiffFileIndex, idx < diffFiles.count - 1 else { return }
        session.value.file = diffFiles[idx + 1].id
    }

    var selectedDiffFile: FileDiff? {
        diffFiles.first { $0.id == session.value.file } ?? diffFiles.first
    }

    func selectFirstDiffFileIfNeeded() {
        guard !diffFiles.contains(where: { $0.id == session.value.file }) else { return }
        session.value.file = diffFiles.first?.id
    }
}
