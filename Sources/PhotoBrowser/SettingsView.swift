import AppKit
import SwiftUI
import PhotoBrowserCore

/// 草稿只存在于设置窗口内。磁盘清理和偏好写入都必须经过「应用」。
@MainActor
final class CacheSettingsModel: ObservableObject {
    struct Preferences: Equatable, Sendable {
        var diskGiB: Int
        /// nil follows system pressure; only a manual choice goes into the draft.
        var memoryGiB: Double?
        var freshnessSeconds: Int

        var diskBytes: Int64 { Int64(diskGiB) * 1_073_741_824 }
    }

    enum Operation: Equatable, Sendable {
        case apply(Preferences)
        case clearAll
        case clearSubtree(String)
    }

    struct Confirmation {
        let id = UUID()
        let operation: Operation
        let title: String
        let detail: String
        let action: String
    }

    struct Usage: Sendable {
        let thumbnailCount: Int
        let thumbnailBytes: Int64
        let metadataCount: Int
        let metadataBytes: Int64
        let indexCount: Int
        let indexBytes: Int64
        let directories: [(path: String, count: Int, bytes: Int64)]
        var totalBytes: Int64 { thumbnailBytes + metadataBytes + indexBytes }

        init(cache: ThumbnailCache, index: DirectoryIndexCache) {
            thumbnailCount = cache.entryCount
            metadataCount = cache.photoMetadataCount
            metadataBytes = cache.photoMetadataBytes
            thumbnailBytes = max(0, cache.allocatedBytes - metadataBytes)
            indexCount = index.entryCount
            indexBytes = index.allocatedBytes()
            directories = cache.topLevelUsage()
        }
    }

    static let limitChoices = [0, 1, 2, 5, 20, 50]
    weak var browser: BrowserController? {
        didSet { memoryPressureChanged(browser?.memoryPressureLevel ?? .normal) }
    }
    var presentConfirmation: ((Confirmation) -> Void)?

    @Published private(set) var appearanceMode = AppPreferences.appearanceMode
    @Published private(set) var closeBehavior = AppPreferences.closeWindowBehavior
    @Published private(set) var memoryPressureLevel: MemoryPressureLevel = .normal
    var dynamicMemoryGiB: Double { ThumbnailMemoryBudget.dynamic(pressure: memoryPressureLevel).totalGiB }

    func memoryPressureChanged(_ level: MemoryPressureLevel) {
        memoryPressureLevel = level
    }

    static func memoryLabel(_ amount: Double) -> String {
        amount == 0.5 ? "512 MiB" : "\(Int(amount)) GiB"
    }

    @Published private(set) var usage: Usage?
    @Published private(set) var busy = false
    @Published private(set) var successMessage: String?
    @Published private(set) var errorMessage: String?
    @Published private(set) var applied: Preferences
    @Published var draft: Preferences {
        didSet {
            if oldValue != draft { successMessage = nil }
        }
    }
    private(set) var confirmation: Confirmation?
    var hasChanges: Bool { draft != applied }
    var disablingDisk: Bool { applied.diskGiB > 0 && draft.diskGiB == 0 }

    private let cache: ThumbnailCache
    private let index: DirectoryIndexCache
    private let defaults: UserDefaults
    private let memory: ThumbnailMemoryStore
    private var readTask: Task<Void, Never>?
    private var dismissTask: Task<Void, Never>?
    private(set) var pendingWrite: Task<Void, Never>?

    init(cache: ThumbnailCache = .shared, index: DirectoryIndexCache = .shared,
         defaults: UserDefaults = BrowserStorage.defaults, memory: ThumbnailMemoryStore = .shared) {
        self.cache = cache
        self.index = index
        self.defaults = defaults
        self.memory = memory
        let preferences = Preferences(
            diskGiB: Int(cache.currentByteLimit / 1_073_741_824),
            memoryGiB: ThumbnailMemoryStore.manualMemoryGiB(defaults: defaults),
            freshnessSeconds: (defaults.object(forKey: DirectoryIndexCache.freshnessKey) as? Int) ?? 30
        )
        applied = preferences
        draft = preferences
    }

    // 从菜单切换外观时，不能抹掉尚未提交的缓存草稿。
    func refreshPreferences() {
        appearanceMode = AppPreferences.appearanceMode
        closeBehavior = AppPreferences.closeWindowBehavior
    }

    func applyAppearanceMode(_ mode: AppAppearanceMode) {
        appearanceMode = mode
        AppPreferences.appearanceMode = mode
    }

    func applyCloseBehavior(_ behavior: CloseWindowBehavior) {
        closeBehavior = behavior
        AppPreferences.closeWindowBehavior = behavior
    }

