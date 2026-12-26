import AppKit
import SwiftUI
import PhotoBrowserCore

/// 设置与欢迎引导共用模型：统一管理常规交互偏好（空格预览方式、关闭窗口行为）与双模缓存统计。
@MainActor
final class CacheSettingsModel: ObservableObject {
    /// 磁盘上限的可选档位，单位 GiB；0 表示「仅内存」（不向本地磁盘写入任何缩略图或目录清单）。默认 2 GiB。
    static let limitChoices = [0, 1, 2, 5, 20, 50]
    /// 内存缓存上限的滑块范围，单位 GiB。一格 1536 档位图约 6 MB，所以 2 GiB≈340 格、16 GiB≈2700 格。
    static let memoryRange: ClosedRange<Double> = 2...16
    /// 设置页要能顺手把管线的内存额度也调了，所以拿得到浏览器。
    weak var browser: BrowserController?

    @Published var selectedTab = 0
    @Published var appearanceMode: AppAppearanceMode = AppPreferences.appearanceMode
    @Published var spacebarMode: SpacebarPreviewMode = AppPreferences.spacebarPreviewMode
    @Published var closeBehavior: CloseWindowBehavior = AppPreferences.closeWindowBehavior

    @Published var entryCount = 0
    @Published var thumbnailBytes: Int64 = 0
    @Published var directories: [(path: String, count: Int, bytes: Int64)] = []
    @Published var indexCount = 0
    @Published var indexBytes: Int64 = 0
    @Published var limitGiB = ThumbnailCache.defaultLimitGiB
    @Published var memoryGiB = 8
    /// 目录清单的保鲜期（秒）。0＝关闭，每次进目录都验证。
    @Published var freshnessSeconds = 30
    @Published var busy = false
    @Published var message: String?

    private let cache: ThumbnailCache

    init(cache: ThumbnailCache = .shared) {
        self.cache = cache
        limitGiB = Self.storedLimitGiB()
        refreshPreferences()
        refresh()
    }

    static let limitDefaultsKey = ThumbnailCache.limitDefaultsKey

    static func storedLimitGiB() -> Int {
        guard UserDefaults.standard.object(forKey: limitDefaultsKey) != nil else {
            return ThumbnailCache.defaultLimitGiB
        }
        let stored = UserDefaults.standard.integer(forKey: limitDefaultsKey)
        return limitChoices.contains(stored) ? stored : ThumbnailCache.defaultLimitGiB
    }

    func refreshPreferences() {
        appearanceMode = AppPreferences.appearanceMode
        spacebarMode = AppPreferences.spacebarPreviewMode
        closeBehavior = AppPreferences.closeWindowBehavior
        limitGiB = Self.storedLimitGiB()
    }

    func applyAppearanceMode(_ mode: AppAppearanceMode) {
        appearanceMode = mode
        AppPreferences.appearanceMode = mode
    }

    func applySpacebarMode(_ mode: SpacebarPreviewMode) {
        spacebarMode = mode
        AppPreferences.spacebarPreviewMode = mode
        if mode == .gallery {
            QuickLookPresenter.shared.closeIfVisible()
        }
    }

    func applyCloseBehavior(_ behavior: CloseWindowBehavior) {
        closeBehavior = behavior
        AppPreferences.closeWindowBehavior = behavior
    }

