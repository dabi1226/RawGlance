import AppKit
import PhotoBrowserCore

enum AppMenus {
    static func make(browser: BrowserController) -> NSMenu {
        let menu = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "关于 RawGlance", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        add(appMenu, "设置…", #selector(BrowserController.openSettings), "", browser)
        add(appMenu, "使用引导", #selector(BrowserController.showOnboarding), "", browser)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "隐藏 RawGlance", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "退出 RawGlance", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        menu.addItem(appItem)

        let fileItem = NSMenuItem()
        let fileMenu = NSMenu(title: "文件")
        add(fileMenu, "打开文件夹…", #selector(BrowserController.openFolder), "", browser)
        fileMenu.addItem(.separator())
        add(fileMenu, "打开", #selector(BrowserController.openItem), "", browser)
        add(fileMenu, "在大图中打开", #selector(BrowserController.openSelection), "", browser)
        add(fileMenu, "显示简介", #selector(BrowserController.showFileInfo), "", browser)
        add(fileMenu, "在访达中显示", #selector(BrowserController.revealInFinder), "", browser)
        add(fileMenu, "快速查看", #selector(BrowserController.showQuickLook), "", browser)
        fileMenu.addItem(.separator())
        add(fileMenu, "新建文件夹", #selector(BrowserController.newFolder), "", browser)
        add(fileMenu, "重新命名…", #selector(BrowserController.renameSelection), "", browser)
        add(fileMenu, "移到废纸篓", #selector(BrowserController.moveToTrash), "", browser)
        fileMenu.addItem(.separator())
        add(fileMenu, "重新读取文件夹", #selector(BrowserController.reloadFolder), "", browser)
        add(fileMenu, "硬刷新（丢弃这棵树的缓存）", #selector(BrowserController.hardRefreshFolder), "", browser)
        fileMenu.addItem(.separator())
        add(fileMenu, "拷贝", #selector(BrowserController.copySelection), "c", browser)
        add(fileMenu, "拷贝文件路径", #selector(BrowserController.copyFilePaths), "", browser)
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileItem.submenu = fileMenu
        menu.addItem(fileItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "编辑")
        // 剪切／拷贝／粘贴同时服务文本框和文件：焦点在文本框里就走文本，否则走自己的文件操作。
        add(editMenu, "剪切", #selector(BrowserController.cutSelection), "x", browser)
        add(editMenu, "拷贝", #selector(BrowserController.copySelection), "c", browser)
        add(editMenu, "粘贴", #selector(BrowserController.pasteSelection), "v", browser)
        editMenu.addItem(.separator())
        add(editMenu, "搜索文件", #selector(BrowserController.focusSearch), "", browser)
        editMenu.addItem(.separator())
        add(editMenu, "全选", #selector(BrowserController.selectAllItems), "a", browser)
        editMenu.addItem(.separator())
        add(editMenu, "复制 EXIF 元数据", #selector(BrowserController.copyExif), "", browser)
        editItem.submenu = editMenu
        menu.addItem(editItem)

        let browseItem = NSMenuItem()
        let browseMenu = NSMenu(title: "浏览")
        add(browseMenu, "上一张", #selector(BrowserController.previousPhoto), "", browser)
        add(browseMenu, "下一张", #selector(BrowserController.nextPhoto), "", browser)
        browseMenu.addItem(.separator())
        add(browseMenu, "返回", #selector(BrowserController.goBack), "", browser)
        add(browseMenu, "前进", #selector(BrowserController.goForward), "", browser)
        add(browseMenu, "返回上一级", #selector(BrowserController.goUp), "", browser)
        browseMenu.addItem(.separator())
        let instructions = browseMenu.addItem(withTitle: "← → 翻页 · 空格快速查看 · Delete 移到废纸篓", action: nil, keyEquivalent: "")
        instructions.isEnabled = false
        browseItem.submenu = browseMenu
        menu.addItem(browseItem)

        let viewItem = NSMenuItem()
        let viewMenu = NSMenu(title: "显示")
        for mode in ViewMode.allCases {
            let item = viewMenu.addItem(withTitle: mode.title, action: #selector(BrowserController.setViewMode(_:)), keyEquivalent: "")
            item.target = browser
            item.representedObject = mode.rawValue
        }
        viewMenu.addItem(.separator())
        let fullScreen = viewMenu.addItem(withTitle: "切换全屏", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        fullScreen.keyEquivalentModifierMask = [.command, .control]
        viewMenu.addItem(.separator())
        add(viewMenu, "放大缩略图 / 放大照片", #selector(BrowserController.zoomIn), "", browser)
        add(viewMenu, "缩小缩略图 / 缩小照片", #selector(BrowserController.zoomOut), "", browser)
        add(viewMenu, "适应窗口 / 复位缩略图", #selector(BrowserController.fitToWindow), "", browser)
        viewMenu.addItem(.separator())
        add(viewMenu, "隐藏缩略图条", #selector(BrowserController.toggleFilmstrip), "", browser)
        add(viewMenu, "显示文件名", #selector(BrowserController.toggleFilenames), "", browser)
        add(viewMenu, "显示 / 隐藏侧边栏", #selector(BrowserController.toggleSidebar), "", browser)
        add(viewMenu, "显示 / 隐藏元数据面板", #selector(BrowserController.toggleInspector), "", browser)
        viewMenu.addItem(.separator())
        let appearanceItem = NSMenuItem(title: "外观", action: nil, keyEquivalent: "")
        let appearanceMenu = NSMenu(title: "外观")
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
        let filterItem = NSMenuItem(title: "筛选", action: nil, keyEquivalent: "")
        let filterMenu = NSMenu(title: "筛选")
        for filter in ContentFilter.allCases {
            let item = filterMenu.addItem(withTitle: filter.title,
                                          action: #selector(BrowserController.setContentFilter(_:)),
                                          keyEquivalent: "")
            item.target = browser
            item.representedObject = filter.rawValue
        }
        filterItem.submenu = filterMenu
        viewMenu.addItem(filterItem)
        viewMenu.addItem(.separator())
        add(viewMenu, "排序：名称", #selector(BrowserController.sortByName), "", browser)
        add(viewMenu, "排序：修改日期", #selector(BrowserController.sortByDate), "", browser)
        add(viewMenu, "排序：创建日期", #selector(BrowserController.sortByCreatedDate), "", browser)
        add(viewMenu, "排序：大小", #selector(BrowserController.sortBySize), "", browser)
        add(viewMenu, "排序：种类", #selector(BrowserController.sortByKind), "", browser)
        viewItem.submenu = viewMenu
        menu.addItem(viewItem)

        let exifItem = NSMenuItem()
        let exifMenu = NSMenu(title: "EXIFTool")
        add(exifMenu, "重新读取元数据", #selector(BrowserController.reloadExif), "", browser)
        add(exifMenu, "复制全部元数据", #selector(BrowserController.copyExif), "", browser)
        exifMenu.addItem(.separator())
        let tool = exifMenu.addItem(withTitle: exifToolTitle(), action: nil, keyEquivalent: "")
        tool.isEnabled = false
        let usage = exifMenu.addItem(withTitle: "面板显示 exiftool -G -s 的输出，分为分组与原始两种视图", action: nil, keyEquivalent: "")
        usage.isEnabled = false
        exifItem.submenu = exifMenu
        menu.addItem(exifItem)

        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: "窗口")
        windowMenu.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "缩放", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowMenu.addItem(.separator())
        add(windowMenu, "显示主窗口", #selector(BrowserController.showMainWindowAction), "", browser)
        windowItem.submenu = windowMenu
        menu.addItem(windowItem)
        NSApp.windowsMenu = windowMenu
        return menu
    }

    private static func exifToolTitle() -> String {
        guard let path = ExifTool.locatedPath else { return "未找到 exiftool（brew install exiftool）" }
        return "使用 \(path)"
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