    func refreshUsage() {
        guard !busy else { return }
        readTask?.cancel()
        readTask = Task { [weak self, cache, index] in
            let snapshot = await Task.detached(priority: .userInitiated) {
                Usage(cache: cache, index: index)
            }.value
            guard !Task.isCancelled else { return }
            self?.usage = snapshot
        }
    }

    func cancelChanges() {
        guard !busy else { return }
        cancelConfirmation()
        successMessage = nil
        draft = applied
    }

    func requestApply() {
        guard !busy, confirmation == nil, hasChanges else { return }
        let operation = Operation.apply(draft)
        if disablingDisk {
            var detail = L("将立即删除 RawGlance 在本机磁盘上的全部缩略图、拍摄信息缓存和目录清单。原图和内存缓存不受影响。下次启动后需重新读取文件。")
            if let usage, usage.totalBytes > 0 {
                detail += "\n\n" + L("预计释放 %@。", Self.bytes(usage.totalBytes))
            }
            ask(Confirmation(operation: operation, title: L("关闭磁盘缓存并立即清除？"),
                             detail: detail,
                             action: L("关闭并清除")))
        } else if draft.diskGiB < applied.diskGiB {
            // 排队中的缩略图写入也受新上限影响，不能只看点「应用」这一刻的占用。
            ask(Confirmation(operation: operation, title: L("将磁盘缓存上限降至 %@ GiB？", String(draft.diskGiB)),
                             detail: L("如果超过新上限，将优先清理最久未使用的缓存。原图不受影响。"),
                             action: L("降低上限")))
        } else {
            run(operation)
        }
    }

    func requestClearAll() {
        ask(Confirmation(operation: .clearAll, title: L("清空全部缓存？"),
                         detail: L("将立即清除缩略图、拍摄信息、目录清单以及内存中的预览缓存。原图不受影响，继续浏览时会重新生成缓存。"),
                         action: L("清空缓存")))
    }

    func requestClearSubtree(_ path: String) {
        ask(Confirmation(operation: .clearSubtree(path), title: L("清除此文件夹及子文件夹的缓存？"),
                         detail: URL.directoryForCacheKey(path).libraryPath + "\n\n" + L("将清除此范围内的缩略图、拍摄信息缓存和目录清单。原图不受影响。"),
                         action: L("清除缓存")))
    }

    private func ask(_ request: Confirmation) {
        guard !busy, confirmation == nil else { return }
        confirmation = request
        presentConfirmation?(request)
    }

    func cancelConfirmation() { confirmation = nil }

    func confirm() {
        guard let request = confirmation, !busy else { return }
        confirmation = nil
        if case .apply(let target) = request.operation, target != draft { return }
        run(request.operation)
    }

    private func run(_ operation: Operation) {
        busy = true
        successMessage = nil
        errorMessage = nil
        readTask?.cancel()
        dismissTask?.cancel()
        // 先停止可能回填磁盘的视图预热，再让后台写队列清空已提交的内容。
        let affected: BrowserController?
        switch operation {
        case .clearAll:
            affected = browser
            if affected == nil { memory.removeAll() }
        case .clearSubtree(let path):
            if let current = browser?.session.directory?.browsingPath,
               current == path || current.hasPrefix(path == "/" ? "/" : path + "/") {
                affected = browser
            } else { affected = nil }
        case .apply:
            affected = nil
        }
        affected?.beginPreviewPurge()
        pendingWrite = Task { [cache, index, applied, weak affected] in
            defer {
                pendingWrite = nil
                affected?.endPreviewPurge()
            }
            let (thumbnails, indexes, snapshot) = await Task.detached(priority: .userInitiated) {
                var thumbnails = CacheMutationResult()
                var indexes = CacheMutationResult()
                switch operation {
                case .apply(let target) where target.diskGiB != applied.diskGiB:
                    if target.diskGiB == 0 {
                        indexes = index.setDiskPersistenceEnabled(false)
                        thumbnails = cache.setByteLimit(0)
                    } else {
                        let enable = !index.diskPersistenceEnabled
                        if enable { indexes = index.setDiskPersistenceEnabled(true) }
                        if indexes.succeeded {
                            thumbnails = cache.setByteLimit(target.diskBytes)
                            if enable && cache.currentByteLimit == 0 {
                                _ = index.setDiskPersistenceEnabled(false, clearDiskOnDisable: false)
                            }
                        }
                    }
                case .apply:
                    break
                case .clearAll:
                    thumbnails = cache.purgeAll()
                    indexes = index.removeAll()
                case .clearSubtree(let path):
                    let url = URL.directoryForCacheKey(path)
                    thumbnails = cache.purgeSubtree(of: url)
                    indexes = index.purgeSubtree(of: url)
                }
                return (thumbnails, indexes, Usage(cache: cache, index: index))
            }.value

            // 即使删除部分文件失败，磁盘写入也可能已经关闭。按实际状态保存偏好。
            let failures = thumbnails.failures + indexes.failures
            let removed = thumbnails.bytes + indexes.bytes
            var result = L("已清理")
            if case .apply(let target) = operation {
                if target.diskGiB == applied.diskGiB || cache.currentByteLimit == target.diskBytes {
                    save(target)
                    result = target.diskGiB == 0 && applied.diskGiB > 0 ? L("已关闭磁盘缓存") : L("已应用")
                } else {
                    errorMessage = L("未能应用设置") + "\n" + failures.joined(separator: "\n")
                }
            }
            usage = snapshot
            if errorMessage == nil && !failures.isEmpty {
                let summary: String
                if case .apply = operation {
                    summary = L("%@，清理未完成", result)
                } else {
                    summary = L("部分缓存未能清除")
                }
                errorMessage = summary + "\n" + failures.joined(separator: "\n")
            }
            busy = false
            if errorMessage == nil {
                showSuccess(result, releasedBytes: removed)
            }
        }
    }

