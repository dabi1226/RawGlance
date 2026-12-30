import CoreServices
import Foundation
import PhotoBrowserCore
import QuartzCore

extension URL {
    /// `realpath(3)` 形状的路径。
    ///
    /// 内核的 FSEvents 和 `NSWorkspace` 的挂载通知给的都是这个形状（`/tmp` 会变成 `/private/tmp`），
    /// 而用户点进来的路径不一定，两边直接比字符串会漏（实测：卸载通知里是 `/private/tmp/...`，
    /// 会话里是 `/tmp/...`，前缀一比就早退了）。Foundation 的 `resolvingSymlinksInPath()` 在本机
    /// macOS 27 上并不解析 `/tmp`，所以走 realpath。
    ///
    /// 路径已经不在了（盘被拔掉、目录被删）时 realpath 会失败，这时**逐级往上找一个还在的祖先**再
    /// 把剩下的部分接回去——否则掉线后的路径会退回未解析的形状，正好在"判断这块盘是不是我在看的
    /// 那块"时比不中。
    var canonicalFilePath: String {
        guard isFileURL else { return browsingPath }
        if let resolved = realpath(path, nil) {
            defer { free(resolved) }
            return String(cString: resolved)
        }
        var missing: [String] = []
        var current = standardizedFileURL
        while current.path != "/" {
            missing.insert(current.lastPathComponent, at: 0)
            current = current.deletingLastPathComponent()
            if let resolved = realpath(current.path, nil) {
                defer { free(resolved) }
                return ([String(cString: resolved)] + missing).joined(separator: "/")
            }
        }
        return standardizedFileURL.path
    }
}

/// 只盯**当前浏览的那一个目录**：内核推“这里变了”，应用才去重读一次。
///
/// 这里没有任何轮询、也不碰整棵库：`FSEventStream` 是系统的事件通知，安静时零开销；收到事件后
/// 先用 `minimumInterval` 攒一波（拷一批照片进来是几百个事件，重读一次就够），再回到主线程报一次。
/// 子目录深处的变化**不算**：这一层的清单没变，重读只会让整面墙的文件夹拼贴白算一遍。
///
/// 实测：SMB 挂载上本机发起的写入/改名/删除能收到带文件名的逐条事件，和本地 APFS 一致。
final class DirectoryWatcher {
    /// 两波刷新之间至少隔这么久，避免持续拷贝时一秒重读十次。
    private let minimumInterval: CFTimeInterval = 1.0
    /// 交给 FSEvents 自身的合并窗口。
    private let latency: CFTimeInterval = 0.3

    /// stream 与待发刷新只在串行队列上访问；`watchedURL` 与代数用轻量锁保护，避免主线程 `queue.sync`
    /// 卡在 SMB 挂载点的 `realpath` 或 `FSEventStreamStart` 上。
    private let queue: DispatchQueue
    private let stateLock = NSLock()
    private var watchGeneration: UInt64 = 0
    private let installed = StreamState()
    private var pending: DispatchWorkItem?
    private var lastDelivery: CFTimeInterval = 0
    private var watchedURL: URL?
    /// 内核报回来的是 `realpath(3)` 形状的路径：`/tmp/x` 报成 `/private/tmp/x`，不带 FileEvents 时
    /// 还带尾斜杠。比较“是不是这一层”必须用同一种形状，所以这里在后台队列算一次标准形状。
    ///
    /// 注意不能用 Foundation 的 `resolvingSymlinksInPath()`：本机 macOS 27 上它并不解析 `/tmp`
    /// （实测它原样返回，而内核报的是 `/private/tmp/...`），拿它比较会把所有事件都滤掉。
    private var canonicalPath: String?

    /// 正在盯的目录；nil 表示没在盯。纯内存读取，绝不阻塞主线程。
    var watched: URL? {
        stateLock.lock(); defer { stateLock.unlock() }
        return watchedURL
    }
    /// 主线程回调：被盯的目录里有**这一层**的变化。
    var onChange: (() -> Void)?

    /// 只在监听队列上操作流。独立持有句柄，让清理任务可以在监听器释放后运行。
    private final class StreamState {
        var stream: FSEventStreamRef?

        func close() {
            guard let stream else { return }
            self.stream = nil
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }

    /// FSEvents 持有这个上下文。监听器释放后，排队中的旧回调只会看到空引用。
    private final class CallbackContext {
        weak var owner: DirectoryWatcher?
        let generation: UInt64

        init(owner: DirectoryWatcher, generation: UInt64) {
            self.owner = owner
            self.generation = generation
        }
    }

    init(queue: DispatchQueue = DispatchQueue(label: "PhotoBrowser.directory-watch", qos: .utility)) {
        self.queue = queue
    }

    deinit {
        // installStream 或事件回调可能在监听队列上释放最后一个强引用。
        // 异步移交句柄，避免等待自己的队列，也不让主线程等待网络卷。
        pending?.cancel()
        queue.async { [installed] in installed.close() }
    }

    /// 换目录：主线程只更新目标并抓取当前事件游标，`realpath` 与流启停全部放到后台队列。
    func watch(_ url: URL?) {
        let target = url?.isFileURL == true ? url?.browsingDirectoryURL : nil
        stateLock.lock()
        if target == watchedURL, target != nil {
            stateLock.unlock()
            return
        }
        watchGeneration &+= 1
        let generation = watchGeneration
        watchedURL = target
        stateLock.unlock()

        // 抓取调用这一刻的全局事件 ID（纯内存调用，零磁盘 I/O）：即使后台启动流晚了几毫秒，
        // 这几毫秒内刚落盘的新文件也会被 FSEvents 补报回来。
        let sinceEvent = FSEventsGetCurrentEventId()
        queue.async { [weak self] in
            self?.installStream(target: target, generation: generation, since: sinceEvent)
        }
    }

