import SwiftUI
import PhotoBrowserCore

/// 设置窗口的内容。刻意用 SwiftUI 写：这一页是"表单 + 状态联动"，正是声明式 UI 的强项，
/// 而缩略图墙那种像素密集的地方仍然留在 AppKit。
///
/// 这一页只做三件事：**看用量、定上限、清缓存**。它不碰网格、不碰解码，改坏了删掉这一个文件
/// 就能回到原状，所以让新范式从这里开始是最安全的。
@MainActor
final class CacheSettingsModel: ObservableObject {
    /// 磁盘上限的可选档位，单位 GiB；0 表示「仅内存」（不向本地磁盘写入任何缩略图或目录清单）。默认 2 GiB。
    static let limitChoices = [0, 1, 2, 5, 20, 50]
    /// 内存缓存上限的滑块范围，单位 GiB。一格 1536 档位图约 6 MB，所以 2 GiB≈340 格、16 GiB≈2700 格。
    static let memoryRange: ClosedRange<Double> = 2...16
    /// 设置页要能顺手把管线的内存额度也调了，所以拿得到浏览器。
    weak var browser: BrowserController?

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
        refresh()
    }

    /// 上限存在 `UserDefaults`：它是一条用户偏好，不是缓存的一部分，清缓存不该把它抹掉。
    static let limitDefaultsKey = ThumbnailCache.limitDefaultsKey

    static func storedLimitGiB() -> Int {
        guard UserDefaults.standard.object(forKey: limitDefaultsKey) != nil else {
            return ThumbnailCache.defaultLimitGiB
        }
        let stored = UserDefaults.standard.integer(forKey: limitDefaultsKey)
        return limitChoices.contains(stored) ? stored : ThumbnailCache.defaultLimitGiB
    }

    func refresh() {
        freshnessSeconds = Int(DirectoryIndexCache.freshness)
        // 显示的是"总内存缓存额度"：共享池是它的 3/4，还原回去才是用户设的那个数。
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

    /// 改内存缓存上限。
    ///
    /// 内存里其实有两层：共享像素池（跨视图复用）和每条管线自己的小块缓存。两层都用一份额度的话，
    /// 实际占用会是设置值的两倍——实测设 2 GiB 时进程 RSS 4.4 GB。所以这里按比例分：共享池拿大头
    /// （75%），管线那层拿 25%，加起来就是设置的那个数。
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

    /// 当前缓存全部读进内存大概要多少，给用户一个可判断的数字。
    var memoryHint: String {
        let perTile = 6.0   // 1536×1024×4 字节 ≈ 6 MB
        let fits = Double(memoryGiB) * 1024 / perTile
        return "一格 1536 档位图约 6 MB：\(memoryGiB) GiB 大约能同时留住 \(Int(fits)) 张。"
    }

    /// 保鲜期开关。打开＝刚扫过的清单在窗口内直接复用，反复进退同一目录不做任何 I/O；
    /// 关闭＝每次进目录都核对目录 mtime 并抽样验证，最准也最贵。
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

    /// 清某一棵目录树。设置页里列出的每一行都能单独清，和"硬刷新"是同一套底层能力。
    func clearSubtree(_ path: String) {
        busy = true
        Task {
            let removed = cache.purgeSubtree(of: URL(fileURLWithPath: path, isDirectory: true))
            await reloadAfterMutation()
            message = "已清空 \((path as NSString).lastPathComponent)：\(removed.count) 张，"
                + "释放 \(Self.bytes(removed.bytes))。"
        }
    }

    /// 清理是在缓存自己的队列上跑的，界面这一侧的统计要等它跑完再读，否则显示的是旧数。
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
        TabView {
            cacheTab
                .tabItem { Label("缓存", systemImage: "internaldrive") }
            aboutTab
                .tabItem { Label("关于", systemImage: "info.circle") }
        }
        // 只定宽，高度交给内容：写死高度会让 TabView 比窗口高，上下一起被裁掉一截。
        .frame(width: 520)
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
                Image(systemName: "photo.on.rectangle.angled")
                    .font(.system(size: 40)).foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text("RawGlance").font(.title2.weight(.semibold))
                    Text("版本 \(Self.versionText) · GPL-3.0 开源").font(.callout).foregroundStyle(.secondary)
                }
            }
            Text("专为消除 macOS 访达浏览 SMB / NAS 网络共享与本地大目录卡顿而生的原生图片与 RAW 浏览器：不建私有图库、不改原文件，支持缩略图墙、列表、大图胶片带三视图与可选仅内存无痕缓存。")
                .font(.callout).foregroundStyle(.secondary)
            Divider()
            HStack {
                Button("重新显示引导") { onShowOnboarding() }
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

/// 首次启动时露一次脸的引导页。不做多步流程：三条规则说完就关。
struct OnboardingView: View {
    var onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "photo.stack").font(.system(size: 36)).foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text("RawGlance").font(.title2.weight(.semibold))
                    Text("三件事，够用了").font(.callout).foregroundStyle(.secondary)
                }
            }
            VStack(alignment: .leading, spacing: 10) {
                bullet("folder", "从「文件 → 打开文件夹…」开始",
                       "一行几张是设定的（四档，在工具栏的 −/+ 上选），窗口怎么缩放都不改列数，只改照片大小。")
                bullet("photo.on.rectangle", "看到的先出来，剩下的自己加载",
                       "当前屏幕优先解码，铺满之后继续在后台把整个目录解完，不用滚到哪里才解哪里。")
                bullet("arrow.clockwise", "「重新读取」与「硬刷新」都在文件菜单里",
                       "硬刷新只丢弃当前目录这棵树的缓存并重新读取；别处的缓存、你的原图都不动。")
            }
            HStack {
                Spacer()
                Button("开始使用") { onClose() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 460)
    }

    private func bullet(_ symbol: String, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol).frame(width: 20).foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.callout.weight(.medium))
                Text(detail).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
