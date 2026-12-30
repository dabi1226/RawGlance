import SwiftUI
import PhotoBrowserCore

/// Save a library only after a successful read-only directory probe.
@MainActor
final class SSHLibrarySettingsModel: ObservableObject {
    struct Draft: Identifiable {
        let id = UUID()
        let original: SSHLibrary?
    }

    @Published private(set) var enabled: Bool
    @Published private(set) var libraries: [SSHLibrary]
    @Published var draft: Draft?
    @Published private(set) var checking = false
    @Published private(set) var error: String?
    private let store: SSHLibraryStore
    private var operation: BlockOperation?
    private let queue = OperationQueue()
    var resize: (() -> Void)?

    init(store: SSHLibraryStore = .shared) {
        self.store = store
        enabled = store.enabled
        libraries = store.libraries
        queue.name = "RawGlance.library.check"
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInitiated
    }

    func refresh() {
        if enabled != store.enabled { enabled = store.enabled }
        if libraries != store.libraries { libraries = store.libraries }
        resize?()
    }

    func setEnabled(_ value: Bool) {
        cancel()
        store.setEnabled(value)
        refresh()
    }

    func remove(_ library: SSHLibrary) {
        store.remove(library)
        refresh()
    }

    func edit(_ original: SSHLibrary? = nil) {
        guard enabled, draft == nil else { return }
        error = nil
        draft = Draft(original: original)
    }

    func cancel() {
        operation?.cancel()
        operation = nil
        checking = false
        error = nil
        draft = nil
    }

    func verifyAndSave(name: String, host: String, root: String, allowOrganizing: Bool = false) {
        guard let draft, !checking else { return }
        do {
            let library = try SSHLibrary(name: name, host: host, root: root, replacing: draft.original)
            if !allowOrganizing, let original = draft.original, original.allowsOrganizing, library == original {
                // Revoking write access does not require a live server.
                try store.makeReadOnly(original)
                self.draft = nil
                refresh()
                return
            }
            checking = true
            error = nil
            let task = BlockOperation()
            operation = task
            task.addExecutionBlock { [weak self, weak task, store] in
                guard let task else { return }
                let result = Result {
                    try store.verify(library, allowOrganizing: allowOrganizing) { !task.isCancelled }
                }
                DispatchQueue.main.async {
                    guard let self, self.operation === task, !task.isCancelled, self.draft?.id == draft.id else { return }
                    self.operation = nil
                    self.checking = false
                    do {
                        let verified = try result.get()
                        try store.save(verified, replacing: draft.original)
                        self.draft = nil
                        self.refresh()
                    } catch {
                        self.error = error.localizedDescription
                    }
                }
            }
            queue.addOperation(task)
        } catch {
            self.error = error.localizedDescription
        }
    }
}

struct SSHLibrarySettings: View {
    @ObservedObject var model: SSHLibrarySettingsModel
    @State private var removing: SSHLibrary?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle(isOn: Binding(get: { model.enabled }, set: model.setEnabled)) {
                Label(L("SSH 远程图库"), systemImage: "server.rack")
                    .fontWeight(.medium)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .toggleStyle(.switch)
            .accessibilityIdentifier("library.enabled")
            Text(L("无需挂载 SMB。图库默认只读，可单独开启文件整理。"))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if model.enabled {
                if model.libraries.count > 2 {
                    ScrollView { rows }.frame(height: 104)
                } else {
                    rows
                }
                Button { model.edit() } label: {
                    Label(L("添加远程图库…"), systemImage: "plus")
                }
                .accessibilityIdentifier("library.add")
            }
        }
        .sheet(item: $model.draft, onDismiss: { model.cancel() }) { draft in
            SSHLibraryEditor(model: model, original: draft.original)
        }
        .alert(L("移除远程图库？"), isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
               presenting: removing) { value in
            Button(L("取消"), role: .cancel) {}
            Button(L("移除"), role: .destructive) { model.remove(value) }
        } message: { value in
            Text(L("仅从本机移除「%@」的连接设置。NAS 上的文件不受影响。", value.name))
        }
    }

    private var rows: some View {
        VStack(spacing: 8) {
            ForEach(model.libraries) { library in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(verbatim: library.name).fontWeight(.medium).lineLimit(1)
                            Label(library.allowsOrganizing ? L("可整理") : L("只读"),
                                  systemImage: library.allowsOrganizing ? "pencil" : "lock")
                                .font(.caption).foregroundStyle(.secondary).fixedSize()
                        }
                        Text(verbatim: library.displayPath(for: library.url))
                            .foregroundStyle(.secondary).font(.callout).lineLimit(1).truncationMode(.middle)
                            .help(library.displayPath(for: library.url))
                    }
                    Spacer()
                    Button(L("编辑")) { model.edit(library) }
                    Button { removing = library } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(L("移除"))
                }
            }
        }
    }
}