    func stop() {
        stateLock.lock()
        watchGeneration &+= 1
        let generation = watchGeneration
        watchedURL = nil
        stateLock.unlock()
        queue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let current = self.watchGeneration
            self.stateLock.unlock()
            if current == generation { self.tearDown() }
        }
    }

    private func installStream(target: URL?, generation: UInt64, since: FSEventStreamEventId) {
        stateLock.lock()
        guard watchGeneration == generation else { stateLock.unlock(); return }
        stateLock.unlock()

        tearDown()
        guard let target else { return }

        let resolvedCanonical = target.canonicalFilePath
        stateLock.lock()
        guard watchGeneration == generation else { stateLock.unlock(); return }
        stateLock.unlock()

        let callbackContext = CallbackContext(owner: self, generation: generation)
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(callbackContext).toOpaque(),
            retain: { pointer in
                guard let pointer else { return nil }
                _ = Unmanaged<CallbackContext>.fromOpaque(pointer).retain()
                return pointer
            },
            release: { pointer in
                if let pointer { Unmanaged<CallbackContext>.fromOpaque(pointer).release() }
            }, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            guard let info, count > 0 else { return }
            let context = Unmanaged<CallbackContext>.fromOpaque(info).takeUnretainedValue()
            guard let owner = context.owner, owner.isCurrent(context.generation) else { return }
            let list = paths.assumingMemoryBound(to: UnsafePointer<CChar>?.self)
            let changed = (0..<count).map { index in
                (path: list[index].map { String(cString: $0) } ?? "", flags: flags[index])
            }
            owner.receive(changed, generation: context.generation)
        }
        let startSince = since != 0 ? since : FSEventStreamEventId(kFSEventStreamEventIdSinceNow)
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagNoDefer
            | kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagFileEvents)
        let stream = withExtendedLifetime(callbackContext) {
            FSEventStreamCreate(nil, callback, &context, [target.path] as CFArray, startSince, latency, flags)
        }
        guard let created = stream else {
            clearWatchedIfCurrent(generation)
            return
        }
        FSEventStreamSetDispatchQueue(created, queue)
        guard FSEventStreamStart(created) else {
            FSEventStreamInvalidate(created)
            FSEventStreamRelease(created)
            clearWatchedIfCurrent(generation)
            return
        }
        installed.stream = created
        canonicalPath = resolvedCanonical
        lastDelivery = 0
    }

    private func isCurrent(_ generation: UInt64) -> Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return watchGeneration == generation && watchedURL != nil
    }

    private func clearWatchedIfCurrent(_ generation: UInt64) {
        stateLock.lock()
        if watchGeneration == generation { watchedURL = nil }
        stateLock.unlock()
    }

    /// 回调已经在 `queue` 上：先筛“是不是这一层”，再攒一波。
    ///
    /// 两条都要看路径和事件标志：子目录里写东西时，那个**子目录自己**也会报一条“被修改”
    /// （它的 mtime 动了），但这一层的清单并没有变，不该因此重读；反过来，直接子项被新建、
    /// 删除、改名，或者**文件**被改写（缩略图要重做）都算数。
    static func needsRefresh(base: String, path raw: String, flags: FSEventStreamEventFlags) -> Bool {
        let rescan = FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs
            | kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped
            | kFSEventStreamEventFlagEventIdsWrapped | kFSEventStreamEventFlagRootChanged)
        if flags & rescan != 0 { return true }
        // This sentinel carries the watched directory's path even on an idle
        // drive. Treating it as a write caused a second full scan on every open.
        guard flags & FSEventStreamEventFlags(kFSEventStreamEventFlagHistoryDone) == 0 else { return false }
        let path = raw.count > 1 && raw.hasSuffix("/") ? String(raw.dropLast()) : raw
        if path == base { return true }
        guard (path as NSString).deletingLastPathComponent == base else { return false }
        if flags & FSEventStreamEventFlags(kFSEventStreamEventFlagItemRenamed) != 0 { return true }
        guard !(path as NSString).lastPathComponent.hasPrefix(".") else { return false }
        let entry = FSEventStreamEventFlags(kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRemoved
            | kFSEventStreamEventFlagItemCloned | kFSEventStreamEventFlagItemFinderInfoMod
            | kFSEventStreamEventFlagItemInodeMetaMod)
        if flags & entry != 0 { return true } // Includes Finder visibility changes.
        if flags & FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir) != 0 { return false }
        if flags & FSEventStreamEventFlags(kFSEventStreamEventFlagItemModified) != 0 { return true }
        return flags & FSEventStreamEventFlags(kFSEventStreamEventFlagItemChangeOwner
            | kFSEventStreamEventFlagItemXattrMod) == 0
    }

    private func receive(_ events: [(path: String, flags: FSEventStreamEventFlags)], generation: UInt64) {
        guard let base = canonicalPath,
              events.contains(where: { Self.needsRefresh(base: base, path: $0.path, flags: $0.flags) }) else { return }
        let now = CACurrentMediaTime()
        let quiet = minimumInterval - (now - lastDelivery)
        // 还在上一波里：把这一波挂到安静之后再报一次，别每个事件都重读。
        pending?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.deliver(generation) }
        pending = item
        if quiet <= 0 { item.perform() } else { queue.asyncAfter(deadline: .now() + quiet, execute: item) }
    }

    private func deliver(_ generation: UInt64) {
        guard isCurrent(generation) else { return }
        lastDelivery = CACurrentMediaTime()
        pending = nil
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isCurrent(generation) else { return }
            self.onChange?()
        }
    }

    private func tearDown() {
        pending?.cancel()
        pending = nil
        canonicalPath = nil
        installed.close()
    }
}
