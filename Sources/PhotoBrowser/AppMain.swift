import AppKit
import PhotoBrowserCore

/// 设置窗口、浏览器与菜单共享同一组偏好。
enum AppAppearanceMode: String, CaseIterable {
    case system = "system"
    case light = "light"
    case dark = "dark"

    var title: String {
        switch self {
        case .system: return L("跟随系统")
        case .light: return L("浅色")
        case .dark: return L("深色")
        }
    }

    var nsAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }
}

enum CloseWindowBehavior: String, CaseIterable {
    case keepRunning = "keepRunning"
    case quitApp = "quitApp"

    var title: String {
        switch self {
        case .keepRunning: return L("仅关闭窗口")
        case .quitApp: return L("退出应用")
        }
    }
}

enum AppPreferences {
    static let pasteboard: NSPasteboard = BrowserStorage.isTesting ? .withUniqueName() : .general

    static let appearanceModeKey = "AppAppearanceMode"
    static let closeBehaviorKey = "CloseWindowBehavior"
    static let lastDirectoryKey = "LastOpenedDirectoryPath"

    static var appearanceMode: AppAppearanceMode {
        get {
            guard let raw = BrowserStorage.defaults.string(forKey: appearanceModeKey),
                  let mode = AppAppearanceMode(rawValue: raw) else { return .system }
            return mode
        }
        set {
            BrowserStorage.defaults.set(newValue.rawValue, forKey: appearanceModeKey)
            applyAppearance(newValue)
        }
    }

    static func applyAppearance(_ mode: AppAppearanceMode = appearanceMode) {
        let target = mode.nsAppearance
        NSApp?.appearance = target
        for window in NSApp?.windows ?? [] {
            window.appearance = target
            window.contentView?.needsDisplay = true
            window.toolbar?.validateVisibleItems()
        }
    }

    static var closeWindowBehavior: CloseWindowBehavior {
        get {
            guard let raw = BrowserStorage.defaults.string(forKey: closeBehaviorKey),
                  let behavior = CloseWindowBehavior(rawValue: raw) else { return .keepRunning }
            return behavior
        }
        set {
            BrowserStorage.defaults.set(newValue.rawValue, forKey: closeBehaviorKey)
        }
    }

    static var lastOpenedDirectoryPath: String? {
        get { BrowserStorage.defaults.string(forKey: lastDirectoryKey) }
        set {
            if let newValue, !newValue.isEmpty {
                BrowserStorage.defaults.set(newValue, forKey: lastDirectoryKey)
            }
        }
    }
}

#if !STANDALONE_UI_TEST
@main
#endif
final class AppDelegate: NSObject, NSApplicationDelegate {
    var browser: BrowserController!

    static func main() {
        ImageDecodeWorker.prepare()
        let application = NSApplication.shared
        let delegate = AppDelegate()
        application.setActivationPolicy(.regular)
        application.delegate = delegate
        application.run()
    }

    private static var shared: AppDelegate?
    private var pendingOpen: Task<Void, Never>?
    private var initialURLs: [URL] = []
    private enum OpenLocation: Sendable {
        case folder(URL)
        case files([URL])
        case unavailable(String)
    }
    private var waitingToQuit = false

    /// 用户主动导航后，慢盘返回的旧启动请求不得改变当前选择。
    static func cancelPendingOpen() {
        shared?.pendingOpen?.cancel()
        shared?.pendingOpen = nil
    }

