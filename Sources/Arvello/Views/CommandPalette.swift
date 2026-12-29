import SwiftUI

struct ArvelloPanelActions {
    var showPalette: () -> Void
    var showHistory: () -> Void
}

private struct ArvelloPanelKey: FocusedValueKey {
    typealias Value = ArvelloPanelActions
}

extension FocusedValues {
    var arvelloPanels: ArvelloPanelActions? {
        get { self[ArvelloPanelKey.self] }
        set { self[ArvelloPanelKey.self] = newValue }
    }
}

struct CommandPalette: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var selected: PaletteCommand?
    let execute: (PaletteCommand) -> Void

    var body: some View {
        let results = app.paletteEntries.matches(query)
        let current = selected.flatMap { id in results.firstIndex { $0.id == id } } ?? 0
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                PaletteSearchField(query: $query, move: { offset in
                    guard !results.isEmpty else { return }
                    selected = results[(current + results.count + offset) % results.count].id
                }, submit: {
                    if !results.isEmpty { execute(results[current].id) }
                }, cancel: { dismiss() })
                .onChange(of: query) { selected = nil }
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding(16)
            Divider()
            if results.isEmpty {
                ContentUnavailableView.search(text: query)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(results) { entry in
                                Button { execute(entry.id) } label: {
                                    HStack(spacing: 12) {
                                        Image(systemName: entry.symbol).frame(width: 22)
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(entry.title).font(.body.weight(.medium))
                                            Text(entry.detail).font(.caption).foregroundStyle(.secondary)
                                        }.lineLimit(1).truncationMode(.middle)
                                        Spacer()
                                        if results[current].id == entry.id {
                                            Image(systemName: "return").foregroundStyle(.secondary)
                                        }
                                    }
                                    .padding(10).contentShape(Rectangle())
                                    .background(results[current].id == entry.id ? ArvelloStyle.selection : .clear,
                                                in: RoundedRectangle(cornerRadius: ArvelloStyle.smallRadius))
                                }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(results[current].id == entry.id ? .isSelected : [])
                            }
                        }.padding(8)
                    }
                    .onChange(of: results[current].id) { _, id in proxy.scrollTo(id) }
                }
            }
            Divider()
            HStack {
                Text("\(results.count) 项")
                Spacer()
                Text("↑ ↓ 选择    ↩ 打开    Esc 关闭")
            }.font(.caption).foregroundStyle(.secondary).padding(12)
        }
        .frame(width: 560, height: 410)
    }
}

/// macOS 的单行编辑器先消费方向键，在输入法完成组词后再接管列表导航。
private struct PaletteSearchField: NSViewRepresentable {
    @Binding var query: String
    var move: (Int) -> Void
    var submit: () -> Void
    var cancel: () -> Void

    final class Field: NSTextField {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                window?.makeFirstResponder(self)
            }
        }
    }

    func makeNSView(context: Context) -> Field {
        let field = Field()
        field.delegate = context.coordinator
        field.placeholderString = String(localized: "搜索仓库、工作树、PR / MR 或命令")
        field.font = .systemFont(ofSize: 15)
        field.isBordered = false
        field.drawsBackground = false
        field.usesSingleLineMode = true
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: Field, context: Context) {
        context.coordinator.parent = self
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: PaletteSearchField
        init(_ parent: PaletteSearchField) { self.parent = parent }

        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSTextField { parent.query = field.stringValue }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            switch selector {
            case #selector(NSResponder.moveUp(_:)): parent.move(-1)
            case #selector(NSResponder.moveDown(_:)): parent.move(1)
            case #selector(NSResponder.insertNewline(_:)): parent.submit()
            case #selector(NSResponder.cancelOperation(_:)): parent.cancel()
            default: return false
            }
            return true
        }
    }
}
