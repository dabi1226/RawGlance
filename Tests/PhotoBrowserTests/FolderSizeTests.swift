import AppKit
import XCTest
@testable import PhotoBrowser
@testable import PhotoBrowserCore

final class FolderSizeTests: WallTestCase {
    @MainActor
    func testLargeSelectionSummaryAndCopyCannotReplaceANewerTarget() throws {
        let b = BrowserController()
        let board = NSPasteboard.withUniqueName()
        b.pathPasteboard = board
        let info = FileInfoWindowController()
        defer { info.closeForTesting(); board.releaseGlobally() }
        let date = Date()
        let files = (0..<4096).map { i in
            MediaItem(url: self.root.appendingPathComponent("file\(i).jpg", isDirectory: false), name: "file\(i).jpg",
                      kind: .image, isDirectory: false, size: 2, modified: date, created: date, fileID: 0)
        }
        let real = try XCTUnwrap(MediaEnumerator.scan(library).first(where: \.isPhoto))
        info.show(items: files, directory: root, browser: b)
        info.show(items: [real], directory: library, browser: b)
        RunLoop.main.run(until: Date().addingTimeInterval(0.12))
        XCTAssertTrue(info.windowTitleForTesting.hasPrefix(real.name))
        XCTAssertFalse(info.summaryFieldsForTesting.contains { $0.label == L("总大小") })
        info.show(items: files, directory: root, browser: b)
        XCTAssertTrue(spin { info.summaryFieldsForTesting.contains { $0.label == L("总大小") } })
        XCTAssertTrue(info.summaryFieldsForTesting.contains { $0.value.contains("8,192") || $0.value.contains("8192") })
        let urls = files.map(\.url)
        b.copyPaths(urls)
        board.clearContents()
        board.setString("new", forType: .string)
        XCTAssertTrue(spin { b.statusTextForTesting == L("剪贴板已更改，未复制") })
        XCTAssertEqual(board.string(forType: .string), "new")
        b.copyPaths(urls)
        XCTAssertTrue(spin { board.string(forType: .string)?.hasSuffix("file4095.jpg") == true })
        XCTAssertEqual(board.string(forType: .string)?.split(separator: "\n").count, 4096)
        let huge = MediaItem(url: real.url, name: real.name, kind: .image, isDirectory: false,
                             size: .max, modified: date, created: date, fileID: 0)
        info.show(items: [huge, files[0]], directory: root, browser: b)
        XCTAssertTrue(info.summaryFieldsForTesting.contains { $0.value == L("无法计算总大小") })
    }

