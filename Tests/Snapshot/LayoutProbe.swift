import AppKit
import PhotoBrowserCore

/// Renders the real window — toolbar, sidebar, content and inspector — into a PNG and prints the
/// geometry behind it, so the panel's top edge can be judged without Screen Recording permission.
///
/// Usage: `LayoutProbe <folder> <output-directory> [grid|detail|list|jump|marquee|sidebar|perf|dropout]`
@main
enum LayoutProbe {
    static func main() throws {
        let arguments = CommandLine.arguments
        let folder = URL(fileURLWithPath: arguments[1], isDirectory: true)
        let output = URL(fileURLWithPath: arguments[2], isDirectory: true)
        let mode = arguments.count > 3 ? arguments[3] : "grid"
        try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let browser = BrowserController()
        guard let window = browser.window else { return }
        window.setContentSize(NSSize(width: 1436, height: 730))
        window.makeKeyAndOrderFront(nil)
        window.layoutIfNeeded()
        if browser.inspectorCollapsed { browser.toggleInspector() }
        if mode == "jump" {
            try scrollJumpProbe(browser: browser, folder: folder)
            return
        }
        if mode == "marquee" {
            try marqueeProbe(browser: browser, window: window, folder: folder, output: output)
            return
        }
        if mode == "sidebar" {
            try sidebarProbe(browser: browser, window: window, folder: folder, output: output)
            return
        }
        if mode == "perf" {
            try perfProbe(browser: browser, window: window, folder: folder)
            return
        }
        if mode == "dropout" {
            let mountPoint = arguments.count > 4 ? arguments[4] : ""
            let share = arguments.count > 5 ? arguments[5] : ""
            try dropoutProbe(browser: browser, window: window, folder: folder,
                             mountPoint: mountPoint, share: share, output: output)
            return
        }
        browser.open(folder)
        spin(seconds: 20) { !browser.session.items.isEmpty }
        switch mode {
        case "detail", "single":
            guard let item = browser.session.items.first(where: {
                $0.isPhoto || $0.isNativelyPlayableVideo
            }) else {
                print("No photos or playable videos in this directory")
                return
            }
            browser.activateItem(item)
            spin(seconds: 20) { browser.singleControllerIsVisible && browser.canvas.displayedURL == item.url }
        case "list": browser.switchMode(.list)
        default: browser.switchMode(.grid)
        }
        spin(seconds: 20) { browser.gridController.thumbnails.decodedCount > 0 || mode != "grid" }
        RunLoop.main.run(until: Date().addingTimeInterval(2.0))
        window.layoutIfNeeded()
        report(browser)
        try capture(window: window, named: mode, to: output)
        print("items=\(browser.session.items.count)")
    }

    /// 「点进目录先空白，滑动一下才出来」的复现：进入 → 深滚 → 离开 → 再进入（记忆偏移）。
    static func scrollJumpProbe(browser: BrowserController, folder: URL) throws {
        let parent = folder.deletingLastPathComponent()
        browser.switchMode(.grid)
        browser.open(folder)
        spin(seconds: 20) { browser.session.directory == folder && !browser.session.items.isEmpty }
        RunLoop.main.run(until: Date().addingTimeInterval(0.8))
        reportJump("初次进入 \(folder.lastPathComponent)", browser)

        browser.gridController.scrollToOffsetForTesting(800)
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        reportJump("滚到 800", browser)

        browser.open(parent)
        spin(seconds: 20) { browser.session.directory == parent && !browser.session.items.isEmpty }
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        reportJump("回到父目录", browser)

        browser.open(folder)
        spin(seconds: 20) { browser.session.directory == folder && !browser.session.items.isEmpty }
        RunLoop.main.run(until: Date().addingTimeInterval(0.8))
        reportJump("再次进入（记忆偏移）", browser)
        if let window = browser.window {
            try capture(window: window, named: "jump-reenter",
                        to: URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true))
        }