    private func showSuccess(_ message: String, releasedBytes: Int64) {
        successMessage = releasedBytes > 0 ? L("%@ · 释放 %@", message, Self.bytes(releasedBytes)) : message
        dismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { self?.successMessage = nil }
        }
    }

    private func save(_ target: Preferences) {
        if target.diskGiB != applied.diskGiB {
            defaults.set(target.diskGiB, forKey: ThumbnailCache.limitDefaultsKey)
        }
        if target.memoryGiB != applied.memoryGiB {
            if let manual = target.memoryGiB {
                defaults.set(manual, forKey: ThumbnailMemoryStore.memoryBudgetKey)
            } else {
                defaults.removeObject(forKey: ThumbnailMemoryStore.memoryBudgetKey)
            }
            if let browser {
                browser.applyMemoryBudget(defaults: defaults)
            } else {
                let budget = ThumbnailMemoryStore.memoryBudget(defaults: defaults, pressure: memoryPressureLevel)
                memory.setBudget(budget.sharedBytes)
            }
        }
        if target.freshnessSeconds != applied.freshnessSeconds {
            defaults.set(target.freshnessSeconds, forKey: DirectoryIndexCache.freshnessKey)
        }
        applied = target
    }

    func revealInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([cache.cacheRoot])
    }

    static func bytes(_ value: Int64) -> String {
        if value == 0 { return "0 B" }
        return ByteCountFormatter.string(fromByteCount: value, countStyle: .binary)
    }
}

private struct InfoButton: View {
    let title: String
    let text: String
    @State private var showing = false