struct SSHLibraryEditor: View {
    @ObservedObject var model: SSHLibrarySettingsModel
    let original: SSHLibrary?
    @State private var name: String
    @State private var host: String
    @State private var root: String
    @State private var allowOrganizing: Bool

    init(model: SSHLibrarySettingsModel, original: SSHLibrary?) {
        self.model = model
        self.original = original
        _name = State(initialValue: original?.name ?? "")
        _host = State(initialValue: original?.host ?? "")
        _root = State(initialValue: original?.root ?? "")
        _allowOrganizing = State(initialValue: original?.allowsOrganizing ?? false)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(original == nil ? L("添加远程图库") : L("编辑远程图库"), systemImage: "server.rack")
                .font(.headline)
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 12) {
                GridRow {
                    Text(L("图库名称"))
                    TextField(L("图库名称"), text: $name, prompt: Text(verbatim: "RAW"))
                        .labelsHidden().accessibilityIdentifier("library.name")
                }
                GridRow {
                    Text(L("SSH 主机"))
                    TextField(L("SSH 主机"), text: $host, prompt: Text(verbatim: "nas"))
                        .labelsHidden().accessibilityIdentifier("library.host")
                }
                GridRow {
                    Text(L("远程文件夹"))
                    TextField(L("远程文件夹"), text: $root, prompt: Text(verbatim: "/volume2/RAW"))
                        .labelsHidden().accessibilityIdentifier("library.root")
                }
            }
            .disabled(model.checking)
            .disableAutocorrection(true)
            .onChange(of: host) { _, _ in allowOrganizing = false }
            .onChange(of: root) { _, _ in allowOrganizing = false }
            Text(L("使用 Mac 已信任的 SSH 主机和免密登录。NAS 需要 Python 3.8 或更新版本。保存前只检查目录读取权限。"))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                Picker(L("访问模式"), selection: $allowOrganizing) {
                    Text(L("只读")).tag(false)
                    Text(L("允许文件整理")).tag(true)
                }
                .pickerStyle(.segmented)
                .disabled(model.checking)
                .accessibilityIdentifier("library.access")
                Text(allowOrganizing
                    ? L("可以在图库内新建文件夹、改名、移动和拷贝。移到图库废纸篓的项目仍占用 NAS 空间，可放回原处。")
                    : L("可以浏览和导出原件到 Mac，不会更改 NAS 上的文件。"))
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let error = model.error {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if model.checking { ProgressView().controlSize(.small) }
                Spacer()
                Button(L("取消")) { model.cancel() }.keyboardShortcut(.cancelAction)
                Button(L("测试并保存")) {
                    model.verifyAndSave(name: name, host: host, root: root, allowOrganizing: allowOrganizing)
                }
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.isEmpty || host.isEmpty || root.isEmpty || model.checking)
                    .accessibilityIdentifier("library.save")
            }
        }
        .padding(24)
        .frame(width: SettingsView.contentWidth)
        .fixedSize(horizontal: false, vertical: true)
        .interactiveDismissDisabled(model.checking)
    }
}
