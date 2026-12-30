import AppKit
import PhotoBrowserCore

@MainActor
enum AppMenus {
    static func make(browser: BrowserController) -> NSMenu {
        let menu = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: L("关于 RawGlance"), action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        add(appMenu, L("设置…"), #selector(BrowserController.openSettings), "", browser)
        add(appMenu, L("显示欢迎页"), #selector(BrowserController.showOnboarding), "", browser)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: L("隐藏 RawGlance"), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: L("退出 RawGlance"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        menu.addItem(appItem)

        let fileItem = NSMenuItem()
        let fileMenu = NSMenu(title: L("文件"))
        add(fileMenu, L("打开文件夹…"), #selector(BrowserController.openFolder), "", browser)
        fileMenu.addItem(.separator())
        add(fileMenu, L("打开"), #selector(BrowserController.openItem), "", browser)
        browser.sshActions.exportItem = add(fileMenu, L("导出原件到 Mac…"), #selector(BrowserController.exportSSHOriginals), "", browser)
        add(fileMenu, L("显示简介"), #selector(BrowserController.showFileInfo), "", browser)
        add(fileMenu, L("在访达中显示"), #selector(BrowserController.revealInFinder), "", browser)
        add(fileMenu, L("快速查看"), #selector(BrowserController.showQuickLook), "", browser)
        fileMenu.addItem(.separator())
        add(fileMenu, L("新建文件夹"), #selector(BrowserController.newFolder), "", browser)
        add(fileMenu, L("重新命名…"), #selector(BrowserController.renameSelection), "", browser)
        // AppKit 菜单里的退格是 U+0008，U+007F 对应前向删除。
        add(fileMenu, L("移到废纸篓"), #selector(BrowserController.moveFocusedSelectionToTrash), "\u{8}", browser)
        add(fileMenu, L("放回原处"), #selector(BrowserController.putBackLastTrash), "", browser)
        browser.sshActions.trashItem = add(fileMenu, L("图库废纸篓…"), #selector(BrowserController.showSSHTrash), "", browser)
        browser.refreshSSHCommands()
        fileMenu.addItem(.separator())
        add(fileMenu, L("重新读取文件夹"), #selector(BrowserController.reloadFolder), "", browser)
        add(fileMenu, L("重建文件夹缓存…"), #selector(BrowserController.hardRefreshFolder), "", browser)
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: L("关闭窗口"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileItem.submenu = fileMenu
        menu.addItem(fileItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: L("编辑"))
        add(editMenu, L("撤销"), #selector(BrowserController.undoFileOperation), "z", browser)
        add(editMenu, L("重做"), #selector(BrowserController.redoFileOperation), "z", browser, [.command, .shift])
        editMenu.addItem(.separator())
        add(editMenu, L("剪切"), #selector(BrowserController.cutFocusedSelection), "x", browser)
        add(editMenu, L("拷贝"), #selector(BrowserController.copyFocusedSelection), "c", browser)
        add(editMenu, L("粘贴"), #selector(BrowserController.pasteSelection), "v", browser)
        add(editMenu, L("移动粘贴项目"), #selector(BrowserController.moveFocusedPastedItems), "v", browser, [.command, .option])
        editMenu.addItem(.separator())
        add(editMenu, L("筛选文件名…"), #selector(BrowserController.focusSearch), "", browser)
        editMenu.addItem(.separator())
        add(editMenu, L("全选"), #selector(BrowserController.selectAllItems), "a", browser)
        editMenu.addItem(.separator())
        add(editMenu, L("拷贝文件路径"), #selector(BrowserController.copyFilePaths), "", browser)
        editItem.submenu = editMenu
        menu.addItem(editItem)

        let browseItem = NSMenuItem()
        let browseMenu = NSMenu(title: L("浏览"))
        add(browseMenu, L("上一张"), #selector(BrowserController.previousPhoto), "", browser)
        add(browseMenu, L("下一张"), #selector(BrowserController.nextPhoto), "", browser)
        browseMenu.addItem(.separator())
        add(browseMenu, L("返回"), #selector(BrowserController.goBack), "", browser)
        add(browseMenu, L("前进"), #selector(BrowserController.goForward), "", browser)
        add(browseMenu, L("返回上一级"), #selector(BrowserController.goUp), "", browser)
        browseItem.submenu = browseMenu
        menu.addItem(browseItem)

        let viewItem = NSMenuItem()
        let viewMenu = NSMenu(title: L("显示"))
        for mode in ViewMode.browsingModes {
            let item = viewMenu.addItem(withTitle: mode.title, action: #selector(BrowserController.setViewMode(_:)), keyEquivalent: "")
            item.target = browser
            item.representedObject = mode.rawValue
        }
        viewMenu.addItem(.separator())
        let fullScreen = viewMenu.addItem(withTitle: L("切换全屏"), action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        fullScreen.keyEquivalentModifierMask = [.command, .control]
        viewMenu.addItem(.separator())
        add(viewMenu, L("放大缩略图"), #selector(BrowserController.zoomIn), "", browser)
        add(viewMenu, L("缩小缩略图"), #selector(BrowserController.zoomOut), "", browser)
        add(viewMenu, L("复位缩略图大小"), #selector(BrowserController.fitToWindow), "", browser)
        add(viewMenu, L("原图像素 1:1"), #selector(BrowserController.showActualPixels), "", browser)
        viewMenu.addItem(.separator())
        add(viewMenu, L("显示文件名"), #selector(BrowserController.toggleFilenames), "", browser)
        add(viewMenu, L("显示侧边栏"), #selector(BrowserController.toggleSidebar), "", browser)
        add(viewMenu, L("显示信息栏"), #selector(BrowserController.toggleInspector), "", browser)
        viewMenu.addItem(.separator())
        let appearanceItem = NSMenuItem(title: L("外观"), action: nil, keyEquivalent: "")
        let appearanceMenu = NSMenu(title: L("外观"))
        for mode in AppAppearanceMode.allCases {
            let item = appearanceMenu.addItem(withTitle: mode.title,
                                              action: #selector(BrowserController.setAppearanceMode(_:)),
                                              keyEquivalent: "")
            item.target = browser
            item.representedObject = mode.rawValue
        }
        appearanceItem.submenu = appearanceMenu
        viewMenu.addItem(appearanceItem)
        viewMenu.addItem(.separator())
        add(viewMenu, L("筛选…"), #selector(BrowserController.showFilters), "", browser)
        viewMenu.addItem(.separator())
        add(viewMenu, L("排序：名称"), #selector(BrowserController.sortByName), "", browser)
        add(viewMenu, L("排序：修改日期"), #selector(BrowserController.sortByDate), "", browser)
        add(viewMenu, L("排序：创建日期"), #selector(BrowserController.sortByCreatedDate), "", browser)
        add(viewMenu, L("排序：大小"), #selector(BrowserController.sortBySize), "", browser)
        add(viewMenu, L("排序：种类"), #selector(BrowserController.sortByKind), "", browser)
        viewItem.submenu = viewMenu
        menu.addItem(viewItem)

        let exifItem = NSMenuItem()
        let exifMenu = NSMenu(title: "EXIFTool")
        add(exifMenu, L("重新读取元数据"), #selector(BrowserController.reloadExif), "", browser)
        add(exifMenu, L("复制全部 EXIF 元数据"), #selector(BrowserController.copyExif), "", browser)
        exifItem.submenu = exifMenu
        menu.addItem(exifItem)

        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: L("窗口"))
        windowMenu.addItem(withTitle: L("最小化"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: L("缩放"), action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowMenu.addItem(.separator())
        add(windowMenu, L("显示主窗口"), #selector(BrowserController.showMainWindowAction), "", browser)
        windowItem.submenu = windowMenu
        menu.addItem(windowItem)
        NSApp.windowsMenu = windowMenu
        return menu
    }

    @discardableResult
    private static func add(_ menu: NSMenu, _ title: String, _ action: Selector, _ key: String,
                            _ target: AnyObject,
                            _ modifiers: NSEvent.ModifierFlags = [.command]) -> NSMenuItem {
        let item = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
        item.target = target
        if !key.isEmpty { item.keyEquivalentModifierMask = modifiers }
        return item
    }
}
