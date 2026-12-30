import AppKit
import CryptoKit
import Darwin
import PhotoBrowserCore
import QuickLookUI

/// The right-click menu, shared by both browsers and the detail view.
///
/// 文件夹菜单里的粘贴指向该文件夹，空白菜单指向当前目录。多选没有唯一目标。
///
/// 剪切／拷贝／粘贴／移到废纸篓／立即删除都由本应用自己实现，见 `FileClipboard` 与
/// `FileOperations`，不走访达那套语义。
enum MediaContextMenu {
    static func make(browser: BrowserController, clickedItem: MediaItem?) -> NSMenu {
        if browser.isSSHLocation || clickedItem?.url.isSSHLibrary == true {
            let menu = NSMenu()
            menu.allowsContextMenuPlugIns = false
            func add(_ title: String, _ action: Selector, item: MediaItem? = nil) {
                let command = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
                command.target = browser
                command.representedObject = item
            }
            if let clickedItem {
                if !browser.singleControllerIsVisible, clickedItem.isDirectory || clickedItem.isPhoto || clickedItem.isNativelyPlayableVideo {
                    add(clickedItem.isDirectory ? L("打开文件夹") : L("打开"),
                        #selector(BrowserController.openContextItem(_:)), item: clickedItem)
                }
                if browser.allowsSSHOrganization {
                    if clickedItem.isDirectory, browser.session.selection.count == 1, browser.session.current == clickedItem {
                        addPasteItems(to: menu, browser: browser, folder: clickedItem)
                    }
                    add(L("移到图库废纸篓"), #selector(BrowserController.moveToTrash))
                    add(L("重新命名…"), #selector(BrowserController.renameSelection))
                    menu.addItem(.separator())
                    add(L("拷贝"), #selector(BrowserController.copySelection))
                    add(L("剪切"), #selector(BrowserController.cutSelection))
                }
                if !clickedItem.isDirectory {
                    add(L("导出原件到 Mac…"), #selector(BrowserController.exportSSHOriginals))
                }
                add(L("拷贝文件路径"), #selector(BrowserController.copyFilePaths))
                if clickedItem.isPhoto, browser.session.selection.count == 1 {
                    menu.addItem(.separator())
                    add(L("重新读取元数据"), #selector(BrowserController.reloadExif))
                    add(L("复制全部 EXIF 元数据"), #selector(BrowserController.copyExif))
                }
            } else {
                if browser.allowsSSHOrganization {
                    add(L("新建文件夹"), #selector(BrowserController.newFolder))
                    addPasteItems(to: menu, browser: browser, folder: nil)
                    menu.addItem(.separator())
                    add(L("图库废纸篓…"), #selector(BrowserController.showSSHTrash))
                }
                add(L("重新读取文件夹"), #selector(BrowserController.reloadFolder))
            }
            return menu
        }
        guard let target = clickedItem else { return background(browser: browser) }
        return item(browser: browser, target: target)
    }

    // MARK: - 文件／文件夹

    private static func item(browser: BrowserController, target: MediaItem) -> NSMenu {
        let menu = NSMenu()
        let count = max(1, browser.session.selection.count)
        let first = browser.session.current ?? target

        func add(_ title: String, _ action: Selector, enabled: Bool = true, key: String = "", symbol: String? = nil) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.target = browser
            item.isEnabled = enabled
            if let symbol {
                item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
                if #available(macOS 27, *) { item.preferredImageVisibility = .visible }
            }
            menu.addItem(item)
        }

        if !browser.singleControllerIsVisible {
            let open = NSMenuItem(title: target.isDirectory ? L("打开文件夹") : L("打开"),
                                  action: #selector(BrowserController.openContextItem(_:)), keyEquivalent: "")
            open.representedObject = target
            open.target = browser
            menu.addItem(open)
        }
        let openWith = NSMenuItem(title: L("打开方式"), action: nil, keyEquivalent: "")
        openWith.submenu = openWithMenu(for: first, browser: browser)
        if target.isDirectory && !browser.singleControllerIsVisible {
            // Keep the less common folder "Open With" available under Option.
            openWith.isAlternate = true
            openWith.keyEquivalentModifierMask = [.option]
        }
        menu.addItem(openWith)

        if target.isDirectory, browser.session.selection.count == 1, first == target {
            addPasteItems(to: menu, browser: browser, folder: target)
        }
        menu.addItem(.separator())

        let trashTitle = count > 1 ? L("将 %@ 项移到废纸篓", String(count)) : L("移到废纸篓")
        add(trashTitle, #selector(BrowserController.moveToTrash), symbol: "trash")
        // 只有显式菜单操作才提供「立即删除…」，按键不触发永久删除。
        let deleteTitle = count > 1 ? L("立即删除 %@ 项…", String(count)) : L("立即删除…")
        let wipe = NSMenuItem(title: deleteTitle, action: #selector(BrowserController.deletePermanently),
                              keyEquivalent: "")
        wipe.target = browser
        wipe.image = NSImage(systemSymbolName: "trash.slash", accessibilityDescription: nil)
        if #available(macOS 27, *) { wipe.preferredImageVisibility = .visible }
        wipe.isAlternate = true
        wipe.keyEquivalentModifierMask = [.option]
        menu.addItem(wipe)
        menu.addItem(.separator())

        add(L("显示简介"), #selector(BrowserController.showFileInfo))
        add(L("重新命名…"), #selector(BrowserController.renameSelection), enabled: count == 1)
        add(L("快速查看"), #selector(BrowserController.showQuickLook))
        menu.addItem(.separator())

        add(L("拷贝"), #selector(BrowserController.copySelection), key: "c")
        add(L("剪切"), #selector(BrowserController.cutSelection), key: "x")
        add(L("拷贝文件路径"), #selector(BrowserController.copyFilePaths))
        menu.addItem(.separator())
        add(L("在访达中显示"), #selector(BrowserController.revealInFinder))

        if !target.isDirectory {
            add(L("重新读取元数据"), #selector(BrowserController.reloadExif), enabled: count == 1)
            add(L("复制全部 EXIF 元数据"), #selector(BrowserController.copyExif), enabled: count == 1)
        }
        return menu
    }

    private final class ApplicationMenu: NSMenu, NSMenuDelegate {
        var lookup: Operation?
        var tracking = false
        func menuWillOpen(_ menu: NSMenu) { tracking = true }
        func menuDidClose(_ menu: NSMenu) { tracking = false }
        deinit { lookup?.cancel() }
    }

    /// 右击时不等待 LaunchServices 或网络文件。若子菜单已展开，不能把鼠标下的
    /// 「其他…」换成某个应用，否则松手会打开错误的程序。
    private static func openWithMenu(for target: MediaItem, browser: BrowserController) -> NSMenu {
        let menu = ApplicationMenu(title: L("打开方式"))
        menu.delegate = menu
        let other = NSMenuItem(title: L("其他…"), action: #selector(BrowserController.openWithOtherApplication),
                               keyEquivalent: "")
        other.target = browser
        menu.addItem(other)
        menu.lookup = OpenWithResolver.load(for: target.url, isDirectory: target.isDirectory) {
            [weak menu, weak browser] candidates in
            guard let menu, let browser, !candidates.isEmpty else { return }
            let keepFirstItem = menu.tracking
            if keepFirstItem { menu.addItem(.separator()) }
            else { menu.removeItem(other) }
            for (index, candidate) in candidates.enumerated() {
                let title = candidate.isDefault ? L("%@（默认）", candidate.name) : candidate.name
                let item = NSMenuItem(title: title, action: #selector(BrowserController.openWithApplication(_:)),
                                      keyEquivalent: "")
                item.target = browser
                item.representedObject = candidate.url
                item.image = candidate.icon
                menu.addItem(item)
                if index == 0, candidate.isDefault, candidates.count > 1 { menu.addItem(.separator()) }
            }
            if !keepFirstItem {
                menu.addItem(.separator())
                menu.addItem(other)
            }
        }
        return menu
    }

    private static func addPasteItems(to menu: NSMenu, browser: BrowserController, folder: MediaItem?) {
        let context = browser.pasteContext(for: folder)
        guard folder == nil || context != nil else { return }
        for moving in [false, true] {
            let action = moving ? #selector(BrowserController.movePastedItems(_:)) : #selector(BrowserController.pasteItems(_:))
            let item = NSMenuItem(title: moving ? L("移动粘贴项目") : L("粘贴项目"), action: action, keyEquivalent: "")
            item.target = browser
            item.representedObject = context
            item.isEnabled = context != nil
            if moving {
                item.isAlternate = true
                item.keyEquivalentModifierMask = [.option]
            }
            menu.addItem(item)
        }
    }

    // MARK: - 空白处

    /// 右键点在照片之外（格子的留白或真正的空白）。
    private static func background(browser: BrowserController) -> NSMenu {
        let menu = NSMenu()

        let folder = NSMenuItem(title: L("新建文件夹"), action: #selector(BrowserController.newFolder), keyEquivalent: "")
        folder.target = browser
        folder.isEnabled = browser.session.directory != nil
        menu.addItem(folder)

        addPasteItems(to: menu, browser: browser, folder: nil)

        menu.addItem(.separator())
        let info = NSMenuItem(title: L("显示简介"), action: #selector(BrowserController.showCurrentFolderInfo),
                              keyEquivalent: "")
        info.target = browser
        info.isEnabled = browser.session.directory != nil
        menu.addItem(info)

        let reload = NSMenuItem(title: L("重新读取文件夹"), action: #selector(BrowserController.reloadFolder),
                                keyEquivalent: "")
        reload.target = browser
        menu.addItem(reload)
        return menu
    }
}

extension BrowserController {
    /// The context menu refers to the clicked file, which can be any member
    /// of the selection. Batch operations still receive the entire selection.
    @objc func openContextItem(_ sender: NSMenuItem) {
        guard !singleControllerIsVisible, let item = sender.representedObject as? MediaItem else { return }
        activateItem(item)
    }
}

/// 单选时与当前清单共享存储，多选时只记下所选行。Quick Look 按需取 URL，
/// 普通的状态刷新既不重建数万条路径，也不把用户翻到的页面改回第一张。
struct QuickLookSelection {
    enum Update: Equatable { case unchanged, select(Int), reload(Int), close }

    private var revision = -1
    private var selection = IndexSet()
    private var items = [MediaItem]()
    private var rows: [Int]?
    var count: Int { rows?.count ?? items.count }
    var isGroup: Bool { rows != nil }

    func url(at index: Int) -> URL? {
        guard index >= 0, index < count else { return nil }
        return items[rows?[index] ?? index].url
    }

    mutating func update(from session: BrowserSession, currentIndex: Int, startingAt preferred: Int? = nil) -> Update {
        guard let first = session.selection.first else {
            self = QuickLookSelection()
            return .close
        }
        let sameListing = revision == session.listingRevision
        if sameListing, selection == session.selection { return .unchanged }
        let previous = url(at: currentIndex)
        selection = session.selection
        if sameListing, !isGroup, selection.count == 1 { return .select(first) }
        revision = session.listingRevision
        items = session.items
        rows = selection.count > 1 ? Array(selection) : nil
        if let preferred, items.indices.contains(preferred), selection.count > 1 {
            // A force click outside the group previews just that file. The
            // underlying selection remains intact when the panel closes.
            if let position = rows?.firstIndex(of: preferred) { return .reload(position) }
            rows = [preferred]
            return .reload(0)
        }
        guard let rows else { return .reload(first) }
        // 排序或移除组中其他文件后继续看同一张，不能按旧下标跳到同组的别张照片。
        let position = previous.flatMap { url in rows.firstIndex { items[$0].url == url } }
        return .reload(position ?? 0)
    }
}

@MainActor
final class QuickLookPresenter: NSObject, @preconcurrency QLPreviewPanelDataSource, @preconcurrency QLPreviewPanelDelegate {
    static let shared = QuickLookPresenter()
    private var selection = QuickLookSelection()
    private weak var ownerBrowser: BrowserController?

    var isVisible: Bool {
        QLPreviewPanel.sharedPreviewPanelExists() && (QLPreviewPanel.shared()?.isVisible == true)
    }

    private func reset() {
        selection = QuickLookSelection()
        ownerBrowser = nil
    }

    func closeIfVisible() {
        if isVisible { QLPreviewPanel.shared()?.orderOut(nil) }
        reset()
    }

    func windowWillClose(_ notification: Notification) { reset() }

    func windowDidResignKey(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in
            if self?.isVisible == false { self?.reset() }
        }
    }

    func show(browser: BrowserController, startingAt index: Int? = nil) {
        guard !browser.isSSHLocation, !browser.session.selection.isEmpty, let panel = QLPreviewPanel.shared() else { return }
        reset()
        ownerBrowser = browser
        panel.dataSource = self
        panel.delegate = self
        synchronize(panel, browser: browser, startingAt: index)
        panel.makeKeyAndOrderFront(nil)
    }

    func syncIfVisible(browser: BrowserController) {
        guard ownerBrowser === browser, isVisible, let panel = QLPreviewPanel.shared() else { return }
        if browser.isSSHLocation { closeIfVisible(); return }
        synchronize(panel, browser: browser)
    }

    private func synchronize(_ panel: QLPreviewPanel, browser: BrowserController, startingAt index: Int? = nil) {
        let result = selection.update(from: browser.session, currentIndex: panel.currentPreviewItemIndex, startingAt: index)
        switch result {
        case .unchanged: break
        case .close: closeIfVisible()
        case .select(let index): panel.currentPreviewItemIndex = index
        case .reload(let index):
            panel.reloadData()
            panel.currentPreviewItemIndex = index
        }
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel) -> Int { selection.count }

    // 系统在收起面板或快速切换清单时仍可能询问旧行。不可用项不借用邻图的地址。
    private final class UnavailableItem: NSObject, QLPreviewItem {
        var previewItemURL: URL? { nil }
    }

    func previewPanel(_ panel: QLPreviewPanel, previewItemAt index: Int) -> QLPreviewItem {
        guard let url = selection.url(at: index) else { return UnavailableItem() }
        return url as NSURL
    }

    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard let event, event.type == .keyDown else { return false }
        if event.keyCode == 49 || event.keyCode == 53 {
            closeIfVisible()
            return true
        }
        // 多选预览由系统在组内浏览，不能向下方视图转发方向键并清掉多选。
        if !selection.isGroup, [123, 124, 125, 126].contains(event.keyCode), let ownerBrowser {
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

    init(pasteboard: NSPasteboard = AppPreferences.pasteboard) {
        self.pasteboard = pasteboard
    }

    private var capturedItems: [MediaItem] = []

    @discardableResult
    func copy(_ urls: [URL]) -> Bool { publish(urls, items: [], cut: false) }

    @discardableResult
    func cut(_ urls: [URL]) -> Bool { publish(urls, items: [], cut: true) }

    @discardableResult
    func copy(items: [MediaItem]) -> Bool { publish(items.map(\.url), items: items, cut: false) }

    @discardableResult
    func cut(items: [MediaItem]) -> Bool { publish(items.map(\.url), items: items, cut: true) }

    func clear() {
        let ownsPasteboard = publishedChangeCount == pasteboard.changeCount
        urls = []
        capturedItems = []
        isCut = false
        publishedChangeCount = nil
        if ownsPasteboard { pasteboard.clearContents() }
    }

    /// 保留剪切时的版本，不能在几分钟后把同名的新照片当作原件移走。
    /// 外部应用替换过剪贴板时，不继承本程序的剪切标记或文件信息。
    var pending: (urls: [URL], move: Bool, items: [MediaItem], changeCount: Int) {
        let generation = pasteboard.changeCount
        if !urls.isEmpty, publishedChangeCount == generation {
            return (urls, isCut, capturedItems, generation)
        }
        let external = MediaDrag.read(pasteboard)
        return (generation == pasteboard.changeCount ? external : [], false, [], generation)
    }

    var isEmpty: Bool {
        if publishedChangeCount == pasteboard.changeCount { return urls.isEmpty }
        // Avoid asking AppKit to materialize remote/promised file objects during
        // menu validation. Resolve the URLs only when Paste is invoked.
        return pasteboard.availableType(from: MediaDrag.pasteboardTypes) == nil
    }
    var changeCount: Int { pasteboard.changeCount }

    /// Only mark ownership. Keep SSH paths, versions and transfer intent in
    /// the browser process. Never publish a remote item as a local file URL.
    func markSSHSelection() -> Int? {
        clear()
        pasteboard.clearContents()
        let marker = NSPasteboard.PasteboardType("io.github.dabi1226.RawGlance.ssh-selection")
        guard pasteboard.setString(UUID().uuidString, forType: marker) else { return nil }
        return pasteboard.changeCount
    }

    /// 只消耗本次成功移动的项目。用户在等待期间复制的新内容始终优先。
    func didMove(_ moved: [URL], from expectedChangeCount: Int) {
        guard !moved.isEmpty, pasteboard.changeCount == expectedChangeCount,
              publishedChangeCount == expectedChangeCount else { return }
        let completed = Set(moved.map { $0.browsingPath })
        let remaining = urls.filter { !completed.contains($0.browsingPath) }
        guard remaining.count != urls.count else { return }
        let items = capturedItems.filter { !completed.contains($0.url.browsingPath) }
        guard pasteboard.changeCount == expectedChangeCount else { return }
        if remaining.isEmpty { clear() }
        else { _ = publish(remaining, items: items, cut: isCut) }
    }

    private func publish(_ urls: [URL], items: [MediaItem], cut: Bool) -> Bool {
        let marker = NSPasteboard.PasteboardType("io.github.dabi1226.RawGlance.clipboard-owner")
        let token = UUID().uuidString
        guard !urls.isEmpty, urls.allSatisfy(\.isFileURL),
              MediaDrag.write(urls, to: pasteboard, marker: (marker, token)) else { return false }
        let generation = pasteboard.changeCount
        guard pasteboard.string(forType: marker) == token, generation == pasteboard.changeCount else { return false }
        self.urls = urls
        capturedItems = items
        isCut = cut
        publishedChangeCount = generation
        return true
    }

}

/// 应用自己的文件操作：拷贝、移动、移到废纸篓、永久删除。
///
/// 为什么不走访达那套：
///
/// * 访达拷贝走 `copyfile`，会把扩展属性、ACL、资源分支一起写给目标。SMB 服务器经常直接
///   拒绝这些元数据，报出来还是「找不到一个或多个必需的项目」这种看不出原因的错。这里
///   分块写入数据，单独处理扩展属性，时间戳尽力保留。跨卷移动还要回读副本核对内容。
/// * 文件一多，访达的进度、失败清单和取消都靠不住。这里一批操作在后台逐项做，进度按项
///   （大文件带百分比）报给状态栏，Esc 随时取消，失败逐项记下来继续做剩下的。
/// * 只移动到同卷的安全废纸篓，不可用时保留原件。永久删除必须另行显式确认。
/// * 同名一律不覆盖：按「名字 2」「名字 3」往后排，和访达“保留两者”的结果一致，但由这里决定。
final class FileOperations {
    /// 只在内存中保存实际提交的目标。恢复时不按文件名猜测废纸篓中的项目。
    struct Reversal {
        let source: URL
        fileprivate let sourceParent: Stamp
        fileprivate let version: Stamp
        fileprivate let target: (url: URL, parent: Stamp)? // nil：将生成的副本或空目录移入废纸篓
        fileprivate let fromTrash: Bool
        fileprivate let descendants: [String: Stamp]?

        var destination: URL? { target?.url }
    }

    /// Only a verified lack of a usable Trash can produce this result. Keep
    /// the exact file and parent across the asynchronous confirmation sheet.
    struct TrashCandidate: LocalizedError {
        let item: MediaItem
        fileprivate let parent: Stamp
        fileprivate let version: Stamp
        var errorDescription: String? { L("这个卷上没有可用的废纸篓") }
    }

    struct Outcome {
        var done: [URL] = []
        var reversals: [Reversal] = []
        var withoutTrash: [TrashCandidate] = []
        var failed: [String] = []
        var cancelled = false
        var requested = 0
        var partialChanges = false
        var affectedDirectories = Set<URL>()

        func summary(verb: String) -> String {
            let progress = L("完成 %@/%@ 项", String(done.count), String(requested))
            if cancelled {
                let partial = partialChanges ? L("，部分内容已处理") : ""
                let failures = failed.isEmpty ? "" : L("，%@ 项失败", String(failed.count))
                return L("已取消%@（%@%@%@）", verb, progress, partial, failures)
            }
            if let first = failed.first {
                let partial = partialChanges ? L("，部分内容已处理") : ""
                return L("%@%@%@，%@ 项失败：%@", verb, progress, partial, String(failed.count), first)
            }
            return L("已%@ %@ 项", verb, String(done.count))
        }
    }

    enum Job {
        case transfer(destination: URL, move: Bool)
        case trash
        case delete(afterTrashFailure: [TrashCandidate]?)
        case reverse([Reversal])
    }

    static let shared = FileOperations()
    typealias TrashLookup = (URL) throws -> URL?
    private let testTrash: TrashLookup?

    init(trashDirectory: URL? = nil) {
        testTrash = trashDirectory.map { directory in { _ in directory } }
    }

    init(trashLookup: @escaping TrashLookup) { testTrash = trashLookup }

    func reverse(_ changes: [Reversal], progress: @escaping (String) -> Void,
                 completion: @escaping (Outcome) -> Void) {
        let reversed = Array(changes.reversed())
        run(.reverse(reversed), urls: reversed.map(\.source), progress: progress, completion: completion)
    }

    private let queue = DispatchQueue(label: "PhotoBrowser.file-operations", qos: .userInitiated)
    private let lock = NSLock()
    private let pendingWrites = DispatchGroup()
    private var running = false
    private var cancelled = false

    /// 退出时需等所有写操作完成，包括不支持中途取消的改名和新建文件夹。
    var hasPendingWrites: Bool { pendingWrites.wait(timeout: .now()) == .timedOut }

    func notifyWhenIdle(_ callback: @escaping () -> Void) {
        pendingWrites.notify(queue: .main, execute: callback)
    }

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

    /// SSH jobs use separate file primitives, with the same progress,
    /// cancellation and termination lifetime as mounted file operations.
    func runSSH<T>(_ operation: @escaping (@escaping () -> Bool) -> T,
                   completion: @escaping (T) -> Void) -> Bool {
        lock.lock()
        guard !running, !hasPendingWrites else { lock.unlock(); return false }
        pendingWrites.enter()
        running = true
        cancelled = false
        lock.unlock()
        queue.async {
            let result = operation { !self.isCancelled }
            DispatchQueue.main.async {
                defer { self.pendingWrites.leave() }
                self.lock.withLock { self.running = false }
                completion(result)
            }
        }
        return true
    }

    func fulfillPromise(_ operation: () throws -> Void) rethrows {
        pendingWrites.enter()
        defer { pendingWrites.leave() }
        try queue.sync(execute: operation)
    }

    /// 单次改名和新建目录与移动、删除共用串行队列，避免主线程等待 SMB。
    func performEdit<T>(_ operation: @escaping () throws -> T, completion: @escaping (Result<T, Error>) -> Void) {
        pendingWrites.enter()
        queue.async {
            let result = Result { try operation() }
            DispatchQueue.main.async {
                defer { self.pendingWrites.leave() }
                completion(result)
            }
        }
    }

    /// 一批文件操作。`progress` 与 `completion` 都在主线程回调。
    func run(_ job: Job, urls: [URL], expectedItems: [MediaItem] = [], expectedDestination: MediaItem? = nil,
             progress: @escaping (String) -> Void,
             completion: @escaping (Outcome) -> Void) {
        guard !urls.isEmpty else { completion(Outcome()); return }
        let destIsFile: Bool
        if case .transfer(let destination, _) = job { destIsFile = destination.isFileURL }
        else { destIsFile = true }
        guard destIsFile, urls.allSatisfy(\.isFileURL), expectedItems.allSatisfy({ $0.url.isFileURL }),
              expectedDestination?.url.isFileURL != false else {
            completion(Outcome(failed: [SSHLibraryError.readOnly.localizedDescription], requested: urls.count))
            return
        }
        lock.lock()
        guard !running else {
            lock.unlock()
            completion(Outcome(failed: [L("已有文件任务在进行")], requested: urls.count))
            return
        }
        pendingWrites.enter()
        running = true; cancelled = false; lock.unlock()
        queue.async {
            var outcome = Outcome(requested: urls.count)
            let shouldCancel = { self.isCancelled }
            let targetFolder = TransferTarget(expected: expectedDestination)
            // 同一批同时包含父文件夹与其子项时，先拒绝整批，不能移完父目录再操作旧路径。
            let originals = Dictionary(expectedItems.map { ($0.url.standardizedFileURL.path, $0) },
                                       uniquingKeysWith: { first, _ in first })
            do {
                try Self.validateBatch(urls)
            } catch {
                outcome.failed.append(error.localizedDescription)
                self.complete(outcome, completion)
                return
            }
            // 状态栏不需要每个字节都刷一次：同一批里最多每 0.1 秒报一条。
            var lastReport = CFAbsoluteTimeGetCurrent() - 1
            func report(_ text: @autoclosure () -> String, force: Bool = false) {
                let now = CFAbsoluteTimeGetCurrent()
                guard force || now - lastReport > 0.1 else { return }
                lastReport = now
                let message = text()
                DispatchQueue.main.async { progress(message) }
            }
            for (offset, url) in urls.enumerated() {
                if self.isCancelled { outcome.cancelled = true; break }
                let step = "\(offset + 1)/\(urls.count)"
                let name = url.lastPathComponent
                var removedPart = false
                let expected = originals[url.standardizedFileURL.path]
                do {
                    switch job {
                    case .transfer(let destination, let move):
                        func progressText(_ file: String, suffix: String = "") -> String {
                            move ? L("正在移动 %@：%@%@", step, file, suffix)
                                 : L("正在拷贝 %@：%@%@", step, file, suffix)
                        }
                        report(progressText(name))
                        _ = try Self.transfer(url, to: destination, move: move, expected: expected,
                                              targetFolder: targetFolder, cancelled: shouldCancel,
                                              onSourceRemoval: { removedPart = true },
                                              onCommit: { outcome.reversals.append($0) }) { child, done, total in
                            if move, done == total, total > 0 {
                                report(L("正在校验副本 %@：%@", step, child), force: total >= 64 * 1024 * 1024)
                                return
                            }
                            let percent = total > 0 ? " (\(Int(Double(done) / Double(total) * 100))%)" : ""
                            report(progressText(child, suffix: percent))
                        }
                    case .trash:
                        report(L("正在移到废纸篓 %@：%@", step, name))
                        let inverse = try Self.trash(url, expected: expected, lookup: self.testTrash,
                                                     cancelled: shouldCancel)
                        outcome.reversals.append(inverse)
                    case .reverse(let changes):
                        guard changes.indices.contains(offset), changes[offset].source == url else {
                            throw Self.failure(L("无法安全撤销此操作"))
                        }
                        report("\(step)  \(name)")
                        let inverse = try self.reverseItem(changes[offset], cancelled: shouldCancel,
                                                           onSourceRemoval: { removedPart = true })
                        outcome.reversals.append(inverse)
                    case .delete(let confirmed):
                        report(L("正在删除 %@：%@", step, name))
                        if let confirmed {
                            guard confirmed.indices.contains(offset), confirmed[offset].item == expected else {
                                throw Self.failure(L("文件路径无效，未执行操作"))
                            }
                        }
                        try Self.remove(url, expected: expected, confirmation: confirmed?[offset],
                                        cancelled: shouldCancel, onRemoval: { removedPart = true }) { child in
                            report(L("正在删除 %@：%@", step, child))
                        }
                    }
                    outcome.done.append(url)
                } catch is CancellationError {
                    outcome.cancelled = true
                    if removedPart { outcome.partialChanges = true }
                    break
                } catch {
                    if removedPart { outcome.partialChanges = true }
                    if case .trash = job, let candidate = error as? TrashCandidate {
                        outcome.withoutTrash.append(candidate)
                    }
                    outcome.failed.append("\(name)：\(error.localizedDescription)")
                }
            }
            // 切换目录也不能让刚移动的照片重新出现在原文件夹的保鲜清单里。
            var affected = Set<URL>()
            switch job {
            case .transfer(let directory, let move):
                affected.insert(directory)
                if move { affected.formUnion(urls.map { $0.deletingLastPathComponent() }) }
            case .trash, .delete:
                affected.formUnion(urls.map { $0.deletingLastPathComponent() })
            case .reverse(let changes):
                for change in changes {
                    affected.insert(change.source.deletingLastPathComponent())
                    if let target = change.destination { affected.insert(target.deletingLastPathComponent()) }
                }
            }
            if !outcome.done.isEmpty || outcome.partialChanges || !outcome.reversals.isEmpty {
                outcome.affectedDirectories = Set(affected.map(\.standardizedFileURL))
            }
            for folder in affected { DirectoryIndexCache.shared.invalidateDirectory(folder) }
            self.complete(outcome, completion)
        }
    }

    private func complete(_ outcome: Outcome, _ completion: @escaping (Outcome) -> Void) {
        DispatchQueue.main.async {
            defer { self.pendingWrites.leave() }
            var result = outcome
            self.lock.lock()
            if self.cancelled, !result.withoutTrash.isEmpty { result.cancelled = true }
            self.running = false
            self.lock.unlock()
            completion(result)
        }
    }

    static func validateBatch(_ urls: [URL]) throws {
        var paths = [String]()
        paths.reserveCapacity(urls.count)
        for url in urls {
            guard url.isFileURL, !url.path.contains("\0"), !["", "/", ".", ".."].contains(url.lastPathComponent),
                  url.standardizedFileURL.path != "/" else { throw failure(L("文件路径无效，未执行操作")) }
            paths.append(url.standardizedFileURL.path + "/")
        }
        let ordered = paths.sorted()
        guard !zip(ordered, ordered.dropFirst()).contains(where: { $1.hasPrefix($0) }) else {
            throw failure(L("选择中包含重复项目或文件夹内的子项，请重新选择"))
        }
    }

    // MARK: - 单项操作

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "PhotoBrowser.FileOperations", code: 2, userInfo: [NSLocalizedDescriptionKey: message])
    }

    private static func posixError(_ code: Int32, at url: URL) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSFilePathErrorKey: url.path])
    }

    private static func checkpoint(_ cancelled: () -> Bool) throws {
        if cancelled() { throw CancellationError() }
    }

    /// A missing filesystem identity cannot prove that two paths are the
    /// same object. In particular, never unlink a replacement on that basis.
    static func sameObject(_ a: stat, _ b: stat) -> Bool {
        a.st_ino != 0 && a.st_ino == b.st_ino && a.st_dev == b.st_dev &&
            (a.st_mode & S_IFMT) == (b.st_mode & S_IFMT)
    }

    /// lstat 不跟随符号链接，也不会复用 URL 曾经缓存的文件属性。
    fileprivate struct Stamp {
        let info: stat

        init(_ url: URL, in parent: Directory? = nil) throws {
            guard url.isFileURL else { throw SSHLibraryError.readOnly }
            var value = stat()
            let status: Int32
            if let parent {
                status = fstatat(parent.fd, url.lastPathComponent, &value, AT_SYMLINK_NOFOLLOW)
            } else {
                status = lstat(url.path, &value)
            }
            guard status == 0 else { throw posixError(errno, at: url) }
            info = value
        }

        init(_ handle: FileHandle, at url: URL) throws {
            var value = stat()
            guard fstat(handle.fileDescriptor, &value) == 0 else { throw posixError(errno, at: url) }
            info = value
        }

        var type: mode_t { info.st_mode & mode_t(S_IFMT) }
        var isDirectory: Bool { type == mode_t(S_IFDIR) }

        func sameObject(as other: Stamp) -> Bool {
            FileOperations.sameObject(info, other.info)
        }

        func sameCreation(as other: Stamp) -> Bool {
            sameObject(as: other) &&
                info.st_birthtimespec.tv_sec == other.info.st_birthtimespec.tv_sec &&
                info.st_birthtimespec.tv_nsec == other.info.st_birthtimespec.tv_nsec
        }

        func matchesHistory(_ other: Stamp, parent: Bool = false) -> Bool {
            guard sameCreation(as: other) else { return false }
            return parent || (info.st_size == other.info.st_size &&
                info.st_mtimespec.tv_sec == other.info.st_mtimespec.tv_sec &&
                info.st_mtimespec.tv_nsec == other.info.st_mtimespec.tv_nsec)
        }

        /// 确认弹窗和剪贴板传递的是用户看到的版本，不能只比较路径。
        func checkSelection(_ item: MediaItem?, at url: URL) throws {
            guard let item else { return }
            func matches(_ time: timespec, _ expected: Date) -> Bool {
                guard time.tv_sec != 0, expected.timeIntervalSince1970 > 0 else { return true }
                let value = Double(time.tv_sec) + Double(time.tv_nsec) / 1_000_000_000
                return abs(value - expected.timeIntervalSince1970) < 0.000001
            }
            guard item.url.isFileURL, url.isFileURL, item.url.standardizedFileURL.path == url.standardizedFileURL.path,
                  item.isDirectory == isDirectory,
                  item.fileID == 0 || item.fileID == info.st_ino,
                  isDirectory || type == mode_t(S_IFLNK) || item.size == info.st_size,
                  matches(info.st_mtimespec, item.modified), matches(info.st_birthtimespec, item.created)
            else { throw failure(L("「%@」已变化，请重新读取文件夹后再操作", item.name)) }
        }

        func check(_ url: URL, in parent: Directory? = nil, identityOnly: Bool = false) throws {
            let now = try Stamp(url, in: parent)
            guard sameObject(as: now), identityOnly || (
                info.st_size == now.info.st_size
                && info.st_mtimespec.tv_sec == now.info.st_mtimespec.tv_sec
                && info.st_mtimespec.tv_nsec == now.info.st_mtimespec.tv_nsec
            ) else { throw failure(L("「%@」在操作期间发生变化，已停止处理", url.lastPathComponent)) }
        }
    }

    /// SMB 可能允许独占创建，却无法排他改名。写入前按打开的目录判断，
    /// 避免传完整个文件才发现无法提交，或改用可能覆盖他人文件的普通改名。
    enum CopyPublication {
        case staged, exclusiveCreate

        private struct VolumeFeatures {
            var length: UInt32 = 0
            var fields = vol_capabilities_attr_t()
        }

        static func forDirectory(_ fd: Int32) -> Self {
            var fs = statfs()
            guard fstatfs(fd, &fs) == 0,
                  withUnsafeBytes(of: fs.f_fstypename, { $0.starts(with: "smbfs\0".utf8) })
            else { return .staged }

            var request = attrlist()
            request.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
            request.volattr = ATTR_VOL_INFO | UInt32(ATTR_VOL_CAPABILITIES)
            var features = VolumeFeatures()
            let size = MemoryLayout<VolumeFeatures>.size
            guard fgetattrlist(fd, &request, &features, size, 0) == 0,
                  features.length == size else { return .staged }
            // VOL_CAPABILITIES_INTERFACES 是第二组。部分 SMB 挂载没有设置 valid 位。
            let bit = UInt32(VOL_CAP_INT_RENAME_EXCL)
            let supported = features.fields.valid.1 & features.fields.capabilities.1 & bit
            return supported == 0 ? .exclusiveCreate : .staged
        }
    }

    /// 持有真实目录，不沿着操作途中被替换的路径继续写入或删除。
    fileprivate final class Directory {
        let url: URL
        let handle: FileHandle
        let stamp: Stamp
        var fd: Int32 { handle.fileDescriptor }
        lazy var copyPublication = CopyPublication.forDirectory(fd)

        init(_ url: URL, in parent: Directory? = nil, searchOnly: Bool = false) throws {
            guard url.isFileURL else { throw SSHLibraryError.readOnly }
            let flags = (searchOnly ? O_SEARCH : O_RDONLY) | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
            let descriptor = parent.map { Darwin.openat($0.fd, url.lastPathComponent, flags) }
                ?? Darwin.open(url.path, flags)
            guard descriptor >= 0 else { throw posixError(errno, at: url) }
            self.url = url
            handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            stamp = try Stamp(handle, at: url)
        }

        func checkLocation() throws { try stamp.check(url, identityOnly: true) }

        /// 只在移动提交前同步目录记录。部分网络卷不支持 fsync 目录，文件本身仍须同步成功。
        func synchronize() throws {
            guard fsync(fd) == 0 || errno == EINVAL || errno == ENOTSUP else { throw posixError(errno, at: url) }
        }
    }

    /// 文件名只是建议值，防覆盖依靠文件系统的排他改名；目标名被抢占时绝不覆盖。
    private static func renameExclusive(_ source: URL, in from: Directory, original: Stamp,
                                        to target: URL, in destination: Directory) throws {
        try original.check(source, in: from)
        guard renameatx_np(from.fd, source.lastPathComponent, destination.fd, target.lastPathComponent,
                           UInt32(RENAME_EXCL)) == 0 else {
            let code = errno
            if code == EEXIST { throw failure(L("「%@」已存在，未覆盖原文件", target.lastPathComponent)) }
            if code == ENOTSUP { throw failure(L("此位置不支持安全改名，已保留原件")) }
            throw posixError(code, at: target)
        }
    }

    @discardableResult
    static func rename(_ item: MediaItem, to target: URL) throws -> Reversal {
        let source = item.url
        guard source.isFileURL, target.isFileURL else { throw SSHLibraryError.readOnly }
        guard source.deletingLastPathComponent().standardizedFileURL.path ==
              target.deletingLastPathComponent().standardizedFileURL.path else { throw failure(L("只能在原文件夹内改名")) }
        let parent = try Directory(source.deletingLastPathComponent())
        let stamp = try Stamp(source, in: parent)
        try stamp.checkSelection(item, at: source)
        try validateRemoval(source, stamp: stamp, parent: parent)
        try renameExclusive(source, in: parent, original: stamp, to: target, in: parent)
        return Reversal(source: target, sourceParent: parent.stamp, version: stamp,
                        target: (source, parent.stamp), fromTrash: false, descendants: nil)
    }

    static func createFolder(named name: String, in directory: URL) throws -> Reversal {
        let parent = try Directory(directory)
        let target = try uniqueURL(for: name, in: parent, isDirectory: true)
        try parent.checkLocation()
        guard mkdirat(parent.fd, target.lastPathComponent, 0o777) == 0 else { throw posixError(errno, at: target) }
        let created = try Stamp(target, in: parent)
        guard created.isDirectory else { throw failure(L("文件夹已变化，无法撤销或重做")) }
        return Reversal(source: target, sourceParent: parent.stamp, version: created,
                        target: nil, fromTrash: false, descendants: [:])
    }

    /// 清单记录每一项的身份。删除源文件时绝不重新枚举目录，防止一并删掉后来写入的照片。
    private struct CopiedItem {
        let source: URL
        let original: Stamp
        let destination: URL
        let copy: Stamp

        func verify() throws {
            try original.check(source)
            try copy.check(destination, identityOnly: copy.isDirectory)
        }
    }

    /// 在后台拦截路径别名、符号链接以及大小写写法不同的同一目录。
    private static func validateDestination(_ directory: URL, for source: URL, stamp: Stamp) throws {
        guard source.isFileURL, directory.isFileURL, source.path != "/" else { throw failure(L("无效的文件路径")) }
        guard stamp.isDirectory else { return }
        var parent = directory.resolvingSymlinksInPath().standardizedFileURL
        while true {
            if stamp.sameObject(as: try Stamp(parent)) {
                throw failure(L("不能将文件夹放入它自身或它的子文件夹"))
            }
            if parent.path == "/" { break }
            parent.deleteLastPathComponent()
        }
    }

    /// 挂载点可能作为 /Volumes 下的普通文件夹出现在列表中，不能递归移走卷上的内容。
    private static func validateRemoval(_ url: URL, stamp: Stamp, parent: Directory) throws {
        guard url.isFileURL, url.standardizedFileURL.path != "/" else { throw failure(L("不能移走或删除挂载卷")) }
        guard stamp.isDirectory else { return }
        guard stamp.info.st_dev == parent.stamp.info.st_dev else { throw failure(L("不能移走或删除挂载卷")) }
    }

    /// 一批只打开一次目标目录。首次用拖放时的版本核对，后续只核对位置，
    /// 因为本批第一张照片写入后目录修改时间已经变化。
    final class TransferTarget {
        private let expected: MediaItem?
        private var resolved: Result<Directory, Error>?

        init(expected: MediaItem? = nil) { self.expected = expected }

        fileprivate func open(_ url: URL) throws -> Directory {
            if let resolved {
                let directory = try resolved.get()
                guard directory.url == url else { throw FileOperations.failure(L("无效的文件路径")) }
                try directory.checkLocation()
                return directory
            }
            let result = Result {
                let directory = try Directory(url)
                try directory.stamp.checkSelection(expected, at: url)
                return directory
            }
            resolved = result
            return try result.get()
        }
    }

    @discardableResult
    static func transfer(_ url: URL, to directory: URL, move: Bool, expected: MediaItem? = nil,
                         targetFolder: TransferTarget = TransferTarget(),
                         cancelled: () -> Bool = { false }, onSourceRemoval: () -> Void = {},
                         onCommit: (Reversal) -> Void = { _ in },
                         progress: (String, Int64, Int64) -> Void) throws -> URL {
        try checkpoint(cancelled)
        guard url.isFileURL, directory.isFileURL else { throw failure(L("无效的文件路径")) }
        let parent = try Directory(url.deletingLastPathComponent(), searchOnly: true)
        let source = try Stamp(url, in: parent)
        try source.checkSelection(expected, at: url)
        try validateDestination(directory, for: url, stamp: source)
        let destination = try targetFolder.open(directory)
        let target = try uniqueURL(for: url.lastPathComponent, in: destination,
                                   isDirectory: source.isDirectory, cancelled: cancelled)
        if move, source.info.st_dev == destination.stamp.info.st_dev {
            try validateRemoval(url, stamp: source, parent: parent)
            guard !parent.stamp.sameObject(as: destination.stamp) else { throw failure(L("项目已在该文件夹中")) }
            try checkpoint(cancelled)
            try destination.checkLocation()
            try parent.checkLocation()
            try renameExclusive(url, in: parent, original: source, to: target, in: destination)
            onCommit(Reversal(source: target, sourceParent: destination.stamp, version: source,
                              target: (url, parent.stamp), fromTrash: false, descendants: nil))
        } else {
            let copies = try copyTree(url, to: target, original: source, destination: destination, removeSource: move,
                                      cancelled: cancelled, onSourceRemoval: onSourceRemoval, progress: progress)
            onCommit(copyReversal(copies, target: target, in: destination, restore: move ? (url, parent.stamp) : nil))
        }
        return target
    }

    private static func copyReversal(_ copies: [CopiedItem], target: URL, in directory: Directory,
                                     restore: (URL, Stamp)?) -> Reversal {
        var descendants: [String: Stamp] = [:]
        let prefix = target.path.count + 1
        for entry in copies.dropFirst() {
            descendants[String(entry.destination.path.dropFirst(prefix))] = entry.copy
        }
        return Reversal(source: target, sourceParent: directory.stamp, version: copies[0].copy,
                        target: restore, fromTrash: false, descendants: descendants)
    }

    /// 跨卷移动先完整复制并核对整批，再逐项核对并删除。取消或失败后已经移动的内容留在目标。
    static func copyTree(_ source: URL, to target: URL, removeSource: Bool, publication: CopyPublication? = nil,
                         cancelled: () -> Bool = { false }, onSourceRemoval: () -> Void = {},
                         progress: (String, Int64, Int64) -> Void) throws {
        let root = try Stamp(source)
        let directory = target.deletingLastPathComponent()
        try validateDestination(directory, for: source, stamp: root)
        let destination = try Directory(directory)
        if let publication { destination.copyPublication = publication }
        _ = try copyTree(source, to: target, original: root, destination: destination,
                         removeSource: removeSource, cancelled: cancelled, onSourceRemoval: onSourceRemoval,
                         progress: progress)
    }

    private static func copyTree(_ source: URL, to target: URL, original root: Stamp, destination: Directory,
                                 removeSource: Bool, cancelled: () -> Bool, onSourceRemoval: () -> Void,
                                 progress: (String, Int64, Int64) -> Void) throws -> [CopiedItem] {
        if removeSource {
            try validateRemoval(source, stamp: root, parent: Directory(source.deletingLastPathComponent()))
        }
        var copies: [CopiedItem] = []
        var removingSources = false
        do {
            try copyEntry(source, to: target, original: root, destination: destination, copies: &copies,
                          moving: removeSource, cancelled: cancelled, progress: progress)
            try checkpoint(cancelled)
            try destination.checkLocation()
            guard removeSource else { return copies }
            try destination.synchronize()
            for item in copies {
                try checkpoint(cancelled)
                try item.verify()
            }
            var lastParent: Directory?
            for item in copies.reversed() {
                try checkpoint(cancelled)
                let directory = item.source.deletingLastPathComponent()
                let parent: Directory
                if let lastParent, lastParent.url == directory {
                    parent = lastParent
                } else {
                    parent = try Directory(directory)
                    lastParent = parent
                }
                try item.copy.check(item.destination, identityOnly: item.copy.isDirectory)
                // 即使第一次删除返回错误，也可能已经在服务端完成，不能再回滚目标位置。
                try unlinkEntry(item.source, in: parent, original: item.original, cancelled: cancelled,
                                beforeUnlink: { removingSources = true })
                onSourceRemoval()
            }
            return copies
        } catch {
            if !removingSources {
                // 回滚不再次遍历目录；替换了的文件和新增内容一律保留。
                for item in copies.reversed() {
                    guard let parent = try? Directory(item.destination.deletingLastPathComponent()) else { continue }
                    try? unlinkEntry(item.destination, in: parent, original: item.copy, cancelled: { false })
                }
            } else if !(error is CancellationError) {
                throw failure(L("副本已保留在目标位置，部分原件未移除。%@", error.localizedDescription))
            }
            throw error
        }
    }

    private static func copyEntry(_ source: URL, to target: URL, original: Stamp, destination: Directory,
                                  copies: inout [CopiedItem], moving: Bool, cancelled: () -> Bool,
                                  progress: (String, Int64, Int64) -> Void) throws {
        try checkpoint(cancelled)
        let manager = FileManager.default
        if original.isDirectory {
            let children = try manager.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)
            try original.check(source)
            try checkpoint(cancelled)
            guard mkdirat(destination.fd, target.lastPathComponent, original.info.st_mode & 0o777 | 0o700) == 0 else { throw posixError(errno, at: target) }
            let created = try Directory(target, in: destination)
            let rootIndex = copies.count
            copies.append(CopiedItem(source: source, original: original, destination: target, copy: created.stamp))
            for child in children {
                try checkpoint(cancelled)
                let stamp = try Stamp(child)
                guard stamp.info.st_dev == original.info.st_dev else { throw failure(L("无法跨越子目录中的其它挂载卷")) }
                let next = target.appendingPathComponent(child.lastPathComponent, isDirectory: stamp.isDirectory)
                try copyEntry(child, to: next, original: stamp, destination: created, copies: &copies,
                              moving: moving, cancelled: cancelled, progress: progress)
            }
            try created.checkLocation()
            // Never grant group or world access absent on the source. Only grant
            // temporary owner access while populating a read-only directory.
            let permissions = created.stamp.info.st_mode & original.info.st_mode & 0o777
            if permissions != created.stamp.info.st_mode & 0o777, fchmod(created.fd, permissions) != 0 {
                throw posixError(errno, at: target)
            }
            restoreTimestamp(original, on: created.fd)
            copies[rootIndex] = CopiedItem(source: source, original: original, destination: target,
                                           copy: try Stamp(created.handle, at: target))
            if moving { try created.synchronize() }
        } else if original.type == mode_t(S_IFLNK) {
            let path = try manager.destinationOfSymbolicLink(atPath: source.path)
            guard symlinkat(path, destination.fd, target.lastPathComponent) == 0 else { throw posixError(errno, at: target) }
            copies.append(CopiedItem(source: source, original: original, destination: target, copy: try Stamp(target, in: destination)))
        } else {
            guard original.type == mode_t(S_IFREG) else { throw failure(L("无法拷贝特殊文件")) }
            progress(source.lastPathComponent, 0, original.info.st_size)
            let copy = try copyFile(source, to: target, in: destination, original: original,
                                    moving: moving, cancelled: cancelled) { done in
                progress(source.lastPathComponent, done, original.info.st_size)
            }
            copies.append(CopiedItem(source: source, original: original, destination: target, copy: copy))
        }
        try checkpoint(cancelled)
        try original.check(source)
    }

    private static func restoreTimestamp(_ original: Stamp, on fd: Int32) {
        // 时间戳写不进去仍允许复制，绝不在关闭句柄后按路径修改可能已被替换的目标。
        let times = [original.info.st_atimespec, original.info.st_mtimespec]
        _ = times.withUnsafeBufferPointer { futimens(fd, $0.baseAddress) }
    }

    /// SMB 关闭写句柄时可能把修改时间改回写入时间，即使之前已经同步过。
    /// 用固定目录重新打开只读句柄，核对身份和长度后才设置时间，不再写入内容。
    private static func finishSMBCopy(_ target: URL, in destination: Directory,
                                      written: Stamp, original: Stamp) throws -> Stamp {
        let fd = Darwin.openat(destination.fd, target.lastPathComponent,
                               O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            let code = errno
            // 只允许投递的目录可能不准重新打开。保留原来的尽力恢复时间策略。
            guard code == EACCES || code == EPERM else { throw posixError(code, at: target) }
            return written
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        let current = try Stamp(handle, at: target)
        guard written.sameCreation(as: current), written.info.st_size == current.info.st_size
        else { throw failure(L("目标文件校验失败")) }
        restoreTimestamp(original, on: fd)
        return try Stamp(handle, at: target)
    }

    private static let transferChunkSize = 4 * 1024 * 1024

    /// 比对已同步并关闭的临时副本。固定目标目录并重新核对打开的对象，
    /// 不通过路径追随符号链接，也不把整段视频读入内存。
    private static func verifyStage(_ stage: URL, in destination: Directory, completed: Stamp,
                                    digest: SHA256.Digest, cancelled: () -> Bool) throws {
        let descriptor = Darwin.openat(destination.fd, stage.lastPathComponent,
                                       O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw posixError(errno, at: stage) }
        let reader = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? reader.close() }
        guard completed.sameObject(as: try Stamp(reader, at: stage)) else {
            throw failure(L("目标文件校验失败"))
        }
        var hash = SHA256()
        var remaining = completed.info.st_size
        while remaining > 0 {
            try checkpoint(cancelled)
            guard let data = try reader.read(upToCount: min(Int(remaining), transferChunkSize)), !data.isEmpty
            else { throw failure(L("目标文件校验失败")) }
            hash.update(data: data)
            remaining -= Int64(data.count)
        }
        try checkpoint(cancelled)
        guard hash.finalize() == digest else { throw failure(L("目标文件校验失败")) }
    }

    /// 移动必须先隐藏写入并回读校验。普通拷贝遇到不提供排他改名的 SMB
    /// 才直接独占创建最终名称，写入期间其他客户端可能看到尚未完成的副本。
    private static func copyFile(_ source: URL, to target: URL, in destination: Directory, original: Stamp,
                                 moving: Bool, cancelled: () -> Bool, progress: (Int64) -> Void) throws -> Stamp {
        try checkpoint(cancelled)
        // 初次核对之后源路径仍可能被替换成命名管道，不能卡住写入队列和退出流程。
        let sourceFD = Darwin.open(source.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard sourceFD >= 0 else { throw posixError(errno, at: source) }
        let input = FileHandle(fileDescriptor: sourceFD, closeOnDealloc: true)
        defer { try? input.close() }
        guard original.sameObject(as: try Stamp(input, at: source)) else { throw failure(L("源文件已经变化")) }
        let direct = !moving && destination.copyPublication == .exclusiveCreate
        let stage = direct ? target :
            destination.url.appendingPathComponent(".rawglance-\(UUID()).part", isDirectory: false)
        try checkpoint(cancelled)
        let flags = O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC
        let descriptor = Darwin.openat(destination.fd, stage.lastPathComponent, flags, original.info.st_mode & 0o777)
        guard descriptor >= 0 else {
            let code = errno
            if direct && code == EEXIST { throw failure(L("「%@」已存在，未覆盖原文件", target.lastPathComponent)) }
            throw posixError(code, at: target)
        }
        let output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        let created = try Stamp(output, at: stage)
        var closedVersion: Stamp?
        do {
            var written: Int64 = 0
            var hash = moving ? SHA256() : nil
            while true {
                try checkpoint(cancelled)
                guard let chunk = try input.read(upToCount: transferChunkSize), !chunk.isEmpty else { break }
                try checkpoint(cancelled)
                hash?.update(data: chunk)
                try output.write(contentsOf: chunk)
                written += Int64(chunk.count)
                progress(written)
            }
            guard written == original.info.st_size else { throw failure(L("文件大小已改变，拷贝未完成")) }
            try checkpoint(cancelled)
            // A Finder tag or a resource fork can carry data that is not in the
            // main byte stream. Copy it on the open handles before committing.
            let attributeBytes = flistxattr(sourceFD, nil, 0, 0)
            if attributeBytes < 0, errno != ENOTSUP { throw posixError(errno, at: source) }
            if attributeBytes > 0,
               fcopyfile(sourceFD, descriptor, nil, copyfile_flags_t(COPYFILE_XATTR)) != 0 {
                throw posixError(errno, at: target)
            }
            try checkpoint(cancelled)
            if !direct { restoreTimestamp(original, on: descriptor) }
            try output.synchronize()
            var completed = try Stamp(output, at: stage)
            closedVersion = completed
            try output.close()
            guard completed.info.st_size == written else { throw failure(L("目标文件校验失败")) }
            if direct {
                completed = try finishSMBCopy(target, in: destination, written: completed, original: original)
                closedVersion = completed
            }
            try checkpoint(cancelled)
            if let hash {
                try verifyStage(stage, in: destination, completed: completed,
                                digest: hash.finalize(), cancelled: cancelled)
            }
            try original.check(source)
            if !direct {
                try renameExclusive(stage, in: destination, original: completed, to: target, in: destination)
            }
            let final = try Stamp(target, in: destination)
            guard created.sameObject(as: final), final.info.st_size == written,
                  !direct || completed.matchesHistory(final) else { throw failure(L("目标文件校验失败")) }
            return final
        } catch {
            // 最终名称在写入时可见。清理前按原句柄的最后版本重新核对，
            // 若路径已被替换，或断网后无法确认身份，绝不按名字删除。
            let lastVersion = closedVersion ?? (try? Stamp(output, at: stage))
            try? output.close()
            if let remaining = try? Stamp(stage, in: destination), created.sameObject(as: remaining),
               !direct || lastVersion?.matchesHistory(remaining) == true {
                _ = unlinkat(destination.fd, stage.lastPathComponent, 0)
            }
            throw error
        }
    }

    /// 删除时固定目录句柄并先记下子项身份。删除期间替换的同名文件必须留下。
    static func remove(_ url: URL, expected: MediaItem? = nil, confirmation: TrashCandidate? = nil,
                       cancelled: () -> Bool = { false },
                       onRemoval: () -> Void = {}, progress: (String) -> Void) throws {
        try checkpoint(cancelled)
        let parent = try Directory(url.deletingLastPathComponent())
        let stamp = try Stamp(url, in: parent)
        try stamp.checkSelection(expected, at: url)
        if let confirmation {
            guard confirmation.item == expected,
                  confirmation.parent.matchesHistory(parent.stamp, parent: true),
                  confirmation.version.matchesHistory(stamp) else {
                throw failure(L("「%@」已变化，请重新读取文件夹后再操作", url.lastPathComponent))
            }
        }
        try validateRemoval(url, stamp: stamp, parent: parent)
        try removeEntry(url, in: parent, original: stamp, cancelled: cancelled, onRemoval: onRemoval, progress: progress)
    }

    private static func removeEntry(_ url: URL, in parent: Directory, original: Stamp, cancelled: () -> Bool,
                                    onRemoval: () -> Void, progress: (String) -> Void) throws {
        try checkpoint(cancelled)
        if original.isDirectory {
            let folder = try Directory(url, in: parent)
            guard original.sameObject(as: folder.stamp) else { throw failure(L("文件夹已被替换，已停止删除")) }
            let children = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
            let pending = try children.map { child -> (URL, Stamp) in
                try checkpoint(cancelled)
                let stamp = try Stamp(child, in: folder)
                guard stamp.info.st_dev == original.info.st_dev else { throw failure(L("不能删除挂载卷")) }
                return (child, stamp)
            }
            try original.check(url)
            for (child, stamp) in pending {
                try removeEntry(child, in: folder, original: stamp, cancelled: cancelled, onRemoval: onRemoval, progress: progress)
            }
        }
        progress(url.lastPathComponent)
        try unlinkEntry(url, in: parent, original: original, cancelled: cancelled)
        onRemoval()
    }

    private static func unlinkEntry(_ url: URL, in parent: Directory, original: Stamp,
                                    cancelled: () -> Bool, beforeUnlink: () -> Void = {}) throws {
        try checkpoint(cancelled)
        try original.check(url, in: parent, identityOnly: original.isDirectory)
        beforeUnlink()
        let result = unlinkat(parent.fd, url.lastPathComponent, original.isDirectory ? AT_REMOVEDIR : 0)
        guard result == 0 else { throw posixError(errno, at: url) }
    }

    /// 放回与撤销移动必须使用当时的精确名称。原目录被替换或原名被占用时不猜测、不覆盖。
    private func reverseItem(_ change: Reversal, cancelled: () -> Bool,
                             onSourceRemoval: () -> Void) throws -> Reversal {
        let url = change.source
        let parent = try Directory(url.deletingLastPathComponent(), searchOnly: true)
        guard change.sourceParent.matchesHistory(parent.stamp, parent: true) else {
            throw Self.failure(L("文件夹已变化，无法撤销或重做"))
        }
        let current = try Stamp(url, in: parent)
        // Moving files in and undoing that move updates the directory's mtime.
        // An originally empty directory must still have its original identity
        // and pass the complete (including hidden files) emptiness check below.
        let checkEmpty = current.isDirectory && change.descendants?.isEmpty == true
        guard change.version.matchesHistory(current, parent: checkEmpty) else {
            throw Self.failure(L("文件已变化，无法撤销或重做"))
        }
        try Self.validateRemoval(url, stamp: current, parent: parent)
        if current.isDirectory, change.descendants != nil {
            try Self.checkCopiedTree(change, cancelled: cancelled)
        }
        try parent.checkLocation()
        try Self.checkpoint(cancelled)
        guard let target = change.target else {
            // 撤销拷贝只把未改动的副本放进废纸篓。没有废纸篓时不允许改成永久删除。
            return try Self.sendToTrash(url, in: parent, version: current, lookup: testTrash,
                                        descendants: change.descendants, reversing: true, cancelled: cancelled)
        }
        let folder = target.url.deletingLastPathComponent()
        let destination = try Directory(folder)
        guard target.parent.matchesHistory(destination.stamp, parent: true) else {
            throw Self.failure(L("文件夹已变化，无法撤销或重做"))
        }
        try Self.validateDestination(folder, for: url, stamp: current)
        try destination.checkLocation()
        var occupied = stat()
        if fstatat(destination.fd, target.url.lastPathComponent, &occupied, AT_SYMLINK_NOFOLLOW) == 0 {
            // On case-insensitive APFS the old spelling still resolves to our
            // renamed item. Only let this exact self-alias reach RENAME_EXCL.
            let name = url.lastPathComponent, previous = target.url.lastPathComponent
            guard !change.fromTrash, name != previous,
                  name.caseInsensitiveCompare(previous) == .orderedSame,
                  parent.stamp.sameCreation(as: destination.stamp),
                  Self.sameObject(current.info, occupied),
                  fpathconf(destination.fd, _PC_CASE_SENSITIVE) == 0 else {
                throw Self.failure(L("原位置已被占用，未覆盖任何文件"))
            }
        } else if errno != ENOENT {
            throw Self.posixError(errno, at: target.url)
        }
        try Self.checkpoint(cancelled)
        if current.info.st_dev == destination.stamp.info.st_dev {
            try Self.renameExclusive(url, in: parent, original: current, to: target.url, in: destination)
            return Reversal(source: target.url, sourceParent: destination.stamp, version: current,
                            target: change.fromTrash ? nil : (url, parent.stamp), fromTrash: false,
                            descendants: change.descendants)
        }
        guard !change.fromTrash else { throw Self.failure(L("无法安全撤销此操作")) }
        let copies = try Self.copyTree(url, to: target.url, original: current, destination: destination,
                                       removeSource: true, cancelled: cancelled, onSourceRemoval: onSourceRemoval,
                                       progress: { _, _, _ in })
        return Self.copyReversal(copies, target: target.url, in: destination, restore: (url, parent.stamp))
    }

    /// 仅检查根目录时间无法发现子文件被编辑。遇到新增、缺失或换过的内容整项保留。
    private static func checkCopiedTree(_ change: Reversal, cancelled: () -> Bool) throws {
        guard let descendants = change.descendants else { return }
        // 枚举返回的 URL 可能已把 /var 等前缀解析为真实路径。用每层名称拼出相对路径，
        // 不能按原始绝对路径的字符数去截新 URL。
        var folders = [(change.source, "")]
        var seen = 0
        while let (folder, prefix) = folders.popLast() {
            try checkpoint(cancelled)
            for child in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
                try checkpoint(cancelled)
                let key = prefix + child.lastPathComponent
                guard let expected = descendants[key],
                      expected.matchesHistory(try Stamp(child)) else {
                    throw failure(L("文件夹已变化，无法撤销或重做"))
                }
                if expected.isDirectory { folders.append((child, key + "/")) }
                seen += 1
            }
        }
        guard seen == descendants.count else { throw failure(L("文件夹已变化，无法撤销或重做")) }
    }

    /// 从源文件所在目录识别卷，绝不跟随符号链接把其它卷当作源卷。
    @discardableResult
    static func trash(_ url: URL, expected: MediaItem? = nil, trashDirectory: URL? = nil,
                      cancelled: () -> Bool = { false }) throws -> Reversal {
        try trash(url, expected: expected, lookup: trashDirectory.map { directory in { _ in directory } },
                  cancelled: cancelled)
    }

    private static func trash(_ url: URL, expected: MediaItem?, lookup: TrashLookup?,
                              cancelled: () -> Bool) throws -> Reversal {
        let parent = try Directory(url.deletingLastPathComponent())
        let stamp = try Stamp(url, in: parent)
        try stamp.checkSelection(expected, at: url)
        try validateRemoval(url, stamp: stamp, parent: parent)
        return try sendToTrash(url, in: parent, version: stamp, lookup: lookup, expected: expected,
                               descendants: nil, reversing: false, cancelled: cancelled)
    }

    private static func sendToTrash(_ url: URL, in parent: Directory, version stamp: Stamp,
                                    lookup: TrashLookup?, expected: MediaItem? = nil, descendants: [String: Stamp]?,
                                    reversing: Bool, cancelled: () -> Bool) throws -> Reversal {
        let trash: Directory?
        if let lookup {
            trash = try lookup(url).map { try Directory($0, searchOnly: true) }
        } else {
            trash = try openTrash(for: url)
        }
        guard let destination = trash else {
            try checkpoint(cancelled)
            if reversing { throw failure(L("没有可用的废纸篓，未移除副本")) }
            guard let expected else { throw failure(L("这个卷上没有可用的废纸篓")) }
            try parent.checkLocation()
            let current = try Stamp(url, in: parent)
            guard stamp.matchesHistory(current) else {
                throw failure(L("「%@」已变化，请重新读取文件夹后再操作", expected.name))
            }
            guard faccessat(parent.fd, ".", W_OK | X_OK, 0) == 0 else { throw posixError(errno, at: parent.url) }
            guard current.info.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND) == 0 else {
                throw posixError(EPERM, at: url)
            }
            throw TrashCandidate(item: expected, parent: parent.stamp, version: stamp)
        }
        guard destination.stamp.info.st_dev == stamp.info.st_dev,
              !parent.stamp.sameObject(as: destination.stamp) else { throw failure(L("废纸篓位置不可用")) }
        let target = try uniqueURL(for: url.lastPathComponent, in: destination,
                                   isDirectory: stamp.isDirectory, cancelled: cancelled)
        try checkpoint(cancelled)
        try parent.checkLocation()
        try destination.checkLocation()
        try renameExclusive(url, in: parent, original: stamp, to: target, in: destination)
        return Reversal(source: target, sourceParent: destination.stamp, version: stamp,
                        target: (url, parent.stamp), fromTrash: true, descendants: descendants)
    }

    static func trashDirectory(for url: URL) -> URL? { try? openTrash(for: url)?.url }

    /// Keep the verified handle through the exclusive rename. A path lookup after
    /// checking .Trashes would be able to land in a different user's directory.
    static func isPrivateTrash(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFDIR && info.st_uid == geteuid() && info.st_mode & 0o077 == 0
    }

    private static func openTrash(for url: URL) throws -> Directory? {
        guard url.isFileURL else { throw SSHLibraryError.readOnly }
        func privateTrash(_ directory: Directory) throws -> Directory? {
            let info = directory.stamp.info
            guard faccessat(directory.fd, ".", W_OK | X_OK, 0) == 0 else {
                throw posixError(errno, at: directory.url)
            }
            // Some writable shares cannot provide a private per-user directory.
            return isPrivateTrash(info) ? directory : nil
        }
        func openOrCreate(_ folder: URL, in parent: Directory, mode: mode_t) throws -> Directory? {
            if mkdirat(parent.fd, folder.lastPathComponent, mode) != 0 {
                let code = errno
                if code == ENOTSUP || code == EOPNOTSUPP || code == ENOSYS { return nil }
                guard code == EEXIST else { throw posixError(code, at: folder) }
            }
            let directory = try Directory(folder, in: parent, searchOnly: true)
            guard directory.stamp.info.st_dev == parent.stamp.info.st_dev else {
                throw failure(L("废纸篓位置不可用"))
            }
            return directory
        }
        let parent = url.deletingLastPathComponent()
        guard let root = try parent.resourceValues(forKeys: [.volumeURLKey]).volume else {
            throw failure(L("废纸篓位置不可用"))
        }
        if root.path == "/" {
            let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash", isDirectory: true)
            do { return try privateTrash(Directory(folder, searchOnly: true)) }
            catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
                return nil
            }
        }
        let shared = root.appendingPathComponent(".Trashes", isDirectory: true)
        let folder = shared.appendingPathComponent(String(getuid()), isDirectory: true)
        let volume = try Directory(root, searchOnly: true)
        guard let trash = try openOrCreate(shared, in: volume, mode: 0o1777),
              let owned = try openOrCreate(folder, in: trash, mode: 0o700) else { return nil }
        return try privateTrash(owned)
    }

    /// 同名追加序号。在已核对的目录内逐个查询，只有 ENOENT 表示名字空闲。
    /// 最终提交仍用排他改名或 mkdirat，避免查询后被其他程序抢占。
    private static func uniqueURL(for name: String, in directory: Directory, isDirectory: Bool,
                                  cancelled: () -> Bool = { false }) throws -> URL {
        guard !["", ".", ".."].contains(name), !name.contains("/"), !name.contains("\0") else {
            throw failure(L("无效的文件路径"))
        }
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var candidate = name
        var counter = 2
        var occupied = stat()
        while true {
            try checkpoint(cancelled)
            if fstatat(directory.fd, candidate, &occupied, AT_SYMLINK_NOFOLLOW) != 0 {
                let code = errno
                if code == EINTR { continue }
                let url = directory.url.appendingPathComponent(candidate, isDirectory: isDirectory)
                guard code == ENOENT else { throw posixError(code, at: url) }
                return url
            }
            candidate = ext.isEmpty ? "\(base) \(counter)" : "\(base) \(counter).\(ext)"
            counter += 1
        }
    }
}

/// NSWorkspace explicitly permits activateFileViewerSelecting on a background thread.
/// Capture the selection at invocation time and build even large URL arrays there.
enum FinderReveal {
    private static let queue = DispatchQueue(label: "RawGlance.FinderReveal", qos: .userInitiated)

    static func show(_ selection: @escaping () -> [URL]) {
        queue.async {
            let urls = selection()
            if !urls.isEmpty, urls.allSatisfy(\.isFileURL) { NSWorkspace.shared.activateFileViewerSelecting(urls) }
        }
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
        guard url.isFileURL else { return item }
        item.setString(url.absoluteString, forType: .fileURL)
        item.setString(url.path, forType: .string)
        return item
    }

    /// Writes the URLs so both this app and Finder can read them. `NSDragOperation.copy` is
    /// advertised as well as `.move` so dropping onto 「照片」 imports instead of moving.
    @discardableResult
    static func write(_ urls: [URL], to pasteboard: NSPasteboard,
                      marker: (NSPasteboard.PasteboardType, String)? = nil) -> Bool {
        guard !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { return false }
        let items = urls.map(pasteboardItem(for:))
        if let marker, !items[0].setString(marker.1, forType: marker.0) { return false }
        pasteboard.clearContents()
        return pasteboard.writeObjects(items)
    }

    static func read(_ pasteboard: NSPasteboard) -> [URL] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        return (pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL]) ?? []
    }

    struct Drop {
        let urls: [URL]
        let destination: URL
        let operation: NSDragOperation
    }

    /// 同时允许拷贝和移动时优先保留原件。
    static func operation(for mask: NSDragOperation) -> NSDragOperation {
        if mask.contains(.copy) { return .copy }
        return mask.contains(.move) ? .move : []
    }

    /// Index paths once per drag. Crossing to a different folder then costs
    /// only the depth of the destination, independent of the file count.
    struct Sources {
        let urls: [URL]
        private var sources = Set<String>()
        private var parents = Set<String>()

        init?(_ urls: [URL]) {
            guard !urls.isEmpty else { return nil }
            self.urls = urls
            sources.reserveCapacity(urls.count)
            for url in urls {
                guard url.isFileURL else { return nil }
                let path = url.browsingPath
                guard path.hasPrefix("/"), path != "/" else { return nil }
                sources.insert(path)
                parents.insert((path as NSString).deletingLastPathComponent)
            }
        }

        func plan(to destination: URL, mask: NSDragOperation) -> Drop? {
            let operation = MediaDrag.operation(for: mask)
            guard destination.isFileURL, !operation.isEmpty else { return nil }
            var path = destination.browsingPath
            guard path.hasPrefix("/"), !parents.contains(path) else { return nil }
            while path != "/" && !path.isEmpty {
                guard !sources.contains(path) else { return nil }
                path = (path as NSString).deletingLastPathComponent
            }
            return Drop(urls: urls, destination: destination, operation: operation)
        }
    }

    static func plan(urls: [URL], to destination: URL, mask: NSDragOperation) -> Drop? {
        Sources(urls)?.plan(to: destination, mask: mask)
    }
}

/// 内部拖动将起拖时的文件版本留在进程内，不写入系统剪贴板。
@MainActor protocol MediaDragOrigin: AnyObject {
    var draggedMedia: [MediaItem] { get }
}

/// 每个接收视图只保留最后一次给出有效指针提示的方案。文件夹发生重排、
/// 换窗口、粘贴板易主或修饰键改变操作后，松手不能改写为另一个目的地或动作。
@MainActor
final class MediaDropReceiver {
    private struct Input: Equatable {
        let sequence: Int
        let name: NSPasteboard.Name
        let generation: Int
        let origin: ObjectIdentifier?

        @MainActor init(_ info: NSDraggingInfo) {
            sequence = info.draggingSequenceNumber
            name = info.draggingPasteboard.name
            generation = info.draggingPasteboard.changeCount
            origin = (info.draggingSource as? MediaDragOrigin).map(ObjectIdentifier.init)
        }
    }

    private struct Proposal {
        let input: Input
        let directory: URL
        let folder: MediaItem?
        let operation: NSDragOperation
        let drop: MediaDrag.Drop?
    }
    private var proposal: Proposal?
    private var sshDrop: (selection: SSHSelection, target: SSHDestination)?
    private var payload: (input: Input, sources: MediaDrag.Sources?)?
    private let read: (NSPasteboard) -> [URL]

    init(read: @escaping (NSPasteboard) -> [URL] = MediaDrag.read) {
        self.read = read
    }

    func reset() {
        proposal = nil
        payload = nil
        sshDrop = nil
    }

    func validate(_ info: NSDraggingInfo, browser: BrowserController?, over item: MediaItem?) -> NSDragOperation {
        guard let browser, browser.canAcceptFileDrop, info.draggingDestinationWindow === browser.window,
              let directory = browser.session.directory else { reset(); return [] }
        let folder = item?.isDirectory == true ? item : nil
        let mask = info.draggingSourceOperationMask
        let input = Input(info)
        let operation = MediaDrag.operation(for: mask)
        if let proposal, proposal.input == input, proposal.directory == directory,
           proposal.folder == folder, proposal.operation == operation {
            return proposal.drop?.operation ?? []
        }
        sshDrop = nil
        if directory.isSSHLibrary {
            // Accept only same-library drags from our own views, never an
            // external promised file or a fabricated remote pasteboard URL.
            guard !operation.isEmpty, let folder, let origin = info.draggingSource as? MediaDragOrigin,
                  let selection = try? SSHLibraryStore.shared.selection(origin.draggedMedia),
                  selection.libraryID == directory.sshLibraryID,
                  !selection.items.contains(where: { $0.url == folder.url }),
                  folder.url.deletingLastPathComponent().browsingPath == directory.browsingPath,
                  let target = try? SSHLibraryStore.shared.destination(folder.url, selectedFolder: folder) else {
                reset()
                return []
            }
            sshDrop = (selection, target)
            let drop = MediaDrag.Drop(urls: selection.items.map(\.url), destination: folder.url, operation: operation)
            proposal = Proposal(input: input, directory: directory, folder: folder, operation: operation, drop: drop)
            return operation
        }
        if payload?.input != input {
            let urls = (info.draggingSource as? MediaDragOrigin)?.draggedMedia.map(\.url)
                ?? read(info.draggingPasteboard)
            guard Input(info) == input else { reset(); return [] }
            payload = (input, MediaDrag.Sources(urls))
        }
        // An invalid target invalidates acceptance, not the drag's pasteboard.
        let drop = payload?.sources?.plan(to: folder?.url ?? directory, mask: mask)
        proposal = Proposal(input: input, directory: directory, folder: folder, operation: operation, drop: drop)
        return drop?.operation ?? []
    }

    func accept(_ info: NSDraggingInfo, browser: BrowserController?, over item: MediaItem?) -> Bool {
        defer { reset() }
        guard let proposal, let drop = proposal.drop, let browser, browser.canAcceptFileDrop, info.draggingDestinationWindow === browser.window,
              proposal.input == Input(info), proposal.directory == browser.session.directory,
              proposal.folder == (item?.isDirectory == true ? item : nil),
              drop.operation == MediaDrag.operation(for: info.draggingSourceOperationMask) else { return false }
        let originals = (info.draggingSource as? MediaDragOrigin)?.draggedMedia
        if let originals {
            guard originals.map(\.url) == drop.urls else { return false }
        }
        if proposal.directory.isSSHLibrary {
            guard let sshDrop, originals == sshDrop.selection.items, sshDrop.target.url == drop.destination,
                  let folder = proposal.folder, browser.session.item(at: browser.session.index(of: folder.url) ?? -1) == folder
            else { return false }
            return browser.sshTransfer(sshDrop.selection, to: sshDrop.target, move: drop.operation == .move)
        }
        return browser.transferFiles(drop.urls, to: drop.destination, move: drop.operation == .move,
                                     originals: originals, target: proposal.folder)
    }
}
