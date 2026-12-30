import AppKit
import PhotoBrowserCore
import SwiftUI

/// 切页保留缓存设置草稿。SSH 图库开关立即生效，连接通过验证后保存。
@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate, NSToolbarDelegate {
    static let shared = SettingsWindowController()
    private static let onboardingShownKey = "HasShownOnboarding"

    enum Section: String, CaseIterable {
        case general, cache, experiments

        var identifier: NSToolbarItem.Identifier { NSToolbarItem.Identifier(rawValue) }
        var title: String {
            switch self {
            case .general: L("常规")
            case .cache: L("缓存")
            case .experiments: L("实验室")
            }
        }
        var symbol: String {
            switch self {
            case .general: "gearshape"
            case .cache: "internaldrive"
            case .experiments: "flask"
            }
        }
    }

    private var settingsWindow: NSWindow?
    private var onboardingWindow: NSWindow?
    private weak var browser: BrowserController?
    private var currentSection: Section?
    private(set) lazy var sshLibraries: SSHLibrarySettingsModel = {
        let model = SSHLibrarySettingsModel()
        model.resize = { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.currentSection == .experiments, let window = self.settingsWindow,
                      let view = window.contentView else { return }
                view.layoutSubtreeIfNeeded()
                self.fit(view.fittingSize, in: window)
            }
        }
        return model
    }()
    lazy var model: CacheSettingsModel = {
        let model = CacheSettingsModel()
        model.presentConfirmation = { [weak self] request in self?.confirm(request) }
        return model
    }()
    // 没有打开过设置时，退出不应为查询状态而初始化缓存。
    var pendingCacheWrite: Task<Void, Never>? {
        settingsWindow == nil ? nil : model.pendingWrite
    }

    func memoryPressureChanged(_ level: MemoryPressureLevel) {
        if settingsWindow != nil { model.memoryPressureChanged(level) }
    }

    func addSSHLibrary(browser: BrowserController) {
        show(selecting: .experiments, browser: browser)
        guard let window = settingsWindow, window.attachedSheet == nil else { return }
        sshLibraries.edit()
    }

    func show(selecting section: Section = .general, browser: BrowserController? = nil) {
        if let browser { self.browser = browser }
        model.browser = self.browser
        model.refreshPreferences()
        if let window = settingsWindow {
            if window.attachedSheet == nil { display(section, in: window) }
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: SettingsView.contentWidth, height: 180),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.delegate = self
        let toolbar = NSToolbar(identifier: "RawGlance.Settings")
        toolbar.delegate = self
        toolbar.displayMode = .iconAndLabel
        window.toolbarStyle = .preference
        window.toolbar = toolbar
        settingsWindow = window
        display(section, in: window)
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func display(_ section: Section, in window: NSWindow) {
        if section == .cache { model.refreshUsage() }
        if section == .experiments { sshLibraries.refresh() }
        guard currentSection != section else { return }
        currentSection = section
        window.toolbar?.selectedItemIdentifier = section.identifier
        window.title = section.title
        let hosting = NSHostingView(rootView: SettingsView(model: model, sshLibraries: sshLibraries, section: section))
        let size = hosting.fittingSize
        // The lab expands in place. It needs a live fitting size, without
        // installing minimum/maximum constraints on the other sections.
        hosting.sizingOptions = section == .experiments ? [.intrinsicContentSize] : []
        window.contentView = hosting
        fit(size, in: window)
    }

    private func fit(_ size: NSSize, in window: NSWindow) {
        guard size.width > 0, size.height > 0 else { return }
        let top = window.frame.maxY
        var frame = window.frame
        frame.size = window.frameRect(forContentRect: NSRect(origin: .zero, size: size)).size
        frame.origin.y = top - frame.height
        if frame != window.frame {
            window.setFrame(window.constrainFrameRect(frame, to: window.screen), display: true)
        }
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        Section.allCases.map(\.identifier)
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard let section = Section(rawValue: identifier.rawValue) else { return nil }
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = section.title
        item.image = NSImage(systemSymbolName: section.symbol, accessibilityDescription: section.title)
        item.target = self
        item.action = #selector(selectSection(_:))
        return item
    }

    @objc private func selectSection(_ sender: NSToolbarItem) {
        guard let window = settingsWindow, let section = Section(rawValue: sender.itemIdentifier.rawValue) else { return }
        display(section, in: window)
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === settingsWindow else { return }
        model.cancelChanges()
        sshLibraries.cancel()
    }

    private func confirm(_ request: CacheSettingsModel.Confirmation) {
        guard let window = settingsWindow, window.isVisible else { model.cancelConfirmation(); return }
        let parent = window.attachedSheet ?? window
        // Finish SwiftUI's button transaction before AppKit presents the
        // sheet. Otherwise the destructive button appears after the sheet.
        DispatchQueue.main.async { [weak self, weak parent] in
            guard let self, self.model.confirmation?.id == request.id else { return }
            guard let window = self.settingsWindow, window.isVisible,
                  let parent, parent.isVisible, (window.attachedSheet ?? window) === parent,
                  parent.attachedSheet == nil else {
                self.model.cancelConfirmation()
                return
            }
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = request.title
            alert.informativeText = request.detail
            alert.beginConfirmation(for: parent, action: request.action, destructive: true) { [weak self] confirmed in
                guard let self, self.model.confirmation?.id == request.id else { return }
                if confirmed {
                    self.model.confirm()
                } else {
                    self.model.cancelConfirmation()
                }
            }
        }
    }

    func showOnboardingIfNeeded(browser: BrowserController, openingItems: Bool = false) {
        self.browser = browser
        guard !openingItems, !BrowserStorage.defaults.bool(forKey: Self.onboardingShownKey) else { return }
        BrowserStorage.defaults.set(true, forKey: Self.onboardingShownKey)
        showOnboarding()
    }

    func showOnboarding() {
        if let window = onboardingWindow {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let view = OnboardingView(openFolder: { [weak self] in
            self?.onboardingWindow?.close()
            self?.browser?.showMainWindow()
            self?.browser?.openFolder()
        }, resume: { [weak self] in
            self?.onboardingWindow?.close()
            self?.browser?.showMainWindow()
        }, settings: { [weak self] in
            self?.onboardingWindow?.close()
            self?.show()
        })
        let hosting = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: hosting.fittingSize),
                              styleMask: [.titled, .closable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.title = L("欢迎使用 RawGlance")
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.contentView = hosting
        window.isReleasedWhenClosed = false
        window.center()
        window.makeKeyAndOrderFront(nil)
        onboardingWindow = window
        NSApp.activate(ignoringOtherApps: true)
    }
}
