import AppKit
import PhotoBrowserCore
import QuickLookUI

/// The right-click menu, shared by all three views.
///
/// It is built from the current selection every time it opens, so it can offer exactly the
/// actions that make sense: "打开" for the pointed item, "重新命名" only for a single one, and
/// the background menu (新建文件夹 / 粘贴项目) when the click missed every photo.
///
/// 剪切／拷贝／粘贴／移到废纸篓／立即删除都由本应用自己实现，见 `FileClipboard` 与
/// `FileOperations`，不走访达那套语义。
enum MediaContextMenu {
    static func make(browser: BrowserController, clickedItem: MediaItem?) -> NSMenu {
        guard let target = clickedItem else { return background(browser: browser) }
        return item(browser: browser, target: target)
    }

    // MARK: - 文件／文件夹

    private static func item(browser: BrowserController, target: MediaItem) -> NSMenu {
        let menu = NSMenu()
        let selection = browser.session.selectedItems
        let urls = selection.isEmpty ? [target.url] : selection.map(\.url)

        func add(_ title: String, _ action: Selector, enabled: Bool = true, key: String = "") {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.target = browser
            item.isEnabled = enabled
            menu.addItem(item)
        }

        add(target.isDirectory && urls.count == 1 ? "打开文件夹" : "打开",
            #selector(BrowserController.openItem), enabled: !urls.isEmpty)
        let openWith = NSMenuItem(title: "打开方式", action: nil, keyEquivalent: "")
        openWith.submenu = openWithMenu(urls: urls, browser: browser)
        menu.addItem(openWith)
        if !target.isDirectory, urls.count == 1 {
            add("在大图中打开", #selector(BrowserController.openSelection))
        }
        menu.addItem(.separator())

        add("剪切", #selector(BrowserController.cutSelection), enabled: !urls.isEmpty, key: "x")
        add("拷贝", #selector(BrowserController.copySelection), enabled: !urls.isEmpty, key: "c")
        add("拷贝文件路径", #selector(BrowserController.copyFilePaths), enabled: !urls.isEmpty)
        menu.addItem(.separator())

        add("重新命名…", #selector(BrowserController.renameSelection), enabled: urls.count == 1)
        add("移到废纸篓", #selector(BrowserController.moveToTrash), enabled: !urls.isEmpty)
        // 按住 ⌥ 就地换成「立即删除…」，和 ⌥Delete 是同一个动作。
        let wipe = NSMenuItem(title: "立即删除…", action: #selector(BrowserController.deletePermanently),
                              keyEquivalent: "")
        wipe.target = browser
        wipe.isEnabled = !urls.isEmpty
        wipe.isAlternate = true
        wipe.keyEquivalentModifierMask = [.option]
        menu.addItem(wipe)
        menu.addItem(.separator())

        add("显示简介", #selector(BrowserController.showFileInfo), enabled: !urls.isEmpty)
        add("快速查看", #selector(BrowserController.showQuickLook), enabled: !urls.isEmpty)
        add("在访达中显示", #selector(BrowserController.revealInFinder), enabled: !urls.isEmpty)
        menu.addItem(.separator())

        if !target.isDirectory {
            add("用 EXIFTool 重新读取", #selector(BrowserController.reloadExif))
            add("复制 EXIF 元数据", #selector(BrowserController.copyExif))
        }
        add("重新读取文件夹", #selector(BrowserController.reloadFolder))
        return menu
    }

    /// 打开方式：应用列表由 LaunchServices 给出（默认应用置顶并标「（默认）」），图标用系统图标，再补一个「其他…」。
    private static func openWithMenu(urls: [URL], browser: BrowserController) -> NSMenu {
        let menu = NSMenu(title: "打开方式")
        guard let first = urls.first, !urls.isEmpty else { return menu }
        let resolution = OpenWithResolver.resolve(for: first)
        for (index, candidate) in resolution.candidates.enumerated() {
            let title = candidate.isDefault ? "\(candidate.name)（默认）" : candidate.name
            let item = NSMenuItem(title: title,
                                  action: #selector(BrowserController.openWithApplication(_:)),
                                  keyEquivalent: "")
            item.target = browser
            item.representedObject = candidate.url
            item.image = OpenWithResolver.applicationIcon(for: candidate.url)
            menu.addItem(item)
            if index == 0, candidate.isDefault, resolution.candidates.count > 1 {
                menu.addItem(.separator())
            }
        }
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        let other = NSMenuItem(title: "其他…", action: #selector(BrowserController.openWithOtherApplication),
                               keyEquivalent: "")
        other.target = browser
        menu.addItem(other)
        return menu
    }

    // MARK: - 空白处

    /// 右键点在照片之外（格子的留白或真正的空白）。
    private static func background(browser: BrowserController) -> NSMenu {
        let menu = NSMenu()

        let folder = NSMenuItem(title: "新建文件夹", action: #selector(BrowserController.newFolder), keyEquivalent: "")
        folder.target = browser
        folder.isEnabled = browser.session.directory != nil
        menu.addItem(folder)

        // 粘贴项目：按住 ⌥ 就地换成「移动粘贴项目」。
        let canPaste = !FileClipboard.shared.isEmpty && browser.session.directory != nil
        let paste = NSMenuItem(title: "粘贴项目", action: #selector(BrowserController.pasteItems), keyEquivalent: "")
        paste.target = browser
        paste.isEnabled = canPaste
        let move = NSMenuItem(title: "移动粘贴项目", action: #selector(BrowserController.movePastedItems),
                              keyEquivalent: "")
        move.target = browser
        move.isEnabled = canPaste
        move.isAlternate = true
        move.keyEquivalentModifierMask = [.option]
        menu.addItem(paste)
        menu.addItem(move)

        menu.addItem(.separator())
        let info = NSMenuItem(title: "显示简介", action: #selector(BrowserController.showCurrentFolderInfo),
                              keyEquivalent: "")
        info.target = browser
        info.isEnabled = browser.session.directory != nil
        menu.addItem(info)

        let reload = NSMenuItem(title: "重新读取文件夹", action: #selector(BrowserController.reloadFolder),
                                keyEquivalent: "")
        reload.target = browser
        menu.addItem(reload)
        return menu
    }
}

/// 系统原生 Quick Look 面板控制器：支持空格一键开关、主窗口切选实时同步，以及预览窗激活时方向键连续翻看。
final class QuickLookPresenter: NSObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    static let shared = QuickLookPresenter()
    private var items: [URL] = []
    private weak var ownerBrowser: BrowserController?

    var isVisible: Bool {
        QLPreviewPanel.sharedPreviewPanelExists() && (QLPreviewPanel.shared()?.isVisible == true)
    }

    func closeIfVisible() {
        guard isVisible else { return }
        QLPreviewPanel.shared()?.orderOut(nil)
    }

    func toggle(_ urls: [URL], startingAt index: Int, browser: BrowserController? = nil) {
        if isVisible {
            closeIfVisible()
        } else {
            show(urls, startingAt: index, browser: browser)
        }
    }

    /// `urls` 是这次可以左右翻的整份列表，`index` 是当前这张在里面的位置。
    func show(_ urls: [URL], startingAt index: Int, browser: BrowserController? = nil) {
        guard !urls.isEmpty, let panel = QLPreviewPanel.shared() else { return }
        if let browser { ownerBrowser = browser }
        items = urls
        panel.dataSource = self
        panel.delegate = self
        panel.reloadData()
        panel.currentPreviewItemIndex = min(max(0, index), urls.count - 1)
        panel.makeKeyAndOrderFront(nil)
    }

    /// Quick Look 已打开时，用户在网格/列表中用方向键或鼠标切换选中项后实时同步预览内容。
    func syncIfVisible(_ urls: [URL], startingAt index: Int, browser: BrowserController? = nil) {
        guard isVisible, !urls.isEmpty, let panel = QLPreviewPanel.shared() else { return }
        if let browser { ownerBrowser = browser }
        let clamped = min(max(0, index), urls.count - 1)
        if items == urls, panel.currentPreviewItemIndex == clamped { return }
        items = urls
        if panel.dataSource !== self { panel.dataSource = self }
        if panel.delegate !== self { panel.delegate = self }
        panel.reloadData()
        panel.currentPreviewItemIndex = clamped
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel) -> Int { items.count }

    func previewPanel(_ panel: QLPreviewPanel, previewItemAt index: Int) -> QLPreviewItem {
        items[index] as NSURL
    }

    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard let event, event.type == .keyDown else { return false }
        if event.keyCode == 49 || event.keyCode == 53 {
            panel.orderOut(nil)
            return true
        }
        if [123, 124, 125, 126].contains(event.keyCode), let ownerBrowser {
            return ownerBrowser.forwardNavigationKeyFromQuickLook(event)
        }
        return false
    }
}

/// 应用自己的文件剪贴板。
///
/// 拷贝的内容同时写进系统剪贴板（别的 App 里也能粘）；剪切只在本应用内有效。
/// 粘贴时优先用自己的内容，自己没有才退回系统剪贴板里别人拷贝的文件。
final class FileClipboard {
    static let shared = FileClipboard()
    private let pasteboard: NSPasteboard
    private(set) var urls: [URL] = []
    private(set) var isCut = false
    private var publishedChangeCount: Int?

    init(pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
    }

    func copy(_ urls: [URL]) {
        self.urls = urls
        isCut = false
        publish(urls)
    }

    func cut(_ urls: [URL]) {
        self.urls = urls
        isCut = true
        publish(urls)
    }

    func clear() {
        let ownsPasteboard = publishedChangeCount == pasteboard.changeCount
        urls = []
        isCut = false
        publishedChangeCount = nil
        if ownsPasteboard { pasteboard.clearContents() }
    }

    /// 这次要粘贴的内容：只要系统剪贴板没被别的复制覆盖，自己的剪切/拷贝记录优先；否则退回系统剪贴板里的文件。
    var pending: (urls: [URL], move: Bool) {
        if !urls.isEmpty, publishedChangeCount == pasteboard.changeCount {
            return (urls, isCut)
        }
        return (MediaDrag.read(pasteboard), false)
    }

    var isEmpty: Bool { pending.urls.isEmpty }

    private func publish(_ urls: [URL]) {
        guard !urls.isEmpty else {
            publishedChangeCount = nil
            return
        }
        MediaDrag.write(urls, to: pasteboard)
        publishedChangeCount = pasteboard.changeCount
    }
}

/// 应用自己的文件操作：拷贝、移动、移到废纸篓、永久删除。
///
/// 为什么不走访达那套：
///
/// * 访达拷贝走 `copyfile`，会把扩展属性、ACL、资源分支一起写给目标。SMB 服务器经常直接
///   拒绝这些元数据，报出来还是「找不到一个或多个必需的项目」这种看不出原因的错。这里
///   只搬数据本身：自己读写字节，时间戳尽力而为地补，写不进去不算失败。
/// * 文件一多，访达的进度、失败清单和取消都靠不住。这里一批操作在后台逐项做，进度按项
///   （大文件带百分比）报给状态栏，Esc 随时取消，失败逐项记下来继续做剩下的。
/// * 回收站自己找：启动卷是 `~/.Trash`，其他卷是 `<卷根>/.Trashes/<uid>`；卷上既没有、
///   也建不出来（多数 SMB 挂载）时不假装成功，交给调用方确认后永久删除。
/// * 同名一律不覆盖：按「名字 2」「名字 3」往后排，和访达“保留两者”的结果一致，但由这里决定。
final class FileOperations {
    struct Outcome {
        var done: [URL] = []
        var failed: [String] = []
        var cancelled = false

        func summary(verb: String) -> String {
            if cancelled { return "已取消\(verb)（完成 \(done.count) 项）" }
            if let first = failed.first {
                return failed.count == 1 ? "\(verb)失败：\(first)" : "\(failed.count) 项\(verb)失败：\(first)"
            }
            return "已\(verb) \(done.count) 项"
        }
    }

    enum Job {
        case transfer(destination: URL, move: Bool)
        case trash
        case delete
    }

    static let shared = FileOperations()
    private let queue = DispatchQueue(label: "PhotoBrowser.file-operations", qos: .userInitiated)
    private let lock = NSLock()
    private var running = false
    private var cancelled = false

    var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return running
    }

    func cancel() {
        lock.lock(); cancelled = true; lock.unlock()
    }

    private var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    /// 一批文件操作。`progress` 与 `completion` 都在主线程回调。
    func run(_ job: Job, urls: [URL], progress: @escaping (String) -> Void,
             completion: @escaping (Outcome) -> Void) {
        guard !urls.isEmpty, !isRunning else { completion(Outcome()); return }
        lock.lock(); running = true; cancelled = false; lock.unlock()
        queue.async { [weak self] in
            var outcome = Outcome()
            // 状态栏不需要每个字节都刷一次：同一批里最多每 0.1 秒报一条。
            var lastReport = CFAbsoluteTimeGetCurrent() - 1
            func report(_ text: String, force: Bool = false) {
                let now = CFAbsoluteTimeGetCurrent()
                guard force || now - lastReport > 0.1 else { return }
                lastReport = now
                DispatchQueue.main.async { progress(text) }
            }
            for (offset, url) in urls.enumerated() {
                guard let self else { return }
                if self.isCancelled { outcome.cancelled = true; break }
                let step = "\(offset + 1)/\(urls.count)"
                let name = url.lastPathComponent
                do {
                    switch job {
                    case .transfer(let destination, let move):
                        let verb = move ? "移动" : "拷贝"
                        report("正在\(verb) \(step)：\(name)", force: true)
                        _ = try Self.transfer(url, to: destination, move: move) { child, done, total in
                            let percent = total > 0 ? "（\(done * 100 / total)%）" : ""
                            report("正在\(verb) \(step)：\(child)\(percent)")
                        }
                    case .trash:
                        report("正在移到废纸篓 \(step)：\(name)", force: true)
                        try Self.trash(url)
                    case .delete:
                        report("正在删除 \(step)：\(name)", force: true)
                        if let failure = Self.remove(url, progress: { child in
                            report("正在删除 \(step)：\(child)")
                        }) {
                            throw NSError(domain: "PhotoBrowser.FileOperations", code: 3, userInfo: [
                                NSLocalizedDescriptionKey: failure
                            ])
                        }
                    }
                    outcome.done.append(url)
                } catch {
                    outcome.failed.append("\(name)：\(error.localizedDescription)")
                }
            }
            DispatchQueue.main.async {
                self?.lock.lock(); self?.running = false; self?.lock.unlock()
                completion(outcome)
            }
        }
    }

    // MARK: - 单项操作

    /// 单项拷贝／移动。移动优先用改名（同卷瞬时完成）；跨卷才自己拷完再删源，
    /// 而且**只有拷贝成功才删源**，中途失败不会两边都没有。
    @discardableResult
    static func transfer(_ url: URL, to directory: URL, move: Bool,
                         progress: (String, Int64, Int64) -> Void) throws -> URL {
        let target = uniqueURL(for: url.lastPathComponent, in: directory)
        if move, sameVolume(url, directory) {
            try FileManager.default.moveItem(at: url, to: target)
            return target
        }
        try copy(url, to: target, progress: progress)
        if move, let failure = remove(url, progress: { _ in }) {
            throw NSError(domain: "PhotoBrowser.FileOperations", code: 4, userInfo: [
                NSLocalizedDescriptionKey: "已拷到目标位置，但原文件删不掉：\(failure)"
            ])
        }
        return target
    }

    /// 拷贝文件或目录：目录自己走一遍，每个文件都能报进度，个别文件失败不拖垮整批。
    static func copy(_ source: URL, to destination: URL, progress: (String, Int64, Int64) -> Void) throws {
        let manager = FileManager.default
        let values = try source.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        if values.isSymbolicLink == true {
            let target = try manager.destinationOfSymbolicLink(atPath: source.path)
            try manager.createSymbolicLink(atPath: destination.path, withDestinationPath: target)
            return
        }
        if values.isDirectory == true {
            try manager.createDirectory(at: destination, withIntermediateDirectories: false)
            let children = try manager.contentsOfDirectory(at: source, includingPropertiesForKeys: nil, options: [])
            for child in children {
                try copy(child, to: destination.appendingPathComponent(child.lastPathComponent), progress: progress)
            }
            if let modified = try? source.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate {
                try? manager.setAttributes([.modificationDate: modified], ofItemAtPath: destination.path)
            }
            return
        }
        progress(source.lastPathComponent, 0, 0)
        try copyFile(source, to: destination, progress: { done, total in
            progress(source.lastPathComponent, done, total)
        })
    }

    /// 只搬数据本身：不复制扩展属性、ACL、资源分支——SMB 上失败多半就失败在这些元数据上。
    static func copyFile(_ source: URL, to destination: URL, progress: (Int64, Int64) -> Void) throws {
        let manager = FileManager.default
        guard manager.createFile(atPath: destination.path, contents: nil) else {
            throw NSError(domain: "PhotoBrowser.FileOperations", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "无法在目标位置创建文件"
            ])
        }
        let total = Int64((try? source.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        do {
            let input = try FileHandle(forReadingFrom: source)
            let output = try FileHandle(forWritingTo: destination)
            defer { try? input.close(); try? output.close() }
            var written: Int64 = 0
            while true {
                guard let chunk = try input.read(upToCount: 4 * 1024 * 1024), !chunk.isEmpty else { break }
                try output.write(contentsOf: chunk)
                written += Int64(chunk.count)
                progress(written, total)
            }
            try? output.synchronize()
        } catch {
            try? manager.removeItem(at: destination)   // 半截文件不要留在目标目录里
            throw error
        }
        // 时间戳尽力而为：写不进去（SMB 常见）不算失败。
        if let modified = try? source.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate {
            try? manager.setAttributes([.modificationDate: modified], ofItemAtPath: destination.path)
        }
    }

    /// 自己递归删：逐个删，个别删不掉就记下来继续删别的；返回第一条错误说明。
    static func remove(_ url: URL, progress: (String) -> Void) -> String? {
        let manager = FileManager.default
        var firstError: String?
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        if values?.isDirectory == true, values?.isSymbolicLink != true {
            let children = (try? manager.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: [])) ?? []
            for child in children {
                if let failure = remove(child, progress: progress), firstError == nil { firstError = failure }
            }
        }
        progress(url.lastPathComponent)
        do {
            try manager.removeItem(at: url)
        } catch {
            if firstError == nil { firstError = "\(url.lastPathComponent)：\(error.localizedDescription)" }
        }
        return firstError
    }

    /// 移到废纸篓：把这个文件挪进它所在卷的回收站目录（同卷改名，不复制数据）。
    static func trash(_ url: URL) throws {
        guard let directory = trashDirectory(for: url) else {
            throw NSError(domain: "PhotoBrowser.FileOperations", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "这个卷上没有可用的废纸篓"
            ])
        }
        let target = uniqueURL(for: url.lastPathComponent, in: directory)
        try FileManager.default.moveItem(at: url, to: target)
    }

    /// 该文件所在卷的回收站目录；卷上不支持回收站时返回 nil。
    static func trashDirectory(for url: URL) -> URL? {
        let manager = FileManager.default
        let root = (try? url.resourceValues(forKeys: [.volumeURLKey]))?.volume
            ?? URL(fileURLWithPath: "/", isDirectory: true)
        if root.path == "/" {
            return manager.homeDirectoryForCurrentUser.appendingPathComponent(".Trash", isDirectory: true)
        }
        let directory = root.appendingPathComponent(".Trashes", isDirectory: true)
            .appendingPathComponent(String(getuid()), isDirectory: true)
        if manager.fileExists(atPath: directory.path) { return directory }
        do {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
            return directory
        } catch {
            return nil
        }
    }

    private static func sameVolume(_ left: URL, _ right: URL) -> Bool {
        let a = (try? left.resourceValues(forKeys: [.volumeURLKey]))?.volume
        let b = (try? right.resourceValues(forKeys: [.volumeURLKey]))?.volume
        return a != nil && a == b
    }

    /// 同名不覆盖：追加「 2」「 3」，和访达一致。
    static func uniqueURL(for name: String, in directory: URL) -> URL {
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var candidate = directory.appendingPathComponent(name)
        var counter = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            let next = ext.isEmpty ? "\(base) \(counter)" : "\(base) \(counter).\(ext)"
            candidate = directory.appendingPathComponent(next)
            counter += 1
        }
        return candidate
    }
}

/// Shared drag support: every media view can start a drag of the selected files and accept a
/// drop of files onto the folder being browsed.
enum MediaDrag {
    static let pasteboardTypes: [NSPasteboard.PasteboardType] = [.fileURL]

    /// 每个文件写文件 URL 与纯文本路径；AppKit 会在剪贴板层把 `public.file-url` 自动桥接成
    /// 老的 `NSFilenamesPboardType` 数组（直接往 `NSPasteboardItem` 塞非 UTI 的老类型名会被系统报错丢弃）。
    /// 三种读法（文件 URL、老文件名数组、纯文本）都能读到。
    static func pasteboardItem(for url: URL) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setString(url.absoluteString, forType: .fileURL)
        item.setString(url.path, forType: .string)
        return item
    }

    /// Writes the URLs so both this app and Finder can read them. `NSDragOperation.copy` is
    /// advertised as well as `.move` so dropping onto 「照片」 imports instead of moving.
    static func write(_ urls: [URL], to pasteboard: NSPasteboard) {
        guard !urls.isEmpty else { return }
        pasteboard.clearContents()
        pasteboard.writeObjects(urls.map(pasteboardItem(for:)))
    }

    static func read(_ pasteboard: NSPasteboard) -> [URL] {
        (pasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL]) ?? []
    }

    /// Copy, move or import, decided by where the drop landed.
    static func operation(for info: NSDraggingInfo) -> NSDragOperation {
        let mask = info.draggingSourceOperationMask
        if mask.contains(.copy) { return .copy }
        if mask.contains(.move) { return .move }
        return .copy
    }
}
