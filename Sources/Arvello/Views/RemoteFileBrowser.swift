import SwiftUI
import AppKit

struct RemoteFileBrowser: View {
    @Environment(\.dismiss) private var dismiss
    let model: WorktreeModel
    let channel: SSHTransport
    @State private var listing: RemoteDirectory?
    @State private var selected: RemoteDirectory.Entry?
    @State private var editing: RemoteDirectory.Entry?
    @State private var preview: Data?
    @State private var search = ""
    @State private var failure = ""
    @State private var busy = false
    @State private var operation: Task<Void, Never>?

    private var root: String { model.path.path }
    private var directory: String { listing?.path ?? root }
    private var text: String? {
        guard let preview, !preview.prefix(8192).contains(0) else { return nil }
        return String(data: preview, encoding: .utf8)
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Button { browse((directory as NSString).deletingLastPathComponent) } label: {
                    Image(systemName: "arrow.up")
                }.disabled(directory == root)
                Text(directory).lineLimit(1).truncationMode(.head).font(.callout.monospaced()).textSelection(.enabled)
                Spacer()
                Button("上传…") { upload() }.help(String(localized: "上传新文件，保留同名文件"))
                Button("刷新") { browse(directory) }
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            HSplitView {
                VStack(alignment: .leading) {
                    HStack {
                        TextField("按文件名搜索子目录", text: $search)
                            .textFieldStyle(.roundedBorder).onSubmit { browse(directory, query: search) }
                        Button("搜索") { browse(directory, query: search) }
                    }
                    List(listing?.entries ?? []) { item in
                        Button {
                            if item.folder { browse(item.path) } else { open(item) }
                        } label: {
                            HStack {
                                Image(systemName: item.folder ? "folder" : "doc")
                                Text(String(item.path.dropFirst(directory.count + 1)))
                                    .lineLimit(2).truncationMode(.middle)
                                Spacer()
                            }
                            .padding(.vertical, 4).contentShape(Rectangle())
                            .background(item == selected ? Color.accentColor.opacity(0.16) : .clear)
                        }.buttonStyle(.plain)
                    }.listStyle(.plain)
                    if listing?.truncated == true { Text("已达 5000 项上限，请缩小目录。").foregroundStyle(.orange) }
                }.frame(minWidth: 245, idealWidth: 285).padding(.trailing, 8)
                VStack(alignment: .leading) {
                    if let selected {
                        HStack {
                            Text(selected.name).lineLimit(1).truncationMode(.middle).font(.headline)
                            Spacer()
                            Button("下载…") { download(selected) }
                            Button("编辑…") { editing = selected }.disabled(text == nil)
                        }
                        Divider()
                        if let text {
                            ScrollView([.horizontal,.vertical]) {
                                Text(String(text.prefix(100_000))).font(.system(.callout, design: .monospaced))
                                    .textSelection(.enabled)
                            }
                            if text.count > 100_000 { Text("预览仅显示前 10 万字符") }
                        } else if let preview {
                            ContentUnavailableView("二进制或非 UTF-8 文件", systemImage: "doc",
                                                   description: Text("\(preview.count) 字节，可下载到本机"))
                        }
                    } else {
                        ContentUnavailableView("选择文件预览", systemImage: "doc.text.magnifyingglass",
                                               description: Text("可编辑 2 MiB 以内的 UTF-8 文本，上传和下载上限为 32 MiB。"))
                    }
                    Spacer(minLength: 0)
                }
                .padding(.leading, 10).frame(minWidth: 400, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .disabled(busy)
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Text(failure.isEmpty ? model.transferLabel : failure)
                    .lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                Spacer()
            }.font(.callout).foregroundStyle(.secondary)
        }
        .padding(16).frame(width: 840, height: 565)
        .onAppear { browse(root) }
        .onDisappear { operation?.cancel() }
        .sheet(item: $editing, onDismiss: { if let selected { open(selected) } }) { item in
            CodeEditorSheet(url: URL(fileURLWithPath: item.path, isDirectory: false),
                            displayPath: String(item.path.dropFirst(root.count + 1)), model: model)
        }
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        failure = ""
        busy = true
        operation = Task {
            defer { busy = false }
            do { try await action() }
            catch { failure = error.localizedDescription }
        }
    }

    private func browse(_ path: String, query: String = "") {
        run {
            listing = try await channel.directory(path, within: root, search: query)
            search = query
            selected = nil
            preview = nil
        }
    }

    private func open(_ item: RemoteDirectory.Entry) {
        run {
            selected = item
            preview = nil
            preview = try await channel.contents(item.path, root: root)
        }
    }

    private func upload() {
        guard !busy else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        run {
            guard let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  size <= SSHTransport.transferLimit else { throw RemoteAccessError(String(localized: "文件超过 32 MiB 限制")) }
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            try await channel.save(data, at: directory + "/" + url.lastPathComponent, root: root, policy: .create)
            search = ""
            listing = try await channel.directory(directory, within: root)
            await model.refreshChanges()
        }
    }

    private func download(_ item: RemoteDirectory.Entry) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = item.name
        guard panel.runModal() == .OK, let url = panel.url else { return }
        run {
            let bytes = try await channel.contents(item.path, root: root, limit: SSHTransport.transferLimit)
            try Task.checkCancellation()
            try bytes.write(to: url, options: .atomic)
        }
    }
}