    /// True when this process is an XCTest host rather than the app the user launched.
    ///
    /// The tests build their own windows; letting the host open one as well made every test run
    /// flash a window on screen and steal focus.
    static var isRunningTests: Bool {
        #if STANDALONE_UI_TEST
        return true
        #else
        BrowserStorage.isTesting
        #endif
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !Self.isRunningTests else { return }
        AppDelegate.shared = self
        AppPreferences.applyAppearance()
        browser = BrowserController()
        NSApp.mainMenu = AppMenus.make(browser: browser)
        browser.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        let paths = CommandLine.arguments.dropFirst().prefix { !$0.hasPrefix("-") }
        SettingsWindowController.shared.showOnboardingIfNeeded(browser: browser,
            openingItems: !initialURLs.isEmpty || !paths.isEmpty)
        if !initialURLs.isEmpty {
            let urls = initialURLs
            initialURLs = []
            openExternalURLs(urls)
        } else if !paths.isEmpty {
            openExternalURLs(paths.map { URL(fileURLWithPath: $0, isDirectory: false) })
        } else {
            let saved = AppPreferences.lastOpenedDirectoryPath
            resolveLocation {
                if let saved, saved.hasPrefix("rawglance-ssh://") {
                    let remote = URL.directoryForCacheKey(saved)
                    if SSHLibraryStore.shared.library(for: remote) != nil { return .folder(remote) }
                } else if let saved, Self.isQuicklyReachableDirectory(saved) {
                    return .folder(URL(fileURLWithPath: saved, isDirectory: true))
                }
                guard let home = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first,
                      Self.isQuicklyReachableDirectory(home.path) else { return nil }
                return .folder(home)
            }
        }
    }

    /// 即使挂载点仍在，探测 SMB 路径也可能长时间等待。
    private func resolveLocation(_ resolve: @escaping @Sendable () -> OpenLocation?) {
        pendingOpen?.cancel()
        let previous = browser.session.directory
        let selection = browser.session.selection
        pendingOpen = Task { @MainActor [weak self] in
            let result = try? await MediaFileWork.read { _ in resolve() }
            guard !Task.isCancelled, let self else { return }
            self.pendingOpen = nil
            guard self.browser.session.directory == previous, self.browser.session.selection == selection else { return }
            switch result {
            case .folder(let folder): self.browser.open(folder)
            case .files(let urls): self.browser.openExternalFiles(urls)
            case .unavailable(let name): self.browser.reportStatusFromAuxiliaryWindow(L("无法打开：%@", name))
            case nil: break
            }
        }
    }

    nonisolated private static func isQuicklyReachableDirectory(_ path: String) -> Bool {
        if path.hasPrefix("/Volumes/") {
            let comps = path.split(separator: "/", omittingEmptySubsequences: true)
            guard comps.count >= 2 else { return false }
            let mountPath = "/Volumes/" + comps[1]
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: mountPath, isDirectory: &isDir), isDir.boolValue else {
                return false
            }
        }
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !Self.isRunningTests else { return .terminateNow }
        if waitingToQuit { return .terminateLater }
        browser?.stopMediaTasks()
        guard SettingsWindowController.shared.pendingCacheWrite != nil || FileOperations.shared.hasPendingWrites
        else { return .terminateNow }
        waitingToQuit = true
        finishWritesBeforeQuitting(sender)
        return .terminateLater
    }

    /// 清理完成到写入偏好之间也不能退出。文件任务完成后再检查一次，涵盖回调中启动的新操作。
    @MainActor private func finishWritesBeforeQuitting(_ sender: NSApplication) {
        if let task = SettingsWindowController.shared.pendingCacheWrite {
            Task { @MainActor in
                await task.value
                self.finishWritesBeforeQuitting(sender)
            }
        } else if FileOperations.shared.hasPendingWrites {
            FileOperations.shared.notifyWhenIdle { self.finishWritesBeforeQuitting(sender) }
        } else {
            waitingToQuit = false
            sender.reply(toApplicationShouldTerminate: true)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        guard !Self.isRunningTests else { return false }
        return AppPreferences.closeWindowBehavior == .quitApp
    }

    /// 仅关闭窗口时，重新激活应用要恢复当前浏览位置。
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !Self.isRunningTests else { return true }
        if !flag || browser?.window?.isVisible != true {
            browser?.showMainWindow()
        }
        return true
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { return }
        // Finder 可在 applicationDidFinishLaunching 前发来首次打开事件。
        guard browser != nil else { initialURLs.append(contentsOf: urls); return }
        browser.showMainWindow()
        openExternalURLs(urls)
    }

    private func openExternalURLs(_ urls: [URL]) {
        guard let url = urls.first else { return }
        browser.session.cancelAddressCheck()
        resolveLocation {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
                return .unavailable(url.lastPathComponent)
            }
            if isDirectory.boolValue { return .folder(URL(fileURLWithPath: url.path, isDirectory: true)) }
            return .files(urls.map(\.standardizedFileURL))
        }
    }
}