    func refresh() {
        refreshPreferences()
        freshnessSeconds = Int(DirectoryIndexCache.freshness)
        memoryGiB = max(2, ThumbnailMemoryStore.shared.budget * 4 / 3 / 1073741824)
        thumbnailBytes = cache.allocatedBytes
        let targetCache = cache
        Task.detached(priority: .userInitiated) {
            let count = targetCache.entryCount
            let bytes = targetCache.allocatedBytes
            let top = Array(targetCache.topLevelUsage().prefix(20))
            let idxCount = DirectoryIndexCache.shared.entryCount
            let idxBytes = DirectoryIndexCache.shared.allocatedBytes()
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.entryCount = count
                self.thumbnailBytes = bytes
                self.directories = top
                self.indexCount = idxCount
                self.indexBytes = idxBytes
            }
        }
    }

    func applyMemoryLimit(_ value: Int) {
        memoryGiB = value
        let bytes = value * 1024 * 1024 * 1024
        UserDefaults.standard.set(value, forKey: ThumbnailMemoryStore.memoryBudgetKey)
        ThumbnailMemoryStore.shared.setBudget(bytes * 3 / 4)
        browser?.gridController.thumbnails.setMemoryBudget(max(128 * 1024 * 1024, bytes / 4))
        browser?.listController.thumbnails.setMemoryBudget(max(64 * 1024 * 1024, bytes / 8))
        browser?.filmstrip.thumbnails.setMemoryBudget(max(64 * 1024 * 1024, bytes / 8))
        message = "内存缓存上限已设为 \(value) GiB（共享池 \(value * 3 / 4) GiB + 各视图自己的小块）。"
    }

    var memoryHint: String {
        let perTile = 6.0
        let fits = Double(memoryGiB) * 1024 / perTile
        return "一格 1536 档位图约 6 MB：\(memoryGiB) GiB 大约能同时留住 \(Int(fits)) 张。"
    }

    func setFreshness(enabled: Bool) {
        freshnessSeconds = enabled ? 30 : 0
        UserDefaults.standard.set(freshnessSeconds, forKey: DirectoryIndexCache.freshnessKey)
        DirectoryIndexCache.shared.removeAll()
        refresh()
    }

    func applyLimit(_ value: Int) {
        limitGiB = value
        UserDefaults.standard.set(value, forKey: Self.limitDefaultsKey)
        busy = true
        if value == 0 {
            DirectoryIndexCache.shared.setDiskPersistenceEnabled(false)
            Task.detached(priority: .userInitiated) { [cache] in
                cache.setByteLimit(0)
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    Task {
                        await self.reloadAfterMutation()
                        self.message = "已切换为仅内存模式：本地磁盘缓存已清空，浏览期间仅使用内存，退出零残留。"
                    }
                }
            }
            return
        }
        DirectoryIndexCache.shared.setDiskPersistenceEnabled(true)
        cache.setByteLimit(Int64(value) * 1024 * 1024 * 1024)
        Task {
            await reloadAfterMutation()
            message = "本地缓存上限已设为 \(value) GiB，超出部分会按最久未用的顺序回收。"
        }
    }

    func clearAll() {
        busy = true
        Task {
            let removed = cache.purgeAll()
            DirectoryIndexCache.shared.removeAll()
            ThumbnailMemoryStore.shared.removeAll()
            await reloadAfterMutation()
            message = "已清空 \(removed.count) 张缩略图，释放 \(Self.bytes(removed.bytes))；目录清单同时清空。"
        }
    }

    func clearSubtree(_ path: String) {
        busy = true
        Task {
            let removed = cache.purgeSubtree(of: URL(fileURLWithPath: path, isDirectory: true))
            DirectoryIndexCache.shared.removeSubtree(of: URL(fileURLWithPath: path, isDirectory: true))
            await reloadAfterMutation()
            message = "已清空 \((path as NSString).lastPathComponent)：\(removed.count) 张，"
                + "释放 \(Self.bytes(removed.bytes))。"
        }
    }

    private func reloadAfterMutation() async {
        try? await Task.sleep(nanoseconds: 150_000_000)
        refresh()
        busy = false
    }

    func revealInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([cache.cacheRoot])
    }

    static func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    var cachePath: String { cache.cacheRoot.path }
}

struct SettingsView: View {
    @ObservedObject var model: CacheSettingsModel
    var onShowOnboarding: () -> Void

    var body: some View {
        TabView(selection: $model.selectedTab) {
            generalTab
                .tabItem { Label("常规", systemImage: "slider.horizontal.3") }
                .tag(0)
            cacheTab
                .tabItem { Label("缓存", systemImage: "internaldrive") }
                .tag(1)
            aboutTab
                .tabItem { Label("关于", systemImage: "info.circle") }
                .tag(2)
        }
        .frame(width: 540)
    }