    private func folder(_ name: String) throws -> URL {
        let url = root.appendingPathComponent(name, isDirectory: true)
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func testNestedLogicalBytesIncludeHiddenFilesButDoNotFollowLinksOrPipes() throws {
        let year = try folder("2024"), day = try folder("2024/01/02")
        let hidden = try folder("2024/.edits")
        let empty = try folder("2024/empty")
        try Data(repeating: 1, count: 517).write(to: day.appendingPathComponent("a.dng"))
        try Data(repeating: 2, count: 83).write(to: hidden.appendingPathComponent("a.xmp"))
        try Data(repeating: 3, count: 16).write(to: day.appendingPathComponent(".sidecar"))
        try fm.createSymbolicLink(at: day.appendingPathComponent("cycle"), withDestinationURL: year)
        try fm.createSymbolicLink(at: day.appendingPathComponent("outside"), withDestinationURL: library)
        XCTAssertEqual(mkfifo(day.appendingPathComponent("not-a-file.jpg").path, 0o600), 0)
        XCTAssertEqual(try FolderSize().measuring([year], shouldContinue: { true }),
                       FolderSize(files: 3, folders: 4, bytes: 616))
        XCTAssertEqual(try FolderSize().measuring([empty], shouldContinue: { true }), FolderSize())
        let missing = root.appendingPathComponent("missing", isDirectory: true)
        let partial = try FolderSize().measuring([year, missing], shouldContinue: { true })
        XCTAssertTrue(partial.isIncomplete)
        XCTAssertEqual(partial.bytes, 616)
    }

    func testBulkAndFallbackStopBeforeTheNextRequest() throws {
        for unavailable in [false, true] {
            var calls = 0
            var active = true
            XCTAssertThrowsError(try MediaEnumerator.sizeEntries(in: library, shouldContinue: { active },
                readBatch: { fd, attrs, buffer, size in
                    calls += 1
                    active = false
                    if unavailable { errno = ENOTSUP; return -1 }
                    return getattrlistbulk(fd, &attrs, buffer, size, 0)
                }, visit: { _ in XCTFail("不应再处理取消后返回的条目") })) { XCTAssertTrue($0 is CancellationError) }
            XCTAssertEqual(calls, 1, "关闭时已有的批次可以返回，不能再枚举下一批")
        }
        XCTAssertThrowsError(try FolderSize().measuring([library], shouldContinue: { false })) {
            XCTAssertTrue($0 is CancellationError)
        }
    }

    func testNonBulkFolderEntriesSkipLinksAndStopOnCancellation() throws {
        let dir = try folder("fallback")
        try Data(repeating: 0, count: 31).write(to: dir.appendingPathComponent(".hidden"))
        try fm.createSymbolicLink(at: dir.appendingPathComponent("other"), withDestinationURL: library)
        _ = try folder("fallback/child")
        let unsupported: MediaEnumerator.BatchReader = { _, _, _, _ in errno = ENOTSUP; return -1 }
        var files: [Int64] = [], folders: [String] = []
        try MediaEnumerator.sizeEntries(in: dir, shouldContinue: { true }, readBatch: unsupported) {
            switch $0 {
            case .file(let length): files.append(length)
            case .folder(let name): folders.append(name)
            case .unreadable: XCTFail("fixture is readable")
            }
        }
        XCTAssertEqual(files, [31])
        XCTAssertEqual(folders, ["child"])
        var visited = 0
        XCTAssertThrowsError(try MediaEnumerator.sizeEntries(in: dir, shouldContinue: { visited == 0 },
            readBatch: unsupported, visit: { _ in visited += 1 })) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(visited, 1)
    }

    @MainActor
    func testMixedSelectionIncludesEachSubtreeAndTheLooseFile() throws {
        let first = try folder("Pair/A/nested"), second = try folder("Pair/B")
        let parent = second.deletingLastPathComponent()
        for (dir, length) in [(first, 355), (second, 207), (parent, 46)] {
            try Data(repeating: 0, count: length).write(to: dir.appendingPathComponent("x.txt"))
        }
        let browser = BrowserController()
        let info = FileInfoWindowController()
        defer { info.closeForTesting(); browser.window?.orderOut(nil) }
        browser.session.load(parent)
        XCTAssertTrue(spin { !browser.session.isLoading })
        info.show(items: browser.session.items, directory: parent, browser: browser)
        XCTAssertTrue(spin { !info.measuringForTesting })
        let fields = Dictionary(uniqueKeysWithValues: info.summaryFieldsForTesting)
        XCTAssertEqual(fields["总大小"], "608 字节")
        XCTAssertEqual(fields["包含"], "3 个文件、3 个文件夹")
        XCTAssertEqual(fields["所选项目"], "1 个其他文件 · 2 个文件夹")
    }

    @MainActor
    func testNetworkScanIsOptInAndSwitchStartsBeforeOldReadReturns() throws {
        let browser = BrowserController()
        let info = FileInfoWindowController()
        let old = try folder("slow"), next = try folder("new")
        let gate = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var started: [String] = []
        var oldCancelled = false
        defer { gate.signal(); info.closeForTesting(); browser.window?.orderOut(nil) }
        info.measureFolders = { _, roots, active, progress in
            let isOld = roots.first == old
            lock.withLock { started.append(roots[0].lastPathComponent) }
            if isOld {
                progress(FolderSize(files: 42, bytes: 321))
                _ = gate.wait(timeout: .now() + 8)
                lock.withLock { oldCancelled = !active() }
                // Simulate a late progress callback and final result after cancellation.
                progress(FolderSize(files: 99, bytes: 99))
                return FolderSize(files: 100, bytes: 765)
            }
            return FolderSize(files: 2, bytes: 222)
        }
        info.showCurrentDirectory(old, items: [], volume: .network, browser: browser)
        XCTAssertFalse(info.measuringForTesting)
        XCTAssertEqual(lock.withLock { started }, [])
        XCTAssertEqual(info.sizeButtonForTesting?.title, "计算总大小")
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: info.summaryFieldsForTesting)["大小"], "")
        info.sizeButtonForTesting?.performClick(nil)
        XCTAssertTrue(spin { Dictionary(uniqueKeysWithValues: info.summaryFieldsForTesting)["包含"] == "42 个文件" })
        info.showCurrentDirectory(next, items: [], volume: .network, browser: browser)
        XCTAssertTrue(spin(seconds: 2) { !info.measuringForTesting && lock.withLock { started == ["slow", "new"] } })
        gate.signal()
        XCTAssertTrue(spin { lock.withLock { oldCancelled } })
        RunLoop.main.run(until: Date().addingTimeInterval(0.06))
        let fields = Dictionary(uniqueKeysWithValues: info.summaryFieldsForTesting)
        XCTAssertTrue(fields["大小"]?.contains("222 字节") == true, "\(fields)")
        XCTAssertEqual(fields["包含"], "2 个文件")
        XCTAssertTrue(info.sizeButtonForTesting?.isHidden == true)
        info.showCurrentDirectory(old, items: [], volume: .network, browser: browser)
        XCTAssertFalse(info.measuringForTesting, "完成后不能把上一次的主动计算带到下次")
    }

    @MainActor
    func testClosingStoppingAndSwitchingToFileInvalidateTheReader() throws {
        let browser = BrowserController()
        let info = FileInfoWindowController()
        let file = try XCTUnwrap(MediaEnumerator.scan(library).first { $0.name == "ignored.txt" })
        defer { info.closeForTesting(); browser.window?.orderOut(nil) }
        for action in ["close", "stop", "file"] {
            let lock = NSLock()
            let gate = DispatchSemaphore(value: 0)
            var started = false, cancelled = false
            info.measureFolders = { _, _, active, _ in
                lock.withLock { started = true }
                _ = gate.wait(timeout: .now() + 5)
                lock.withLock { cancelled = !active() }
                return FolderSize(files: 100, bytes: 999)
            }
            info.showCurrentDirectory(library, items: [], volume: .removable, browser: browser)
            XCTAssertTrue(spin(seconds: 2) { lock.withLock { started } })
            switch action {
            case "close": info.closeForTesting()
            case "stop": info.sizeButtonForTesting?.performClick(nil)
            default: info.show(items: [file], directory: library, browser: browser)
            }
            gate.signal()
            XCTAssertTrue(spin(seconds: 2) { lock.withLock { cancelled } }, action)
            XCTAssertFalse(info.measuringForTesting)
            info.showCurrentDirectory(library, items: [], volume: .network, browser: browser)
            XCTAssertFalse(info.measuringForTesting)
            XCTAssertEqual(info.sizeButtonForTesting?.title, "计算总大小")
        }
    }

    @MainActor
    func testMissingDirectoryDoesNotReportZeroAndCanRetry() throws {
        let browser = BrowserController()
        let info = FileInfoWindowController()
        let missing = root.appendingPathComponent("late", isDirectory: true)
        defer { info.closeForTesting(); browser.window?.orderOut(nil) }
        info.showCurrentDirectory(missing, items: [], volume: .local, browser: browser)
        XCTAssertTrue(spin { !info.measuringForTesting })
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: info.summaryFieldsForTesting)["大小"], "无法读取目录内容")
        XCTAssertEqual(info.sizeButtonForTesting?.title, "重试")
        _ = try folder("late")
        info.sizeButtonForTesting?.performClick(nil)
        XCTAssertTrue(spin { !info.measuringForTesting })
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: info.summaryFieldsForTesting)["大小"], "0 字节")
        try Data([1]).write(to: missing.appendingPathComponent("x.txt"))
        info.showCurrentDirectory(missing, items: [], volume: .local, browser: browser)
        XCTAssertTrue(spin { !info.measuringForTesting })
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: info.summaryFieldsForTesting)["大小"], "1 字节")
    }

    @MainActor
    func testTwoDrainingNetworkReadsCannotBlockLocalInfo() throws {
        let browser = BrowserController()
        let info = FileInfoWindowController()
        let a = try folder("a"), b = try folder("b"), local = try folder("local")
        let gate = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var waiting = 0
        defer { gate.signal(); gate.signal(); info.closeForTesting(); browser.window?.orderOut(nil) }
        info.measureFolders = { _, roots, active, _ in
            if roots.first == local { return FolderSize(files: 1, bytes: 123) }
            lock.withLock { waiting += 1 }
            _ = gate.wait(timeout: .now() + 8)
            if !active() { throw CancellationError() }
            return FolderSize()
        }
        // A remote child can appear under a parent whose own volume is local.
        browser.session.mountedNetworkPaths = { [a.path, b.path] }
        info.showCurrentDirectory(a, items: [], volume: .local, browser: browser)
        XCTAssertFalse(info.measuringForTesting)
        info.sizeButtonForTesting?.performClick(nil)
        XCTAssertTrue(spin(seconds: 2) { lock.withLock { waiting == 1 } })
        info.showCurrentDirectory(b, items: [], volume: .network, browser: browser)
        XCTAssertTrue(spin(seconds: 2) { lock.withLock { waiting == 2 } })
        info.showCurrentDirectory(local, items: [], volume: .local, browser: browser)
        XCTAssertTrue(spin(seconds: 2) { !info.measuringForTesting })
        XCTAssertTrue(Dictionary(uniqueKeysWithValues: info.summaryFieldsForTesting)["大小"]?.contains("123 字节") == true)
    }
}