    var body: some View {
        Button { showing.toggle() } label: {
            Image(systemName: "info.circle")
                .foregroundStyle(.secondary)
                .frame(width: 18, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L("%@说明", title))
        .help(text)
        .popover(isPresented: $showing, arrowEdge: .trailing) {
            Text(text)
                .frame(width: 240, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .padding(14)
        }
    }
}

/// 系统分段控件按整列等宽排列，不受各选项标题长度影响。
private struct PreferencePicker<Value: Equatable>: NSViewRepresentable {
    let label: String
    let choices: [Value]
    let title: KeyPath<Value, String>
    let value: Value
    let select: (Value) -> Void

    final class Coordinator: NSObject {
        var picker: PreferencePicker
        init(_ picker: PreferencePicker) { self.picker = picker }

        @objc func changed(_ sender: NSSegmentedControl) {
            guard picker.choices.indices.contains(sender.selectedSegment) else { return }
            picker.select(picker.choices[sender.selectedSegment])
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSSegmentedControl {
        let control = NSSegmentedControl(labels: choices.map { $0[keyPath: title] }, trackingMode: .selectOne,
                                         target: context.coordinator, action: #selector(Coordinator.changed(_:)))
        control.segmentDistribution = .fillEqually
        control.setContentHuggingPriority(.defaultLow, for: .horizontal)
        control.setAccessibilityLabel(label)
        return control
    }

    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        context.coordinator.picker = self
        control.selectedSegment = choices.firstIndex(of: value) ?? -1
    }
}

struct SettingsView: View {
    @ObservedObject var model: CacheSettingsModel
    let sshLibraries: SSHLibrarySettingsModel
    let section: SettingsWindowController.Section
    @State private var managing = false

    // 各页共用按译文测得的宽度，长标签与等宽分段都能完整显示。
    static let contentWidth: CGFloat = {
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        func widest(_ titles: [String]) -> CGFloat {
            titles.map { ceil(($0 as NSString).size(withAttributes: [.font: font]).width) }.max() ?? 0
        }
        let labels = widest([L("外观"), L("关闭主窗口时")])
        let segments = [AppAppearanceMode.allCases.map(\.title),
                        CloseWindowBehavior.allCases.map(\.title)]
        let controls = segments.map { (widest($0) + 24) * CGFloat($0.count) }.max() ?? 0
        return max(490, labels + controls + 72)
    }()

    var body: some View {
        VStack(spacing: 18) {
            switch section {
            case .general: general
            case .cache: cache
            case .experiments: SSHLibrarySettings(model: sshLibraries)
            }
        }
        .padding(.horizontal, 26)
        .padding(.vertical, 24)
        .frame(width: Self.contentWidth)
        .fixedSize(horizontal: false, vertical: true)
        .sheet(isPresented: $managing) { CacheManagerView(model: model) }
    }

    private var general: some View {
        Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 18) {
            GridRow {
                Text(L("外观"))
                PreferencePicker(label: L("外观"), choices: AppAppearanceMode.allCases,
                                 title: \.title, value: model.appearanceMode, select: model.applyAppearanceMode)
            }
            GridRow {
                Text(L("关闭主窗口时"))
                PreferencePicker(label: L("关闭主窗口时"), choices: CloseWindowBehavior.allCases,
                                 title: \.title, value: model.closeBehavior, select: model.applyCloseBehavior)
            }
        }
    }

    @ViewBuilder private var cache: some View {
        Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 18) {
            GridRow {
                HStack(spacing: 4) {
                    Text(L("磁盘上限"))
                    InfoButton(title: L("磁盘上限"), text: L("磁盘上限包含缩略图和拍摄信息缓存，目录清单另计。「仅内存」仍保留设置和上次打开的路径。"))
                }
                Picker(L("磁盘上限"), selection: $model.draft.diskGiB) {
                    ForEach(CacheSettingsModel.limitChoices, id: \.self) { amount in
                        Text(amount == 0 ? L("仅内存") : "\(amount) GiB").tag(amount)
                    }
                }
                .labelsHidden()
                .frame(width: 190, alignment: .trailing)
                .frame(maxWidth: .infinity, alignment: .trailing)
            }

            GridRow {
                HStack(spacing: 4) {
                    Text(L("内存上限"))
                    InfoButton(title: L("内存上限"), text: L("动态模式随内存压力调整缩略图预算。手动模式保留所选上限。内存紧张时都会减少后台预读。大图预览等内存另计。"))
                }
                Picker(L("内存上限"), selection: $model.draft.memoryGiB) {
                    Text(L("动态（%@）", CacheSettingsModel.memoryLabel(model.dynamicMemoryGiB)))
                        .tag(nil as Double?)
                    Divider()
                    ForEach(ThumbnailMemoryBudget.choicesGiB, id: \.self) { amount in
                        Text(verbatim: CacheSettingsModel.memoryLabel(amount)).tag(Optional(amount))
                    }
                }
                .labelsHidden()
                .frame(width: 190, alignment: .trailing)
                .frame(maxWidth: .infinity, alignment: .trailing)
            }

            GridRow {
                HStack(spacing: 4) {
                    Text(L("复用目录清单"))
                    InfoButton(title: L("复用目录清单"), text: L("开启后，30 秒内重访文件夹可直接使用上次的清单。关闭后，每次打开都会核对目录，网络磁盘可能稍慢。"))
                }
                Toggle(L("复用目录清单"), isOn: Binding(
                    get: { model.draft.freshnessSeconds > 0 },
                    set: { model.draft.freshnessSeconds = $0 ? 30 : 0 }
                ))
                .toggleStyle(.switch)
                .labelsHidden()
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .disabled(model.busy)

        Divider()

        HStack {
            Text(L("磁盘占用"))
            Spacer()
            if let usage = model.usage {
                Text(CacheSettingsModel.bytes(usage.totalBytes))
                    .monospacedDigit().foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.small)
            }
            Button(L("管理缓存…")) { managing = true }.disabled(model.busy)
        }

        HStack {
            if model.disablingDisk && !model.busy && model.errorMessage == nil {
                Label(L("应用后将立即清除磁盘缓存"), systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .lineLimit(1).minimumScaleFactor(0.85)
            } else {
                CacheFeedback(model: model)
            }
            Spacer()
            Button(L("取消")) { model.cancelChanges() }
                .fixedSize()
                .disabled(model.busy || !model.hasChanges)
            Button(L("应用")) { model.requestApply() }
                .keyboardShortcut(.defaultAction)
                .fixedSize()
                .disabled(model.busy || !model.hasChanges)
        }
    }
}

/// 除了错误和待确认的清除操作，只临时显示结果。错误详情可以点击查看。
private struct CacheFeedback: View {
    @ObservedObject var model: CacheSettingsModel
    @State private var showingError = false

    var body: some View {
        if model.busy {
            ProgressView().controlSize(.small)
            Text(L("正在处理…")).foregroundStyle(.secondary)
        } else if let error = model.errorMessage {
            Button { showingError.toggle() } label: {
                Label(String(error.prefix { !$0.isNewline }), systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
                    .lineLimit(1).minimumScaleFactor(0.85)
            }
            .buttonStyle(.plain)
            .help(error)
            .popover(isPresented: $showingError) {
                Text(error).textSelection(.enabled)
                    .frame(width: 300, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(14)
            }
        } else if let message = model.successMessage {
            Label(message, systemImage: "checkmark.circle")
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .help(message)
        }
    }
}

private struct CacheManagerView: View {
    @ObservedObject var model: CacheSettingsModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(L("管理缓存")).font(.title2.weight(.semibold))
                Spacer()
                Button(L("在访达中显示")) { model.revealInFinder() }
                    .disabled(model.applied.diskGiB == 0 || model.busy)
            }
            if let usage = model.usage {
                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 8) {
                    GridRow {
                        Text(L("缩略图"))
                        Text(L("%@ 张", usage.thumbnailCount.formatted()))
                        Text(CacheSettingsModel.bytes(usage.thumbnailBytes))
                            .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                    GridRow {
                        Text(L("拍摄信息"))
                        Text(L("%@ 份", usage.metadataCount.formatted()))
                        Text(CacheSettingsModel.bytes(usage.metadataBytes))
                            .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                    GridRow {
                        Text(L("目录清单"))
                        Text(L("%@ 份", usage.indexCount.formatted()))
                        Text(CacheSettingsModel.bytes(usage.indexBytes))
                            .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                }
                .monospacedDigit()

                HStack(spacing: 4) {
                    Text(L("缓存的文件夹（%@）", usage.directories.count.formatted())).font(.headline)
                    InfoButton(title: L("按文件夹清理"), text: L("每行显示该文件夹及子文件夹的缩略图与拍摄信息总量。清理时也会删除相应的目录清单。"))
                }
                List(usage.directories, id: \.path) { entry in
                    HStack(spacing: 12) {
                        let path = URL.directoryForCacheKey(entry.path).libraryPath
                        Text(path)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .help(path)
                        Spacer(minLength: 0)
                        Text(CacheSettingsModel.bytes(entry.bytes))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                        Button(L("清理…")) { model.requestClearSubtree(entry.path) }
                            .controlSize(.small)
                            .disabled(model.busy)
                    }
                    .padding(.vertical, 4)
                }
                .listStyle(.bordered)
                .overlay {
                    if usage.directories.isEmpty {
                        Text(L("没有磁盘缓存")).foregroundStyle(.secondary)
                    }
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            HStack {
                Button(L("清空全部缓存…"), role: .destructive) { model.requestClearAll() }
                    .fixedSize()
                    .disabled(model.busy)
                Spacer()
                CacheFeedback(model: model)
                Spacer()
                Button(L("完成")) { dismiss() }
                    .fixedSize()
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.busy)
            }
        }
        .padding(22)
        .frame(width: 566, height: 436)
        .interactiveDismissDisabled(model.busy)
        .onAppear { model.refreshUsage() }
    }
}

struct OnboardingView: View {
    let openFolder: () -> Void
    let resume: () -> Void
    let settings: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            if let icon = NSApp.applicationIconImage {
                Image(nsImage: icon)
                    .resizable().interpolation(.high)
                    .frame(width: 100, height: 100)
                    .accessibilityHidden(true)
            }
            Text("RawGlance").font(.system(size: 27, weight: .semibold))
                .padding(.top, 6)
                .padding(.bottom, 28)
            VStack(spacing: 10) {
                Button(action: openFolder) {
                    Label(L("打开文件夹…"), systemImage: "folder")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                Button(action: resume) {
                    Text(L("继续浏览")).frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
            .controlSize(.large)
            .frame(width: 224)
            Button(action: settings) { Label(L("设置…"), systemImage: "gearshape") }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .padding(.top, 22)
        }
        .frame(width: 360)
        .padding(.top, 28)
        .padding(.bottom, 26)
    }
}
