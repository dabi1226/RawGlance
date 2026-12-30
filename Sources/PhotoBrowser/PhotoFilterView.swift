import SwiftUI
import PhotoBrowserCore

/// 只在筛选面板打开时整理菜单。数量来自整份目录清单，选中值即使在新目录没有命中也可取消。
final class PhotoFilterChoices: ObservableObject {
    enum Field: String, CaseIterable, Identifiable {
        case suffix = "文件后缀"
        case camera = "相机型号"
        case lens = "镜头"
        case date = "拍摄日期"

        var id: Self { self }
        var label: String { L(rawValue) }
        var selection: WritableKeyPath<PhotoFilters, Set<String>> {
            switch self {
            case .suffix: return \.extensions
            case .camera: return \.cameras
            case .lens: return \.lenses
            case .date: return \.dates
            }
        }

        func title(_ key: String) -> String {
            if self == .suffix { return BrowserSession.extensionTitle(key) }
            return key.isEmpty ? L("无记录") : key
        }
    }

    struct Row: Identifiable, Equatable {
        let id: String
        let count: Int
    }
    struct State: Equatable {
        var rows = [Field: [Row]]()
        var selected = PhotoFilters()
        var pending = 0
        var reading = false
        var progress: PhotoCatalog.Progress?
        var failure: String?
        var message: String?
    }

    @Published private(set) var state = State()
    private weak var session: BrowserSession?

    func update(from session: BrowserSession) {
        self.session = session
        let catalog = session.photoCatalog
        var new = State(selected: session.filters, pending: catalog.pendingCount,
                        reading: session.isLoading || catalog.loadingCache,
                        progress: catalog.progress, failure: catalog.failure, message: catalog.message)
        for field in Field.allCases {
            let counts: [String: Int]
            switch field {
            case .suffix:
                counts = Dictionary(uniqueKeysWithValues: session.availableExtensions)
            case .camera: counts = catalog.counts.cameras
            case .lens: counts = catalog.counts.lenses
            case .date: counts = catalog.counts.dates
            }
            let keys = Set(counts.keys).union(session.filters[keyPath: field.selection])
            let rows = keys.map { Row(id: $0, count: counts[$0] ?? 0) }.sorted { a, b in
                if field == .suffix, a.count != b.count { return a.count > b.count }
                if field == .date { return a.id > b.id }
                if a.id.isEmpty || b.id.isEmpty { return b.id.isEmpty && !a.id.isEmpty }
                return a.id.localizedStandardCompare(b.id) == .orderedAscending
            }
            new.rows[field] = rows
        }
        if state != new { state = new }
    }

    func set(_ value: String, in field: Field, selected: Bool) {
        guard let session else { return }
        var next = session.filters
        if selected { next[keyPath: field.selection].insert(value) }
        else { next[keyPath: field.selection].remove(value) }
        session.filters = next
    }

    func clear(_ field: Field? = nil) {
        if let field { session?.filters[keyPath: field.selection] = [] }
        else { session?.filters = PhotoFilters() }
    }

    func inspect() { session?.photoCatalog.inspectMissing() }
    func cancel() { session?.photoCatalog.cancelInspection() }
}

struct PhotoFilterView: View {
    typealias Field = PhotoFilterChoices.Field
    @ObservedObject var choices: PhotoFilterChoices
    @State private var expanded: Set<Field>
    @State private var showingHelp = false

    init(choices: PhotoFilterChoices) {
        self.choices = choices
        let active = Field.allCases.filter { !choices.state.selected[keyPath: $0.selection].isEmpty }
        _expanded = State(initialValue: Set(active).union([.suffix]))
    }