    private var generalTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            GroupBox("外观主题") {
                VStack(alignment: .leading, spacing: 10) {
                    Picker("界面外观", selection: Binding(
                        get: { model.appearanceMode },
                        set: { model.applyAppearanceMode($0) })) {
                        ForEach(AppAppearanceMode.allCases, id: \.self) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)

                    Text(model.appearanceMode.detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
            }

            GroupBox("空格键预览") {
                VStack(alignment: .leading, spacing: 10) {
                    Picker("按空格键时", selection: Binding(
                        get: { model.spacebarMode },
                        set: { model.applySpacebarMode($0) })) {
                        ForEach(SpacebarPreviewMode.allCases, id: \.self) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)

                    Text(model.spacebarMode.detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
            }

            GroupBox("关闭主窗口（× / ⌘W）") {
                VStack(alignment: .leading, spacing: 10) {
                    Picker("点击关闭按钮时", selection: Binding(
                        get: { model.closeBehavior },
                        set: { model.applyCloseBehavior($0) })) {
                        ForEach(CloseWindowBehavior.allCases, id: \.self) { behavior in
                            Text(behavior.title).tag(behavior)
                        }
                    }
                    .pickerStyle(.segmented)

                    Text(model.closeBehavior.detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
            }

            GroupBox("操作提示") {
                VStack(alignment: .leading, spacing: 6) {
                    Label("多键鼠标「后退 / 前进」侧键：在大图中按后退退回照片墙，在照片墙中按侧键后退/前进目录。",
                          systemImage: "computermouse")
                        .font(.caption).foregroundStyle(.secondary)
                    Label("右键菜单始终保留「在大图中打开」「快速查看」与「显示简介（可改系统默认打开应用）」。",
                          systemImage: "contextualmenu.and.cursorarrow")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
            }
            Spacer()
        }
        .padding(16)
    }

    private var cacheTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            GroupBox {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("缩略图缓存").font(.headline)
                        Spacer()
                        Text(CacheSettingsModel.bytes(model.thumbnailBytes))
                            .font(.headline.monospacedDigit())
                    }
                    Text("\(model.entryCount) 张缩略图，分布在 \(model.directories.count) 个目录")
                        .font(.callout).foregroundStyle(.secondary)
                    Text("目录清单 \(model.indexCount) 份 · \(CacheSettingsModel.bytes(model.indexBytes))"
                         + "（只记进过的目录）")
                        .font(.callout).foregroundStyle(.secondary)
                    HStack(spacing: 4) {
                        Text(model.cachePath)
                            .font(.caption).foregroundStyle(.tertiary)
                            .lineLimit(1).truncationMode(.middle)
                        Button("在访达中显示") { model.revealInFinder() }
                            .buttonStyle(.link).font(.caption)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(6)
            }

            GroupBox("本地磁盘缓存") {
                VStack(alignment: .leading, spacing: 8) {
                    Picker("最多使用", selection: Binding(
                        get: { model.limitGiB },
                        set: { model.applyLimit($0) })) {
                        ForEach(CacheSettingsModel.limitChoices, id: \.self) { value in
                            Text(value == 0 ? "仅内存" : "\(value) GiB").tag(value)
                        }
                    }
                    .pickerStyle(.segmented)
                    Text(model.limitGiB == 0
                         ? "仅内存模式：浏览期间缩略图与目录清单只保留在内存中，不向本机 SSD 写入缓存，退出应用后本地零残留。"
                         : "每 1 GiB 约可存 5,000 张高清缩略图（默认 2 GiB）；超出后按最久未用顺序自动回收。")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(6)
            }

            GroupBox("内存缓存") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Slider(value: Binding(
                            get: { Double(model.memoryGiB) },
                            set: { model.applyMemoryLimit(Int($0.rounded())) }),
                               in: CacheSettingsModel.memoryRange, step: 1) {
                            Text("上限")
                        }
                        Text("\(model.memoryGiB) GiB")
                            .font(.callout.monospacedDigit())
                            .frame(width: 64, alignment: .trailing)
                    }
                    Text(model.memoryHint + "装在内存里的都是可再生的：系统一有内存压力就会被清掉，不占原图也不会跟别的 App 抢。")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(6)
            }

            GroupBox("目录清单") {
                VStack(alignment: .leading, spacing: 8) {
                    Toggle("复用刚读过的目录清单", isOn: Binding(
                        get: { model.freshnessSeconds > 0 },
                        set: { model.setFreshness(enabled: $0) }))
                    Text(model.freshnessSeconds > 0
                         ? "打开：\(model.freshnessSeconds) 秒内再次进入同一个目录，直接用记住的清单，不做任何磁盘查询；这 \(model.freshnessSeconds) 秒里目录内容变了要过一会儿才看到。"
                         : "关闭：每次进入目录都核对目录修改时间并抽查几个文件，最准；网络盘上每次都会多几次往返。")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(6)
            }

            GroupBox("按目录清理") {
                VStack(alignment: .leading, spacing: 6) {
                    if model.directories.isEmpty {
                        Text("还没有缓存任何目录。").font(.callout).foregroundStyle(.secondary)
                    } else {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 4) {
                                ForEach(model.directories, id: \.path) { entry in
                                    HStack {
                                        Text((entry.path as NSString).lastPathComponent)
                                            .lineLimit(1).truncationMode(.middle)
                                        Spacer()
                                        Text("\(entry.count) 张 · \(CacheSettingsModel.bytes(entry.bytes))")
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                        Button("清理") { model.clearSubtree(entry.path) }
                                            .buttonStyle(.borderless).font(.caption)
                                    }
                                }
                            }
                        }
                        .frame(height: 96)
                    }
                    Divider()
                    HStack {
                        Button(role: .destructive) {
                            model.clearAll()
                        } label: {
                            Text("清空全部缓存")
                        }
                        .disabled(model.busy)
                        if model.busy { ProgressView().controlSize(.small) }
                        Spacer()
                        if let message = model.message {
                            Text(message).font(.caption).foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(6)
            }
            Spacer()
        }
        .padding(16)
    }

    private var aboutTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                if let icon = NSApp.applicationIconImage {
                    Image(nsImage: icon)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 48, height: 48)
                } else {
                    Image(systemName: "photo.on.rectangle.angled")
                        .font(.system(size: 40)).foregroundStyle(.tint)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("RawGlance").font(.title2.weight(.semibold))
                    Text("版本 \(Self.versionText) · GPL-3.0 开源").font(.callout).foregroundStyle(.secondary)
                }
            }
            Text("专为消除 macOS 访达浏览 SMB / NAS 网络共享与海量相机 RAW 目录卡顿而生的纯原生图片浏览器：不建私有图库、绝不修改照片原文件、绝不写入 ._ 扩展属性，支持缩略图墙、列表、大图胶片带三视图与可选仅内存无痕模式。")
                .font(.callout).foregroundStyle(.secondary)
            Text("实测环境：Apple Silicon · macOS 27.3.1")
                .font(.caption).foregroundStyle(.tertiary)
            Divider()
            HStack {
                Button("重新显示欢迎页") { onShowOnboarding() }
                Spacer()
            }
            Spacer()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    static var versionText: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        return "\(short)（build \(build)）"
    }
}

/// 首次启动与「使用引导」展示的欢迎页：双列核心特性卡片 + 首日高频交互偏好一键设定。
struct OnboardingView: View {
    @ObservedObject var model: CacheSettingsModel
    var onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            // 顶部品牌头区
            HStack(spacing: 16) {
                if let icon = NSApp.applicationIconImage {
                    Image(nsImage: icon)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 64, height: 64)
                        .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
                } else {
                    Image(systemName: "photo.on.rectangle.angled")
                        .font(.system(size: 46))
                        .foregroundStyle(.tint)
                }
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("欢迎使用 RawGlance")
                            .font(.system(size: 24, weight: .bold))
                        Text("GPL-3.0")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.quaternary, in: Capsule())
                            .foregroundStyle(.secondary)
                    }
                    Text("专为 SMB / NAS 网络共享与相机 RAW 大目录打造的原生极速看图工具")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.top, 10)

            // 2×2 核心价值卡片
            Grid(horizontalSpacing: 12, verticalSpacing: 12) {
                GridRow {
                    featureCard(
                        symbol: "bolt.horizontal.icloud.fill",
                        tint: .blue,
                        title: "SMB 与相机 RAW 秒开",
                        detail: "流式批量枚举 + 索尼/佳能/尼康/富士/DNG 跳过传感器直取内嵌预览，省去 95%+ 网络传输；文件夹 2×2 拼贴并发秒出。"
                    )
                    featureCard(
                        symbol: "hand.point.up.left.fill",
                        tint: .pink,
                        title: "单手丝滑挑片闭环",
                        detail: "固定列数原地淡入缩放、访达式底部路径与稳视口排序；大图支持左右宽边悬停翻页、胶片带与鼠标侧键前进/返回。"
                    )
                }
                GridRow {
                    featureCard(
                        symbol: "camera.aperture",
                        tint: .orange,
                        title: "中文 EXIF & 原生简介",
                        detail: "右侧栏高清预览并把 exiftool 数百项参数翻译分组；右键「显示简介」支持多选 0ms 容量统计与修改系统默认打开应用。"
                    )
                    featureCard(
                        symbol: "checkmark.shield.fill",
                        tint: .green,
                        title: "纯粹只读 · 零垃圾文件",
                        detail: "不建私有图库、绝不改动原图、绝不向 NAS 写 ._ 扩展属性；默认 2 GiB 本地加速缓存，支持一键切为「仅内存零残留」。"
                    )
                }
            }

            // 首次启动即可顺手选好的高频交互偏好
            VStack(alignment: .leading, spacing: 10) {
                Text("顺手选好你的操作习惯（随时可在「设置…」中更改）")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("界面外观")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Picker("", selection: Binding(
                            get: { model.appearanceMode },
                            set: { model.applyAppearanceMode($0) })) {
                            ForEach(AppAppearanceMode.allCases, id: \.self) { mode in
                                Text(mode.title).tag(mode)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    VStack(alignment: .leading, spacing: 4) {
                        Text("按空格键时")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Picker("", selection: Binding(
                            get: { model.spacebarMode },
                            set: { model.applySpacebarMode($0) })) {
                            ForEach(SpacebarPreviewMode.allCases, id: \.self) { mode in
                                Text(mode.title).tag(mode)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    VStack(alignment: .leading, spacing: 4) {
                        Text("点击左上角关闭（×）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Picker("", selection: Binding(
                            get: { model.closeBehavior },
                            set: { model.applyCloseBehavior($0) })) {
                            ForEach(CloseWindowBehavior.allCases, id: \.self) { behavior in
                                Text(behavior.title).tag(behavior)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(.quaternary.opacity(0.45))
            )

            // 底部启动栏
            HStack {
                Text("从左侧边栏选择磁盘/NAS，或「文件 → 打开文件夹…」开始")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                Spacer()
                Button {
                    onClose()
                } label: {
                    Text("开始浏览")
                        .font(.body.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 2)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(.horizontal, 26)
        .padding(.top, 20)
        .padding(.bottom, 22)
        .frame(width: 672)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func featureCard(symbol: String, tint: Color, title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 26, height: 26)
                    .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                Text(title)
                    .font(.callout.weight(.semibold))
            }
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineSpacing(1.5)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(.background.opacity(0.55))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(.primary.opacity(0.08), lineWidth: 1)
        )
    }
}
