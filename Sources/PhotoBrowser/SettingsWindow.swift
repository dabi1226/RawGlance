import AppKit
import SwiftUI

/// 把 SwiftUI 的设置页和引导页包成 AppKit 窗口。
///
/// macOS 上 SwiftUI 的 `Settings` 场景只在 `App` 生命周期里有效，而这个 App 是 `NSApplicationMain`
/// 的 AppKit 结构，所以这里直接建窗口、用 `NSHostingView` 装 SwiftUI 视图。互操作是官方支持的
/// 路径，也是"新界面用 SwiftUI、老界面保持 AppKit"这两条线之间的接缝。
@MainActor
final class SettingsWindowController {
    static let shared = SettingsWindowController()
    private static let onboardingShownKey = "HasShownOnboarding"

    enum Section: Int, Hashable { case general, cache, about }

    private var settingsWindow: NSWindow?
    private var onboardingWindow: NSWindow?
    let model = CacheSettingsModel()

    func show(selecting section: Section = .general, browser: BrowserController? = nil) {
        if let browser { model.browser = browser }
        model.selectedTab = section.rawValue
        model.refresh()
        if let window = settingsWindow {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let view = SettingsView(model: model) { [weak self] in self?.showOnboarding() }
        let hosting = NSHostingView(rootView: view)
        let fitting = hosting.fittingSize
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0,
                                                  width: max(540, fitting.width),
                                                  height: max(460, fitting.height)),
                              styleMask: [.titled, .closable],
                              backing: .buffered, defer: false)
        window.title = "设置"
        hosting.frame = window.contentView?.bounds ?? hosting.frame
        hosting.autoresizingMask = [.width, .height]
        window.contentView = hosting
        window.isReleasedWhenClosed = false
        window.center()
        window.makeKeyAndOrderFront(nil)
        settingsWindow = window
        NSApp.activate(ignoringOtherApps: true)
    }

    /// 只在第一次运行时自动露面；之后从菜单或设置页里叫出来。
    func showOnboardingIfNeeded(browser: BrowserController? = nil) {
        if let browser { model.browser = browser }
        guard !UserDefaults.standard.bool(forKey: Self.onboardingShownKey) else { return }
        UserDefaults.standard.set(true, forKey: Self.onboardingShownKey)
        showOnboarding()
    }

    func showOnboarding() {
        model.refreshPreferences()
        if let window = onboardingWindow {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let view = OnboardingView(model: model) { [weak self] in
            self?.onboardingWindow?.close()
        }
        let hosting = NSHostingView(rootView: view)
        let fitting = hosting.fittingSize
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0,
                                                  width: max(580, fitting.width),
                                                  height: max(500, fitting.height)),
                              styleMask: [.titled, .closable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.title = "欢迎使用 RawGlance"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        hosting.frame = window.contentView?.bounds ?? hosting.frame
        hosting.autoresizingMask = [.width, .height]
        window.contentView = hosting
        window.isReleasedWhenClosed = false
        window.center()
        window.makeKeyAndOrderFront(nil)
        onboardingWindow = window
        NSApp.activate(ignoringOtherApps: true)
    }
}