    private var state: PhotoFilterChoices.State { choices.state }
    private let help = L("只读取当前文件夹中拍摄信息不全的照片。切换文件夹会停止补读。无记录表示原文件未提供该项。")

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(L("筛选")).font(.headline)
                Spacer()
                Button(L("清除全部")) { choices.clear() }
                    .buttonStyle(.link)
                    .disabled(state.selected.isEmpty)
            }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Field.allCases) { field in
                        group(field)
                    }
                }
                .padding(.trailing, 6)
            }
            .frame(height: contentHeight)
            if state.reading || state.pending > 0 || state.progress != nil || state.failure != nil || state.message != nil {
                Divider()
                footer
            }
        }
        .padding(14)
        .frame(width: 310)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var contentHeight: CGFloat {
        let rows = expanded.reduce(0) { $0 + max(1, state.rows[$1]?.count ?? 0) }
        return min(358, CGFloat(rows * 26 + Field.allCases.count * 34 + 12))
    }

    @ViewBuilder private func group(_ field: Field) -> some View {
        let selected = state.selected[keyPath: field.selection]
        let rows = state.rows[field] ?? []
        let open = expanded.contains(field)
        HStack(spacing: 8) {
            Button {
                if open { expanded.remove(field) } else { expanded.insert(field) }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: open ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 12)
                    Text(field.label).fontWeight(.medium).fixedSize()
                    Spacer(minLength: 0)
                    if !open && !selected.isEmpty {
                        let summary = selected.count == 1
                            ? field.title(selected.first ?? "") : L("已选 %@", selected.count.formatted())
                        Text(summary)
                            .foregroundStyle(Color.accentColor)
                            .lineLimit(1).truncationMode(.middle)
                            .frame(maxWidth: 124, alignment: .trailing)
                            .help(summary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(open ? L("展开") : L("折叠"))
            if !selected.isEmpty {
                Button { choices.clear(field) } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L("清除%@", field.label))
            }
        }
        .frame(height: 30)
        if open {
            if rows.isEmpty {
                Text(state.reading ? L("正在读取…") : (field == .suffix ? L("没有文件") : L("暂无记录")))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 18)
                    .frame(height: 22)
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(rows) { row in
                        let title = field.title(row.id)
                        HStack(spacing: 8) {
                            Toggle(title, isOn: Binding(
                                get: { choices.state.selected[keyPath: field.selection].contains(row.id) },
                                set: { choices.set(row.id, in: field, selected: $0) }
                            ))
                            .toggleStyle(.checkbox)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(title)
                            Spacer(minLength: 0)
                            Text(row.count.formatted()).monospacedDigit()
                                .foregroundStyle(.secondary)
                                .fixedSize()
                        }
                        .padding(.leading, 18)
                        .frame(height: 26)
                    }
                }
            }
        }
    }

    @ViewBuilder private var footer: some View {
        HStack(spacing: 6) {
            if let progress = state.progress {
                ProgressView(value: Double(progress.processed), total: Double(max(1, progress.total)))
                    .progressViewStyle(.linear)
                Text("\(progress.processed) / \(progress.total)").monospacedDigit()
                Button(L("取消")) { choices.cancel() }
            } else if state.reading {
                ProgressView().controlSize(.small)
                Text(L("正在读取…")).foregroundStyle(.secondary)
            } else if let message = state.message, state.pending == 0 {
                Label(message, systemImage: "checkmark.circle")
                    .foregroundStyle(.secondary)
                    .lineLimit(1).minimumScaleFactor(0.85)
                    .help(message)
            } else {
                if let failure = state.failure {
                    Text(failure).foregroundStyle(.red).lineLimit(1).help(failure)
                } else {
                    Text(L("%@ 张待补读", state.pending.formatted())).monospacedDigit()
                }
                Button { showingHelp.toggle() } label: {
                    Image(systemName: "info.circle").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(help)
                .accessibilityLabel(L("补读说明"))
                .popover(isPresented: $showingHelp) {
                    Text(help).frame(width: 210, alignment: .leading).fixedSize(horizontal: false, vertical: true).padding(12)
                }
                Spacer()
                Button(state.failure == nil ? L("补读") : L("重试")) { choices.inspect() }
                    .fixedSize()
                    .disabled(state.pending == 0)
            }
        }
        .frame(height: 26)
    }
}