        // 用户报告：这一步之前是空白，滑动一下才出来。修好后这里应当已经有格子、且覆盖可见范围。
        let offset = browser.gridController.collection.enclosingScrollView?.contentView.bounds.minY ?? 0
        browser.gridController.scrollToOffsetForTesting(offset + 1)
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        reportJump("滑动 1 点之后", browser)
    }

    /// 框选的复现：把真实鼠标事件喂给缩略图墙，打印每一格的坐标归属和最终选中了哪些。
    ///
    /// 用户 2026-09-15 报告：在这个目录里"从左上角第一格滑动选中，结果全都选中了；选别的又都没反应"。
    /// 框选的矩形在整面墙（集合视图）坐标里，每一格报出来的照片轮廓也必须在同一套坐标里，否则
    /// 每格都拿自己左上角附近的坐标去和整面墙比：左上角一拖全中，别处一拖全空。
    static func marqueeProbe(browser: BrowserController, window: NSWindow, folder: URL, output: URL) throws {
        browser.switchMode(.grid)
        browser.open(folder)
        spin(seconds: 30) { !browser.session.items.isEmpty }
        spin(seconds: 30) { !browser.gridController.cellIndicesForTesting.isEmpty }
        RunLoop.main.run(until: Date().addingTimeInterval(1.2))
        window.layoutIfNeeded()

        let grid = browser.gridController
        let collection = grid.collection
        guard let layout = collection.collectionViewLayout as? GridLayout else { return }
        let gap = layout.gap, area = layout.photoArea
        func tile(_ index: Int) -> CGRect {
            layout.layoutAttributesForItem(at: IndexPath(item: index, section: 0))?.frame ?? .zero
        }
        print("items=\(browser.session.items.count) columns=\(layout.columns) gap=\(gap) photoArea=\(area)")
        print("collection frame=\(collection.frame) clip=\(collection.enclosingScrollView?.contentView.bounds ?? .zero)")

        let cells = collection.visibleItems().compactMap { item -> (Int, MediaGridItem)? in
            guard let cell = item as? MediaGridItem, let path = collection.indexPath(for: cell) else { return nil }
            return (path.item, cell)
        }.sorted { $0.0 < $1.0 }
        var insideOwnTile = 0
        // 半点的容差：AppKit 把格子的 view 落在取整后的像素位置上，版面值可能差 0.1 点。
        for (index, cell) in cells where tile(index).insetBy(dx: -0.5, dy: -0.5)
            .contains(cell.photoFrameInCollection) { insideOwnTile += 1 }
        print("照片轮廓落在自己格子里的格数：\(insideOwnTile)/\(cells.count)")
        for (index, cell) in cells where index < 4
            || !tile(index).insetBy(dx: -0.5, dy: -0.5).contains(cell.photoFrameInCollection) {
            print(String(format: "  #%2d 格子=%@ 照片轮廓=%@", index,
                         NSStringFromRect(tile(index)) as NSString,
                         NSStringFromRect(cell.photoFrameInCollection) as NSString))
        }
        // 点选命中：格子正中间那个点必须落回这一格（框选起点要避开它，否则退化成点选/拖文件）。
        print("格子中心的点选命中：" + cells.prefix(6).map { index, _ in
            let hit = collection.photoHitTest?(NSPoint(x: tile(index).midX, y: tile(index).midY))
            return "#\(index)→\(hit.map(String.init) ?? "无")"
        }.joined(separator: " "))

        func drag(_ name: String, from start: NSPoint, to end: NSPoint) throws {
            grid.scrollToOffsetForTesting(0)
            browser.session.clearSelection()
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            func mouse(_ type: NSEvent.EventType, _ point: NSPoint) {
                let event = NSEvent.mouseEvent(with: type, location: collection.convert(point, to: nil),
                                               modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                               context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
                switch type {
                case .leftMouseDown: collection.mouseDown(with: event)
                case .leftMouseDragged: collection.mouseDragged(with: event)
                default: collection.mouseUp(with: event)
                }
            }
            let rect = CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                              width: abs(end.x - start.x), height: abs(end.y - start.y))
            let covered = (0..<browser.session.items.count).filter { tile($0).intersects(rect) }
            let hit = collection.photoHitTest?(start)
            print(String(format: "[%@] 起点=%@ 命中照片=%@ 矩形=%@", name as NSString,
                         NSStringFromPoint(start) as NSString,
                         (hit.map { "#\($0)" } ?? "无（留白，可起框）") as NSString,
                         NSStringFromRect(rect) as NSString))
            print("  按格子版面算，矩形该盖住：\(covered)")
            mouse(.leftMouseDown, start)
            mouse(.leftMouseDragged, end)
            mouse(.leftMouseUp, end)
            RunLoop.main.run(until: Date().addingTimeInterval(0.5))
            let selection = browser.session.selection
            print("  实际选中 \(selection.count)/\(browser.session.items.count) 项：\(Array(selection.prefix(12)))")
            try capture(window: window, named: name, to: output)
        }

        // 场景一：从左上角第一格左侧的留白起框，斜着拖过第一格的一半——只该选中第一格。
        try drag("marquee-topleft", from: NSPoint(x: gap / 2, y: gap + area * 0.25),
                 to: NSPoint(x: gap + area * 0.5, y: gap + area * 0.5))
        // 场景二：从左边留白起框，斜着拖过第四行第一格的下半部分——只该选中那一格。
        let row3 = gap + 3 * (area + gap)
        try drag("marquee-lowerrow", from: NSPoint(x: gap / 2, y: row3 - gap),
                 to: NSPoint(x: gap + area * 0.5, y: row3 + area * 0.5))
    }

    /// 性能基线：真实库上量「进目录到清单就绪」「进目录到首屏有图」「内存峰值」。
    ///
    /// 第一轮是第一次进这些目录（清单要枚举、缩略图要解码），第二轮紧接着再进一次（清单和缩略图
    /// 都可能命中本机缓存）——两个数字一起看才有意义，单看哪一个都会误判。
    static func perfProbe(browser: BrowserController, window: NSWindow, folder: URL) throws {
        browser.switchMode(.grid)
        let dirs = ((try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles])) ?? [])
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        print("== 性能基线 \(folder.path) ==")
        print("子目录 \(dirs.count) 个；起始 footprint \(Int(footprintMegabytes())) MB")
        guard !dirs.isEmpty else { return }

        func coverage(_ grid: MediaGridViewController) -> Double {
            let visible = grid.visibleIndexesForTesting
            guard !visible.isEmpty else { return 0 }
            let shown = visible.filter { grid.thumbnail(at: $0) != nil || grid.folderPreviewForTesting(at: $0) != nil }
            return Double(shown.count) / Double(visible.count)
        }

        for (round, label) in [(1, "第一次进"), (2, "紧接着再进")] {
            var listing: [Double] = [], screen: [Double] = []
            for directory in dirs.prefix(12) {
                let start = Date()
                browser.open(directory)
                guard spin(seconds: 60, until: { !browser.scanning && browser.session.directory == directory }) else {
                    print("  跳过 \(directory.lastPathComponent)：60 秒没读完")
                    continue
                }
                listing.append(Date().timeIntervalSince(start))
                let listingDone = Date()
                _ = spin(seconds: 60) { coverage(browser.gridController) >= 0.9 }
                screen.append(Date().timeIntervalSince(listingDone))
                RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            }
            func describe(_ values: [Double], _ name: String) {
                guard !values.isEmpty else { return }
                let sorted = values.sorted()
                let p50 = sorted[sorted.count / 2], p95 = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
                print(String(format: "  %@ %@：p50 %.0f 毫秒 / p95 %.0f 毫秒 / 最慢 %.0f 毫秒（%d 个目录）",
                             label as NSString, name as NSString, p50 * 1000, p95 * 1000,
                             (sorted.last ?? 0) * 1000, values.count))
            }
            describe(listing, "清单就绪")
            describe(screen, "首屏九成有图")
            print("  第\(round)轮结束 footprint \(Int(footprintMegabytes())) MB")
        }
        print("  末次状态栏：\(browser.statusTextForTesting)")
        print("  缩略图管线：\(browser.gridController.diagnosticForTesting)")
    }

    /// 掉线验收：正在浏览的共享被抽走时，界面不能卡、要如实说不可用、磁盘缓存不能跟着被清掉。
    ///
    /// 用法：`LayoutProbe <共享里的目录> <输出目录> dropout <挂载点> <共享 URL>`。
    /// 探针自己 `umount`、量主线程停顿、再挂回去——只用来回挂一个**没被占用的**共享，不动用户已有的卷。
    static func dropoutProbe(browser: BrowserController, window: NSWindow, folder: URL,
                             mountPoint: String, share: String, output: URL) throws {
        browser.switchMode(.grid)
        browser.open(folder)
        spin(seconds: 60) { !browser.session.items.isEmpty }
        spin(seconds: 60) { !browser.gridController.cellIndicesForTesting.isEmpty }
        RunLoop.main.run(until: Date().addingTimeInterval(1.5))

        let before = ThumbnailCache.shared.cachedSubtree(of: folder)
        print("浏览中：条目=\(browser.session.items.count) 磁盘缓存=\(before.count) 项 / \(before.bytes) 字节")
        print("  状态栏：\(browser.statusTextForTesting)")
        try capture(window: window, named: "dropout-1-before", to: output)

        func run(_ tool: String, _ arguments: [String]) -> Int32 {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tool)
            process.arguments = arguments
            do { try process.run() } catch { print("  \(tool) 起不来：\(error)"); return -1 }
            process.waitUntilExit()
            return process.terminationStatus
        }

        let reloadsBefore = browser.sidebarReloadCountForTesting
        let unmounted = run("/sbin/umount", [mountPoint])
        print("umount \(mountPoint) → 退出码 \(unmounted)")

        // 主线程还转不转：跑 3 秒，量最长的一次停顿。
        var worst: TimeInterval = 0
        var last = Date()
        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            let now = Date()
            worst = max(worst, now.timeIntervalSince(last) - 0.02)
            last = now
        }
        print(String(format: "掉线后主线程最大停顿 %.0f 毫秒", worst * 1000))
        print("  卸载通知让侧栏重建了 \(browser.sidebarReloadCountForTesting - reloadsBefore) 次"
              + "（0 次说明通知没到，不是处理逻辑的问题）")
        print("  掉线后：条目=\(browser.session.items.count) 空态可见=\(!browser.emptyStateHiddenForTesting)")
        print("  状态栏：\(browser.statusTextForTesting)")

        // 还能继续操作：滚动、切视图都不该崩。
        browser.gridController.scrollToOffsetForTesting(200)
        browser.switchMode(.list)
        browser.switchMode(.grid)
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        print("  滚动＋切视图后仍存活，可见格 \(browser.gridController.visibleIndexesForTesting.count) 个")
        try capture(window: window, named: "dropout-2-gone", to: output)

        let remounted = run("/sbin/mount_smbfs", [share, mountPoint])
        print("重新挂载（退出码 \(remounted)）；等应用自己从挂载通知里恢复…")
        var recovered = spin(seconds: 25) { !browser.scanning && !browser.session.items.isEmpty }
        if !recovered {
            print("  应用没有自己恢复，手动重读一次")
            browser.session.refresh(trustingCache: false)
            recovered = spin(seconds: 60) { !browser.scanning && !browser.session.items.isEmpty }
        }
        let after = ThumbnailCache.shared.cachedSubtree(of: folder)
        print("恢复后：条目=\(browser.session.items.count) 恢复=\(recovered) 监听=\(browser.watchedDirectoryForTesting?.lastPathComponent ?? "无")")
        print("  磁盘缓存=\(after.count) 项 / \(after.bytes) 字节（掉线前 \(before.count) 项 / \(before.bytes) 字节）")
        print("  状态栏：\(browser.statusTextForTesting)")
        try capture(window: window, named: "dropout-3-recovered", to: output)
    }


    /// 进程实际占用的内存（活动监视器里的那个数）。
    static func footprintMegabytes() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1024 / 1024 : -1
    }

    /// 只渲染左栏：整窗离屏图里侧栏是透明的（侧栏材质不参与 `cacheDisplay`），量不到图标颜色和
    /// 选中胶囊的形状，所以单独把 `SidebarView` 画进一张位图，并打印表格宽度与可视宽度。
    static func sidebarProbe(browser: BrowserController, window: NSWindow, folder: URL, output: URL) throws {
        browser.switchMode(.grid)
        browser.open(folder)
        spin(seconds: 20) { !browser.session.items.isEmpty }
        // 强调色胶囊只在窗口活跃时出现，所以真的把窗口激活一下再看颜色与形状。
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        window.layoutIfNeeded()
        browser.sidebar.layoutSubtreeIfNeeded()
        print("窗口 isKey=\(window.isKeyWindow)（活跃时选中胶囊才用强调色）")

        let widths = browser.sidebarWidthsForTesting
        print(String(format: "侧栏：表格宽 %.1f，可视宽 %.1f（表格更宽时行的右端圆角会被裁掉）", widths.table, widths.visible))
        if let row = browser.sidebarSelectedRowFrameForTesting {
            print(String(format: "选中行 = %@ → 右端 %.1f %@ 可视宽度 %.1f",
                         NSStringFromRect(row) as NSString, row.maxX,
                         (row.maxX <= widths.visible + 0.5 ? "整条在可视区内 ✓" : "超出可视区，高亮右端会被裁 ✗") as NSString,
                         widths.visible))
        }
        // 侧栏的材质层不参与离屏渲染（截出来是透明），所以颜色用取值验收：挂载磁盘中性灰，
        // 位置与文件夹是强调色。
        for (row, entry) in browser.sidebarRowSummariesForTesting.enumerated() where !entry.isSection {
            guard let tint = browser.sidebarIconTintForTesting(row: row) else { continue }
            let rgb = tint.usingColorSpace(.sRGB).map {
                String(format: "(%.0f, %.0f, %.0f) a=%.2f", $0.redComponent * 255, $0.greenComponent * 255,
                       $0.blueComponent * 255, $0.alphaComponent)
            } ?? "无"
            print("  第 \(row) 行 \(entry.title)：图标 \(rgb)\(entry.isVolume ? "（磁盘，应中性灰）" : "（位置/文件夹，应强调色）")")
        }

        let sidebar = browser.sidebar
        let bounds = sidebar.bounds
        // 侧栏材质（NSVisualEffectView）不参与离屏渲染，截出来是透明的，所以这里不写图片，
        // 只把几何与颜色报出来；观感要在真实窗口里看。
        _ = bounds
        print("（侧栏离屏渲染为透明，本模式只报几何与颜色；观感请在真实窗口里看）")
    }

    static func reportJump(_ label: String, _ browser: BrowserController) {
        let grid = browser.gridController
        let clip = grid.collection.enclosingScrollView?.contentView
        let offset = clip?.bounds.minY ?? -1
        let height = clip?.bounds.height ?? 0
        let maxOffset = max(0, grid.collection.frame.height - height)
        let visible = grid.visibleIndexesForTesting
        print(String(format: "[%@] 偏移=%.0f 上限=%.0f 文档高=%.0f 条目=%d 布局格=%d 实际格=%d 布局可见=%@ 实际格子=%@",
                     label as NSString, offset, maxOffset, grid.collection.frame.height,
                     grid.collection.numberOfItems(inSection: 0),
                     visible.count, grid.cellIndicesForTesting.count,
                     "\(visible.first ?? -1)...\(visible.last ?? -1)" as NSString,
                     "\(grid.cellIndicesForTesting.first ?? -1)...\(grid.cellIndicesForTesting.last ?? -1)" as NSString))
    }

    static func writeJPEG(_ url: URL) throws {
        let side = 64
        guard let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil)
        else { throw NSError(domain: "LayoutProbe", code: 1) }
        context.setFillColor(NSColor.systemTeal.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        guard let image = context.makeImage() else { throw NSError(domain: "LayoutProbe", code: 2) }
        CGImageDestinationAddImage(destination, image, nil)
        _ = CGImageDestinationFinalize(destination)
    }

    @discardableResult
    static func spin(seconds: TimeInterval, until condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    /// Top-down coordinates measured from the top of the window, so they line up with a screenshot.
    static func report(_ browser: BrowserController) {
        guard let window = browser.window, let theme = window.contentView?.superview else { return }
        let height = theme.bounds.height
        func top(_ view: NSView) -> CGFloat {
            let frame = view.convert(view.bounds, to: theme)
            return height - frame.maxY
        }
        func line(_ name: String, _ view: NSView) {
            let frame = view.convert(view.bounds, to: theme)
            print(String(format: "%-16@ top=%7.1f h=%6.1f x=%7.1f w=%7.1f safeTop=%5.1f",
                         name as NSString, height - frame.maxY, frame.height, frame.minX, frame.width,
                         view.safeAreaInsets.top))
        }
        print("== window \(Int(theme.bounds.width))×\(Int(height)) ==")
        line("contentView", window.contentView ?? theme)
        line("sidebar", browser.sidebar)
        line("contentHost", browser.contentHostForTesting)
        line("inspector", browser.inspector)
        if browser.statusBarForTesting.isHidden {
            print("statusBar hidden")
        } else {
            line("statusBar", browser.statusBarForTesting)
        }
        let controls = browser.toolbarForTesting?.items.map { $0.itemIdentifier.rawValue } ?? []
        print("toolbar=\(controls.joined(separator: ", "))")
        // The inspector's own header, so "covered" can be measured instead of guessed.
        for subview in browser.inspector.subviews.sorted(by: { top($0) < top($1) }) {
            let name = String(describing: type(of: subview))
            line("  " + name, subview)
        }
        print(String(format: "inspector top inset=%.1f (toolbar bottom=%.1f)",
                     top(browser.inspector), toolbarBottom(window: window, height: height)))
        if browser.singleControllerIsVisible {
            line("detailCanvas", browser.canvas)
            for subview in browser.singleViewSubviewsForTesting {
                print("  detail subview \(type(of: subview)) hidden=\(subview.isHidden) frame=\(subview.frame)")
            }
            print("  detail pipeline \(browser.singlePipelineStatsForTesting)")
        }
        // Every scroll view, with the inset AppKit applied for the transparent toolbar.
        func walk(_ view: NSView, depth: Int) {
            if let scroll = view as? NSScrollView {
                print(String(format: "  scroll@%d top=%6.1f h=%6.1f insets=%.1f/%.1f/%.1f/%.1f auto=%d",
                             depth, top(scroll), scroll.bounds.height,
                             scroll.contentInsets.top, scroll.contentInsets.left,
                             scroll.contentInsets.bottom, scroll.contentInsets.right,
                             scroll.automaticallyAdjustsContentInsets ? 1 : 0))
            }
            for sub in view.subviews { walk(sub, depth: depth + 1) }
        }
        walk(theme, depth: 0)
    }

    /// Bottom edge of the titlebar/toolbar band, measured from the top of the window.
    static func toolbarBottom(window: NSWindow, height: CGFloat) -> CGFloat {
        guard let theme = window.contentView?.superview else { return 0 }
        let candidates = theme.subviews.filter { String(describing: type(of: $0)).contains("Toolbar") }
        guard let band = candidates.min(by: { $0.frame.minY < $1.frame.minY }) else { return 0 }
        return height - band.frame.minY
    }

    static func capture(window: NSWindow, named name: String, to directory: URL) throws {
        guard let view = window.contentView?.superview else { return }
        let bounds = view.bounds
        let scale = window.backingScaleFactor
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil,
                                         pixelsWide: Int(bounds.width * scale),
                                         pixelsHigh: Int(bounds.height * scale),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                         isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { return }
        rep.size = bounds.size
        view.cacheDisplay(in: bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else { return }
        let url = directory.appendingPathComponent("probe-\(name).png")
        try data.write(to: url)
        print("wrote \(url.path) (\(rep.pixelsWide)×\(rep.pixelsHigh))")
    }
}
