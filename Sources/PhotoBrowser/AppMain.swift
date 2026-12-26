import AppKit

/// 全局交互与外观偏好：供设置页、欢迎页、主窗口与菜单栏共同读写。
enum AppAppearanceMode: String, CaseIterable {
    case system = "system"
    case light = "light"
    case dark = "dark"

    var title: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }

    var detail: String {
        switch self {
        case .system:
            return "自动跟随 macOS 系统外观设置，日间与夜间切换时界面实时同步换色。"
        case .light:
            return "始终保持清爽的日间浅色界面，不受系统深色模式影响。"
        case .dark:
            return "始终保持暗房级深色界面，方便白天在浅色系统下专注审片与判断曝光。"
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

enum SpacebarPreviewMode: String, CaseIterable {
    case gallery = "gallery"
    case quickLook = "quickLook"

    var title: String {
        switch self {
        case .gallery: return "应用内大图画廊"
        case .quickLook: return "系统快速查看"
        }
    }

    var detail: String {
        switch self {
        case .gallery:
            return "按空格 0ms 秒进应用内大图视图（支持左右宽边悬停翻页、底部胶片带与鼠标侧键返回），再按空格或 Esc 退回列表/照片墙。"
        case .quickLook:
            return "按空格弹出 macOS 系统自带的快速查看（Quick Look）预览浮窗；方向键切图实时同步跟随，再按空格关闭。"
        }
    }
}

enum CloseWindowBehavior: String, CaseIterable {
    case keepRunning = "keepRunning"
    case quitApp = "quitApp"

    var title: String {
        switch self {
        case .keepRunning: return "仅关闭窗口"
        case .quitApp: return "直接退出应用"
        }
    }

    var detail: String {
        switch self {
        case .keepRunning:
            return "点击左上角红色关闭按钮（×）或按 ⌘W 时仅收起窗口，应用保留在程序坞；再次点开图标立即 0ms 回到刚才浏览的目录与位置。"
        case .quitApp:
            return "关闭主窗口时直接彻底退出 RawGlance（下次重新启动时仍会自动恢复上次打开的目录）。"
        }
    }
}

enum AppPreferences {
    static let appearanceModeKey = "AppAppearanceMode"
    static let spacebarModeKey = "SpacebarPreviewMode"
    static let closeBehaviorKey = "CloseWindowBehavior"
    static let lastDirectoryKey = "LastOpenedDirectoryPath"

    static var appearanceMode: AppAppearanceMode {
        get {
            guard let raw = UserDefaults.standard.string(forKey: appearanceModeKey),
                  let mode = AppAppearanceMode(rawValue: raw) else { return .system }
            return mode
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: appearanceModeKey)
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

    static var spacebarPreviewMode: SpacebarPreviewMode {
        get {
            guard let raw = UserDefaults.standard.string(forKey: spacebarModeKey),
                  let mode = SpacebarPreviewMode(rawValue: raw) else { return .gallery }
            return mode
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: spacebarModeKey)
        }
    }

    static var closeWindowBehavior: CloseWindowBehavior {
        get {
            guard let raw = UserDefaults.standard.string(forKey: closeBehaviorKey),
                  let behavior = CloseWindowBehavior(rawValue: raw) else { return .keepRunning }
            return behavior
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: closeBehaviorKey)
        }
    }

    static var lastOpenedDirectoryPath: String? {
        get { UserDefaults.standard.string(forKey: lastDirectoryKey) }
        set {
            if let newValue, !newValue.isEmpty {
                UserDefaults.standard.set(newValue, forKey: lastDirectoryKey)
            }
        }
    }
}

@main
final class AppDelegate: NSObject, NSApplicationDelegate {
    var browser: BrowserController!

    static func main() {
        let application = NSApplication.shared
        let delegate = AppDelegate()
        application.setActivationPolicy(.regular)
        application.delegate = delegate
        application.run()
    }

    private static var shared: AppDelegate?

    /// True when this process is an XCTest host rather than the app the user launched.
    ///
    /// The tests build their own windows; letting the host open one as well made every test run
    /// flash a window on screen and steal focus.
    static var isRunningTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || ProcessInfo.processInfo.environment["XCTestBundlePath"] != nil
            || NSClassFromString("XCTestCase") != nil
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !Self.isRunningTests else { return }
        AppDelegate.shared = self
        AppPreferences.applyAppearance()
        browser = BrowserController()
        NSApp.mainMenu = AppMenus.make(browser: browser)
        browser.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        // 第一次运行露一次引导；之后从「设置…」或菜单里叫。放在窗口显示之后，免得引导被盖住。
        SettingsWindowController.shared.showOnboardingIfNeeded(browser: browser)
        if let path = CommandLine.arguments.dropFirst().first, !path.hasPrefix("-") {
            browser.open(URL(fileURLWithPath: path, isDirectory: true))
        } else if let saved = AppPreferences.lastOpenedDirectoryPath,
                  Self.isQuicklyReachableDirectory(saved) {
            browser.open(URL(fileURLWithPath: saved, isDirectory: true))
        } else if let home = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first,
                  FileManager.default.fileExists(atPath: home.path) {
            browser.open(home)
        }
    }

    /// 启动恢复上次目录前先确认挂载点在线：若上次在已卸载的 `/Volumes/XXX` 上，直接回退本地「图片」，不在启动帧卡住。
    private static func isQuicklyReachableDirectory(_ path: String) -> Bool {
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

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        guard !Self.isRunningTests else { return false }
        return AppPreferences.closeWindowBehavior == .quitApp
    }

    ///「仅关闭窗口」模式下点击程序坞图标或再次启动应用：直接 0ms 唤回保留在内存中的主窗口与当前浏览位置。
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !Self.isRunningTests else { return true }
        if !flag || browser?.window?.isVisible != true {
            browser?.showMainWindow()
        }
        return true
    }

    /// ⌘O from Finder's "Open With", and drops of a folder onto the Dock icon.
    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first else { return }
        browser?.showMainWindow()
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            browser.open(url.deletingLastPathComponent())
            return
        }
        browser.open(url)
    }
}
