import AppKit
import SwiftUI

struct BlameSheet: View {
    @Environment(\.dismiss) private var dismiss
    private let model: WorktreeModel?
    private let filePath: String
    private let revision: String?
    private let suppliedLines: [BlameLine]?
    private let onSelectCommit: ((String) -> Void)?

    @State private var loadedLines: [BlameLine] = []
    @State private var search = ""
    @State private var loading = false
    @State private var errorMessage: String?
    @State private var refreshID = UUID()

    init(model: WorktreeModel, path: String, revision: String? = nil, onSelectCommit: ((String) -> Void)? = nil) {
        self.model = model
        filePath = path
        self.revision = revision
        suppliedLines = nil
        self.onSelectCommit = onSelectCommit
    }

    init(filePath: String, revision: String? = nil, lines: [BlameLine], onSelectCommit: ((String) -> Void)? = nil) {
        model = nil
        self.filePath = filePath
        self.revision = revision
        suppliedLines = lines
        self.onSelectCommit = onSelectCommit
    }

    private var lines: [BlameLine] { suppliedLines ?? loadedLines }

    private var matches: [BlameLine] {
        guard !search.isEmpty else { return lines }
        return lines.filter {
            $0.content.localizedCaseInsensitiveContains(search)
                || $0.authorName.localizedCaseInsensitiveContains(search)
                || $0.authorEmail.localizedCaseInsensitiveContains(search)
                || $0.summary.localizedCaseInsensitiveContains(search)
                || $0.oid.localizedCaseInsensitiveContains(search)
                || String($0.lineNumber).contains(search)
        }
    }

    var body: some View {
        let visible = matches
        VStack(spacing: 0) {
            HStack(spacing: ArvelloStyle.Space.md) {
                Label((filePath as NSString).lastPathComponent, systemImage: "text.alignleft")
                    .font(ArvelloStyle.title).lineLimit(1).truncationMode(.middle).help(filePath)
                if let revision, !revision.isEmpty {
                    Text(revision).font(ArvelloStyle.caption.monospaced())
                        .lineLimit(1).truncationMode(.middle).frame(maxWidth: 120)
                        .padding(ArvelloStyle.Space.xs)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: ArvelloStyle.microRadius))
                        .help(revision)
                }
                Text(search.isEmpty ? String(localized: "\(lines.count) 行") : String(localized: "\(visible.count) / \(lines.count) 行"))
                    .font(ArvelloStyle.metadata.monospacedDigit()).foregroundStyle(.secondary).fixedSize()
                Spacer()
                TextField("搜索代码、作者、标题、SHA 或行号", text: $search)
                    .textFieldStyle(.roundedBorder).frame(width: 245)
                if model != nil {
                    Button { refreshID = UUID() } label: { Image(systemName: "arrow.clockwise") }
                        .help("刷新逐行追溯").disabled(loading)
                }
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(ArvelloStyle.Space.lg)
            Divider()
            if loading {
                ArvelloLoadingState(title: String(localized: "正在追溯每一行…"))
            } else if let errorMessage {
                ArvelloEmptyState(title: String(localized: "无法加载逐行追溯"), systemImage: "exclamationmark.triangle",
                                description: errorMessage, isError: true) {
                    Button("重试") { refreshID = UUID() }
                }
            } else if visible.isEmpty {
                ArvelloEmptyState(title: lines.isEmpty ? String(localized: "文件为空") : String(localized: "没有匹配的行"), systemImage: "doc.text",
                                description: lines.isEmpty ? String(localized: "当前文件没有可追溯的内容。") : String(localized: "请尝试其他关键词。"))
            } else {
                ScrollView([.horizontal, .vertical]) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(visible) { line in
                            row(line)
                        }
                    }
                    .padding(.horizontal, ArvelloStyle.Space.md)
                    .padding(.vertical, ArvelloStyle.Space.sm)
                }
            }
        }
        .frame(width: 920, height: 600)
        .task(id: refreshID) {
            guard let model else { return }
            loading = true
            errorMessage = nil
            defer { if !Task.isCancelled { loading = false } }
            do {
                let result = try await model.loadBlame(for: filePath, revision: revision)
                if !Task.isCancelled { loadedLines = result }
            } catch {
                if !Task.isCancelled { errorMessage = error.localizedDescription }
            }
        }
    }

    private func row(_ line: BlameLine) -> some View {
        let date = line.authorTime.formatted(date: .abbreviated, time: .shortened)
        let detail = "\(line.oid)\n\(line.summary)\n\(line.authorName) <\(line.authorEmail)> · \(date)"
        return HStack(spacing: ArvelloStyle.Space.md) {
            Text("\(line.lineNumber)").monospacedDigit()
                .foregroundStyle(.secondary).frame(width: 48, alignment: .trailing)
            Group {
                if line.isUncommitted {
                    Text("未提交").foregroundStyle(.secondary)
                } else if let onSelectCommit {
                    Button(line.shortOID) { onSelectCommit(line.oid) }
                        .buttonStyle(.plain).foregroundStyle(Color.accentColor)
                        .padding(ArvelloStyle.Space.xs).modifier(ArvelloRowHover())
                } else {
                    Text(line.shortOID)
                }
            }
            .font(ArvelloStyle.metadata.monospaced()).frame(width: 64, alignment: .leading).help(detail)
            Text(line.authorName).frame(width: 98, alignment: .leading).help(detail)
            Text(line.authorTime, format: .dateTime.year(.twoDigits).month(.twoDigits).day(.twoDigits))
                .monospacedDigit().foregroundStyle(.secondary).frame(width: 78, alignment: .leading)
            Text(line.summary).frame(width: 170, alignment: .leading).help(detail)
            Divider().frame(height: 18)
            Text(verbatim: line.content).font(ArvelloStyle.body.monospaced())
                .fixedSize(horizontal: true, vertical: false).textSelection(.enabled)
        }
        .font(ArvelloStyle.metadata).lineLimit(1)
        .frame(minWidth: 896, minHeight: 26, alignment: .leading)
        .contentShape(Rectangle())
        .contextMenu {
            Button("复制代码行") { SystemActions.copyToPasteboard(line.content) }
            if !line.isUncommitted {
                Button("复制完整 SHA") { SystemActions.copyToPasteboard(line.oid) }
                if let onSelectCommit {
                    Button("跳转到该提交") { onSelectCommit(line.oid) }
                }
            }
        }
    }
}
