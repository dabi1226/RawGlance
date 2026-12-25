import AppKit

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
    private static var isRunningTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || ProcessInfo.processInfo.environment["XCTestBundlePath"] != nil
            || NSClassFromString("XCTestCase") != nil
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !Self.isRunningTests else { return }
        AppDelegate.shared = self
        browser = BrowserController()
        NSApp.mainMenu = AppMenus.make(browser: browser)
        browser.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        // 第一次运行露一次引导；之后从「设置…」或菜单里叫。放在窗口显示之后，免得引导被盖住。
        SettingsWindowController.shared.showOnboardingIfNeeded()
        if let path = CommandLine.arguments.dropFirst().first, !path.hasPrefix("-") {
            browser.open(URL(fileURLWithPath: path, isDirectory: true))
        } else if let home = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first,
                  FileManager.default.fileExists(atPath: home.path) {
            // Starting in 图片 beats an empty window; ⌘O and the sidebar go anywhere else.
            browser.open(home)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { !Self.isRunningTests }

    /// ⌘O from Finder's "Open With", and drops of a folder onto the Dock icon.
    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first else { return }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            browser.open(url.deletingLastPathComponent())
            return
        }
        browser.open(url)
    }
}
