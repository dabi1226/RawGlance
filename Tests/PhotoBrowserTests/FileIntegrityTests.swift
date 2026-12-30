import XCTest
import AppKit
@testable import PhotoBrowser
@testable import PhotoBrowserCore

/// 每条用例只使用自己的临时目录。主动在进度回调里交换路径，避免计时竞争。
final class FileIntegrityTests: XCTestCase {
    private let manager = FileManager.default
    private var root: URL!
    private var target: URL!

    override func setUpWithError() throws {
        root = manager.temporaryDirectory.appendingPathComponent("RawGlance-file-\(UUID())", isDirectory: true)
        target = root.appendingPathComponent("目标", isDirectory: true)
        try manager.createDirectory(at: target, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root { try manager.removeItem(at: root) }
    }

    private func file(_ name: String, _ text: String = "source") throws -> URL {
        let url = root.appendingPathComponent(name)
        try Data(text.utf8).write(to: url, options: .withoutOverwriting)
        return url
    }

    private func selection(_ url: URL) throws -> MediaItem {
        try XCTUnwrap(MediaEnumerator.scan(root).first { $0.name == url.lastPathComponent })
    }

    func testZeroIdentityNeverAuthorizesRemovalAndTrashMustBePrivate() {
        var a = stat()
        a.st_dev = 19
        a.st_mode = S_IFDIR | 0o700
        a.st_uid = geteuid()
        XCTAssertFalse(FileOperations.sameObject(a, a))
        a.st_ino = 42
        XCTAssertTrue(FileOperations.sameObject(a, a))
        XCTAssertTrue(FileOperations.isPrivateTrash(a))
        var b = a
        b.st_dev += 1
        XCTAssertFalse(FileOperations.sameObject(a, b))
        b = a
        b.st_uid &+= 1
        XCTAssertFalse(FileOperations.isPrivateTrash(b))
        b = a
        b.st_mode |= 0o010
        XCTAssertFalse(FileOperations.isPrivateTrash(b))
        b.st_mode = S_IFREG | 0o600
        XCTAssertFalse(FileOperations.sameObject(a, b))
        XCTAssertFalse(FileOperations.isPrivateTrash(b))
    }

    func testCancellationAfterFirstSourceRemovalRetainsAllVerifiedDestinations() throws {
        let source = root.appendingPathComponent("album", isDirectory: true)
        let destination = target.appendingPathComponent("album", isDirectory: true)
        try manager.createDirectory(at: source, withIntermediateDirectories: false)
        let originals = ["a.dng": Data([1, 2]), "b.jpg": Data([3]), "c.xmp": Data([4, 5])]
        for (name, bytes) in originals { try bytes.write(to: source.appendingPathComponent(name)) }
        var removed = 0
        XCTAssertThrowsError(try FileOperations.copyTree(source, to: destination, removeSource: true,
            cancelled: { removed > 0 }, onSourceRemoval: { removed += 1 }, progress: { _,_,_ in }))
        XCTAssertEqual(removed, 1)
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: source.path).count, 2)
        for (name, bytes) in originals {
            XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent(name)), bytes)
        }
    }

    func testClipboardKeepsOriginalVersionAndNewPasteboardOwner() throws {
        let a = try selection(file("A.jpg"))
        let b = try selection(file("B.jpg"))
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let clipboard = FileClipboard(pasteboard: pasteboard)
        XCTAssertTrue(clipboard.cut(items: [a, b]))
        let pending = clipboard.pending
        XCTAssertEqual(pending.items, [a, b])
        clipboard.didMove([a.url], from: pending.changeCount)
        XCTAssertEqual(clipboard.pending.items, [b])
        XCTAssertTrue(clipboard.pending.move)
        let version = clipboard.pending.changeCount
        pasteboard.clearContents()
        pasteboard.writeObjects([a.url as NSURL])
        clipboard.didMove([b.url], from: version)
        XCTAssertEqual(clipboard.pending.urls.map(\.path), [a.url.path])
        XCTAssertTrue(clipboard.pending.items.isEmpty)
        XCTAssertFalse(clipboard.pending.move)
    }

    func testCheckingPasteAvailabilityDoesNotFetchPromisedFileURLs() throws {
        final class Provider: NSObject, NSPasteboardItemDataProvider {
            var reads = 0
            func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem,
                            provideDataForType type: NSPasteboard.PasteboardType) {
                reads += 1
                item.setString("file:///example.jpg", forType: type)
            }
        }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let clipboard = FileClipboard(pasteboard: board)
        let provider = Provider()
        let item = NSPasteboardItem()
        XCTAssertTrue(item.setDataProvider(provider, forTypes: [.fileURL]))
        XCTAssertTrue(board.writeObjects([item]))
        for _ in 0..<10 { XCTAssertFalse(clipboard.isEmpty) }
        XCTAssertEqual(provider.reads, 0)
        XCTAssertEqual(clipboard.pending.urls.first?.path, "/example.jpg")
        XCTAssertEqual(provider.reads, 1)
    }

    func testReplacedSelectionCannotBeDeletedMovedCopiedOrRenamed() throws {
        let source = try file("A.jpg")
        let selected = try selection(source)
        let later = Data("另一张新照片".utf8)
        try later.write(to: source, options: .atomic)
        XCTAssertThrowsError(try FileOperations.remove(source, expected: selected) { _ in })
        XCTAssertThrowsError(try FileOperations.rename(selected, to: root.appendingPathComponent("改名.jpg")))
        for move in [true, false] {
            XCTAssertThrowsError(try FileOperations.transfer(source, to: target, move: move,
                                                              expected: selected) { _, _, _ in })
        }
        XCTAssertEqual(try Data(contentsOf: source), later)
        XCTAssertTrue(try manager.contentsOfDirectory(atPath: target.path).isEmpty)
    }

    func testBatchTargetAcceptsOwnChangesButNeverFollowsAReplacement() throws {
        let picked = try selection(target)
        let batch = FileOperations.TransferTarget(expected: picked)
        let first = try file("A.jpg")
        let second = try file("B.jpg")
        let third = try file("C.jpg")
        for source in [first, second] {
            _ = try FileOperations.transfer(source, to: target, move: false, targetFolder: batch) { _, _, _ in }
        }
        let previous = root.appendingPathComponent("Previous", isDirectory: true)
        try manager.moveItem(at: target, to: previous)
        try manager.createDirectory(at: target, withIntermediateDirectories: false)
        for operation in [batch, FileOperations.TransferTarget(expected: picked)] {
            for move in [false, true] {
                XCTAssertThrowsError(try FileOperations.transfer(third, to: target, move: move,
                    targetFolder: operation) { _, _, _ in })
                XCTAssertEqual(try Data(contentsOf: third), Data("source".utf8))
                XCTAssertTrue(try manager.contentsOfDirectory(atPath: target.path).isEmpty)
            }
        }
        XCTAssertEqual(Set(try manager.contentsOfDirectory(atPath: previous.path)), ["A.jpg", "B.jpg"])
    }

    func testCancellationDuringConflictNumberingDoesNotTouchAnyNamesake() throws {
        let source = try file("Burst.jpg")
        for i in 1...12 {
            let name = i == 1 ? "Burst.jpg" : "Burst \(i).jpg"
            try Data([UInt8(i)]).write(to: target.appendingPathComponent(name))
        }
        var probes = 0
        XCTAssertThrowsError(try FileOperations.trash(source, trashDirectory: target, cancelled: {
            probes += 1
            return probes >= 3
        })) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(probes, 3)
        XCTAssertEqual(try Data(contentsOf: source), Data("source".utf8))
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: target.path).count, 12)
        for i in 1...12 {
            let name = i == 1 ? "Burst.jpg" : "Burst \(i).jpg"
            XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent(name)), Data([UInt8(i)]))
        }
    }

    func testReplacingACopySourceWithAPipeDoesNotStrandTheFileQueue() throws {
        let source = try file("source.jpg")
        let saved = root.appendingPathComponent("original.jpg")
        let final = target.appendingPathComponent("source.jpg")
        let finished = expectation(description: "特殊文件必须立即拒绝")
        DispatchQueue.global().async {
            defer { finished.fulfill() }
            do {
                try FileOperations.copyTree(source, to: final, removeSource: true) { _, done, _ in
                    guard done == 0 else { return }
                    do { try FileManager.default.moveItem(at: source, to: saved) }
                    catch { XCTFail(error.localizedDescription) }
                    XCTAssertEqual(mkfifo(source.path, 0o600), 0)
                }
                XCTFail("不可提交替换后的管道")
            } catch { XCTAssertTrue(FileManager.default.fileExists(atPath: saved.path)) }
        }
        if XCTWaiter.wait(for: [finished], timeout: 1) != .completed {
            // 即使旧实现回归，也释放测试中等候连接的读端。
            let writer = Darwin.open(source.path, O_RDWR | O_NONBLOCK)
            if writer >= 0 { close(writer) }
            XCTFail("源被换成命名管道时不能卡住")
        }
        XCTAssertEqual(try Data(contentsOf: saved), Data("source".utf8))
        XCTAssertTrue(try manager.contentsOfDirectory(atPath: target.path).isEmpty)
    }

    func testExclusiveRenameAndMoveRespectExistingAndDanglingNames() throws {
        let source = try file("旅行.jpg")
        let selected = try selection(source)
        let existing = try file("另一个.jpg", "keep")
        XCTAssertThrowsError(try FileOperations.rename(selected, to: existing))
        XCTAssertEqual(try Data(contentsOf: existing), Data("keep".utf8))
        let dangling = target.appendingPathComponent("旅行.jpg")
        try manager.createSymbolicLink(atPath: dangling.path, withDestinationPath: "missing")
        let moved = try FileOperations.transfer(source, to: target, move: true, expected: selected) { _, _, _ in }
        XCTAssertEqual(moved.lastPathComponent, "旅行 2.jpg")
        XCTAssertEqual(try manager.destinationOfSymbolicLink(atPath: dangling.path), "missing")
        XCTAssertEqual(try Data(contentsOf: moved), Data("source".utf8))
        XCTAssertFalse(manager.fileExists(atPath: source.path))
    }

    func testLateDestinationCollisionKeepsTheNewFileAndTheSource() throws {
        let source = try file("A.jpg")
        let final = target.appendingPathComponent("A.jpg")
        let competitor = Data("别人写入的文件".utf8)
        XCTAssertThrowsError(try FileOperations.copyTree(source, to: final, removeSource: true) { _, bytes, _ in
            if bytes > 0 {
                XCTAssertFalse(self.manager.fileExists(atPath: final.path), "未完成的副本不能占用最终名称")
                do { try competitor.write(to: final, options: .withoutOverwriting) }
                catch { XCTFail(error.localizedDescription) }
            }
        })
        XCTAssertEqual(try Data(contentsOf: source), Data("source".utf8))
        XCTAssertEqual(try Data(contentsOf: final), competitor)
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: target.path), ["A.jpg"])
    }

    func testExclusiveCopyRejectsLateNamesAndDanglingLinks() throws {
        let source = try file("风景.ARW")
        let dest = target.appendingPathComponent(source.lastPathComponent)
        for link in [false, true] {
            var claimed = false
            XCTAssertThrowsError(try FileOperations.copyTree(source, to: dest, removeSource: false,
                                                             publication: .exclusiveCreate) { _, bytes, _ in
                guard bytes == 0, !claimed else { return }
                do {
                    if link {
                        try self.manager.createSymbolicLink(atPath: dest.path, withDestinationPath: "missing")
                    } else {
                        try Data("先到的文件".utf8).write(to: dest, options: .withoutOverwriting)
                    }
                    claimed = true
                } catch { XCTFail(error.localizedDescription) }
            })
            XCTAssertTrue(claimed)
            if link {
                XCTAssertEqual(try manager.destinationOfSymbolicLink(atPath: dest.path), "missing")
                XCTAssertFalse(manager.fileExists(atPath: target.appendingPathComponent("missing").path))
            } else {
                XCTAssertEqual(try Data(contentsOf: dest), Data("先到的文件".utf8))
            }
            try manager.removeItem(at: dest)
        }
        XCTAssertEqual(try Data(contentsOf: source), Data("source".utf8))
    }

    func testExclusiveCopyCancellationRemovesOwnPartialButNeverAReplacement() throws {
        let source = try file("a.dng")
        let bytes = Data(repeating: 0x25, count: 4 * 1024 * 1024 + 29)
        try bytes.write(to: source)
        let dest = target.appendingPathComponent(source.lastPathComponent)
        let replacement = Data("keep".utf8)
        for replace in [false, true] {
            var stop = false
            XCTAssertThrowsError(try FileOperations.copyTree(source, to: dest, removeSource: false,
                publication: .exclusiveCreate, cancelled: { stop }) { _, done, total in
                guard done > 0 else { return }
                XCTAssertLessThan(done, total)
                XCTAssertTrue(self.manager.fileExists(atPath: dest.path))
                if replace {
                    do { try replacement.write(to: dest, options: .atomic) }
                    catch { XCTFail(error.localizedDescription) }
                }
                stop = true
            }) { XCTAssertTrue($0 is CancellationError) }
            XCTAssertTrue(stop)
            XCTAssertEqual(try Data(contentsOf: source), bytes)
            if replace {
                XCTAssertEqual(try Data(contentsOf: dest), replacement)
            } else {
                XCTAssertEqual(try manager.contentsOfDirectory(atPath: target.path), [])
            }
        }
    }

    func testExclusiveCopyChecksBothNamesBeforeReportingSuccess() throws {
        let source = try file("a.dng")
        let dest = target.appendingPathComponent(source.lastPathComponent)
        let replacement = Data("other!".utf8) // Same byte count as the original.
        for changeSource in [true, false] {
            try Data("source".utf8).write(to: source)
            XCTAssertThrowsError(try FileOperations.copyTree(source, to: dest, removeSource: false,
                                                             publication: .exclusiveCreate) { _, done, _ in
                guard done > 0 else { return }
                do { try replacement.write(to: changeSource ? source : dest, options: .atomic) }
                catch { XCTFail(error.localizedDescription) }
            })
            XCTAssertEqual(try Data(contentsOf: source), changeSource ? replacement : Data("source".utf8))
            if changeSource {
                XCTAssertEqual(try manager.contentsOfDirectory(atPath: target.path), [])
            } else {
                XCTAssertEqual(try Data(contentsOf: dest), replacement)
            }
        }
    }

    func testExclusiveCopyPreservesDatesWithoutRestampingAnotherFile() throws {
        let originalDate = Date(timeIntervalSince1970: 1_780_000_000.25)
        let otherDate = originalDate.addingTimeInterval(3600)
        let source = try file("lake.dng")
        try manager.setAttributes([.modificationDate: originalDate], ofItemAtPath: source.path)
        func modified(_ file: URL) throws -> Date {
            try XCTUnwrap(manager.attributesOfItem(atPath: file.path)[.modificationDate] as? Date)
        }
        let normal = target.appendingPathComponent("normal.dng")
        try FileOperations.copyTree(source, to: normal, removeSource: false,
                                    publication: .exclusiveCreate) { _, _, _ in }
        XCTAssertEqual(try Data(contentsOf: normal), Data("source".utf8))
        XCTAssertEqual(try modified(normal), originalDate)

        let changed = target.appendingPathComponent("changed.dng")
        XCTAssertThrowsError(try FileOperations.copyTree(source, to: changed, removeSource: false,
                                                         publication: .exclusiveCreate) { _, done, _ in
            guard done > 0 else { return }
            do {
                try Data("other!".utf8).write(to: changed, options: .atomic)
                try self.manager.setAttributes([.modificationDate: otherDate], ofItemAtPath: changed.path)
            } catch { XCTFail(error.localizedDescription) }
        })
        XCTAssertEqual(try modified(changed), otherDate)
        XCTAssertEqual(try modified(source), originalDate)
    }

    func testMoveNeverUsesTheVisibleExclusiveCopyPath() throws {
        let source = try file("a.dng")
        let dest = target.appendingPathComponent(source.lastPathComponent)
        var checked = false
        try FileOperations.copyTree(source, to: dest, removeSource: true,
                                    publication: .exclusiveCreate) { _, done, _ in
            if done > 0 {
                checked = true
                XCTAssertFalse(self.manager.fileExists(atPath: dest.path))
            }
        }
        XCTAssertTrue(checked)
        XCTAssertFalse(manager.fileExists(atPath: source.path))
        XCTAssertEqual(try Data(contentsOf: dest), Data("source".utf8))
    }

    func testSuccessfulCopyThenRemovalPublishesCompleteFile() throws {
        let source = try file("A.jpg")
        let final = target.appendingPathComponent("A.jpg")
        let original = try Data(contentsOf: source)
        try FileOperations.copyTree(source, to: final, removeSource: true) { _, bytes, _ in
            if bytes > 0 { XCTAssertFalse(self.manager.fileExists(atPath: final.path)) }
        }
        XCTAssertFalse(manager.fileExists(atPath: source.path))
        XCTAssertEqual(try Data(contentsOf: final), original)
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: target.path), ["A.jpg"])
    }

    func testMoveKeepsOriginalWhenTheStagedBytesChangeWithoutChangingLength() throws {
        let source = try file("frame.raw", "123456")
        let final = target.appendingPathComponent("frame.raw")
        var corrupted = false
        XCTAssertThrowsError(try FileOperations.copyTree(source, to: final, removeSource: true) { _, done, _ in
            guard done == 6, !corrupted else { return }
            do {
                let paths = try self.manager.contentsOfDirectory(at: self.target, includingPropertiesForKeys: nil)
                let stage = try XCTUnwrap(paths.first { $0.pathExtension == "part" })
                let handle = try FileHandle(forWritingTo: stage)
                try handle.write(contentsOf: Data("654321".utf8))
                try handle.close()
                corrupted = true
            } catch { XCTFail(error.localizedDescription) }
        }) { XCTAssertEqual($0.localizedDescription, L("目标文件校验失败")) }
        XCTAssertTrue(corrupted)
        XCTAssertEqual(try Data(contentsOf: source), Data("123456".utf8))
        XCTAssertTrue(try manager.contentsOfDirectory(atPath: target.path).isEmpty)
    }

    func testVerifiedMoveHandlesEmptyFileAndPartialFinalChunk() throws {
        let album = root.appendingPathComponent("Cards", isDirectory: true)
        let placed = target.appendingPathComponent("Cards", isDirectory: true)
        try manager.createDirectory(at: album, withIntermediateDirectories: false)
        let data = Data(repeating: 11, count: 8 * 1024 * 1024) + Data([0, 1, 2])
        try data.write(to: album.appendingPathComponent("clip.mov"))
        try Data().write(to: album.appendingPathComponent("empty"))
        try FileOperations.copyTree(album, to: placed, removeSource: true) { _, _, _ in }
        XCTAssertFalse(manager.fileExists(atPath: album.path))
        XCTAssertEqual(try Data(contentsOf: placed.appendingPathComponent("clip.mov")), data)
        XCTAssertTrue(try Data(contentsOf: placed.appendingPathComponent("empty")).isEmpty)
    }

    func testRecursiveDeleteKeepsAReplacedChildAndDoesNotFollowLinks() throws {
        let outside = try file("保留.jpg")
        let link = target.appendingPathComponent("链接")
        try manager.createSymbolicLink(at: link, withDestinationURL: outside)
        try FileOperations.remove(link) { _ in }
        XCTAssertTrue(manager.fileExists(atPath: outside.path))
        let photos = ["1.jpg", "2.jpg"].map { target.appendingPathComponent($0) }
        for url in photos { try Data([1]).write(to: url) }
        var changed: URL?
        XCTAssertThrowsError(try FileOperations.remove(target, onRemoval: {
            guard changed == nil, let next = photos.first(where: { self.manager.fileExists(atPath: $0.path) }) else { return }
            changed = next
            do { try Data([2, 3]).write(to: next, options: .atomic) }
            catch { XCTFail(error.localizedDescription) }
        }) { _ in })
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(changed)), Data([2, 3]))
    }

    func testMovingAFilePreservesItsExtendedData() throws {
        let source = try file("tagged.jpg")
        let key = "io.github.dabi1226.RawGlance.test-tag"
        let tag = Data("purple".utf8)
        let result = tag.withUnsafeBytes { setxattr(source.path, key, $0.baseAddress, $0.count, 0, 0) }
        XCTAssertEqual(result, 0)
        let final = target.appendingPathComponent(source.lastPathComponent)
        try FileOperations.copyTree(source, to: final, removeSource: true) { _, _, _ in }
        XCTAssertFalse(manager.fileExists(atPath: source.path))
        var copied = Data(count: tag.count)
        let size = copied.withUnsafeMutableBytes { getxattr(final.path, key, $0.baseAddress, $0.count, 0, 0) }
        XCTAssertEqual(size, tag.count)
        XCTAssertEqual(copied, tag)
    }

    func testLocalBulkIdentityAndPrivateCopyPermissions() throws {
        let source = try file("private.jpg")
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: source.path)
        let selected = try selection(source)
        let inode = try XCTUnwrap(manager.attributesOfItem(atPath: source.path)[.systemFileNumber] as? NSNumber)
        XCTAssertNotEqual(selected.fileID, 0)
        XCTAssertEqual(selected.fileID, inode.uint64Value)
        let copy = try FileOperations.transfer(source, to: target, move: false, expected: selected) { _, _, _ in }
        let mode = try XCTUnwrap(manager.attributesOfItem(atPath: copy.path)[.posixPermissions] as? NSNumber)
        XCTAssertEqual(mode.intValue & 0o777, 0o600)

        // Same path and timestamps but a different file ID must never authorize removal.
        let stale = MediaItem(url: source, name: selected.name, kind: selected.kind, isDirectory: false,
                              size: selected.size, modified: selected.modified, created: selected.created,
                              fileID: selected.fileID &+ 1)
        XCTAssertThrowsError(try FileOperations.remove(source, expected: stale) { _ in })
        XCTAssertTrue(manager.fileExists(atPath: source.path))
    }

    func testBatchRejectsDuplicateOrOverlappingRoots() throws {
        let parent = try XCTUnwrap(target)
        let child = parent.appendingPathComponent("child.mov")
        XCTAssertThrowsError(try FileOperations.validateBatch([parent, child]))
        XCTAssertThrowsError(try FileOperations.validateBatch([child, child]))
        XCTAssertNoThrow(try FileOperations.validateBatch([parent, root.appendingPathComponent("目标2")]))
    }
}

/// Exercise undo/redo in a private sandbox without the system trash or pasteboard.
final class FileUndoTests: XCTestCase {
    private let fm = FileManager.default
    private let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("RawGlance-undo-\(UUID())", isDirectory: true)
    private lazy var fakeTrash = root.appendingPathComponent("Trash", isDirectory: true)
    private lazy var folder = root.appendingPathComponent("Target", isDirectory: true)
    private lazy var ops = FileOperations(trashDirectory: fakeTrash)

    override func setUpWithError() throws {
        for directory in [root, folder, fakeTrash] {
            try fm.createDirectory(at: directory, withIntermediateDirectories: false,
                                   attributes: [.posixPermissions: 0o700])
        }
    }

    override func tearDownWithError() throws {
        try fm.removeItem(at: root)
    }

    private func result(_ start: (@escaping (FileOperations.Outcome) -> Void) -> Void) throws -> FileOperations.Outcome {
        let finished = expectation(description: "本地文件任务完成")
        var value: FileOperations.Outcome?
        start { value = $0; finished.fulfill() }
        wait(for: [finished], timeout: 5)
        return try XCTUnwrap(value)
    }

    private func perform(_ job: FileOperations.Job, _ urls: [URL]) throws -> FileOperations.Outcome {
        try result { ops.run(job, urls: urls, progress: { _ in }, completion: $0) }
    }

    private func reverse(_ prior: FileOperations.Outcome) throws -> FileOperations.Outcome {
        XCTAssertFalse(prior.reversals.isEmpty)
        return try result { ops.reverse(prior.reversals, progress: { _ in }, completion: $0) }
    }

    private func assertRefused(_ outcome: FileOperations.Outcome) {
        XCTAssertTrue(outcome.done.isEmpty)
        XCTAssertEqual(outcome.failed.count, 1)
        XCTAssertTrue(outcome.reversals.isEmpty)
    }

    func testCaseOnlyRenameUndoAndRedoKeepIdentityAndOriginalContents() throws {
        let source = root.appendingPathComponent("photo.JpG")
        let renamed = root.appendingPathComponent("PHOTO.jpg")
        let bytes = Data([3, 1, 4])
        try bytes.write(to: source)
        let item = try XCTUnwrap(MediaEnumerator.scan(root).first { $0.name == source.lastPathComponent })
        let action = try FileOperations.rename(item, to: renamed)
        func check(_ name: String) throws {
            let photos = try MediaEnumerator.scan(root).filter(\.isPhoto)
            XCTAssertEqual(photos.map(\.name), [name])
            let file = try XCTUnwrap(photos.first)
            XCTAssertEqual(file.fileID, item.fileID)
            XCTAssertEqual(try Data(contentsOf: file.url), bytes)
        }
        try check(renamed.lastPathComponent)
        let undo = try result { ops.reverse([action], progress: { _ in }, completion: $0) }
        XCTAssertTrue(undo.failed.isEmpty)
        try check(source.lastPathComponent)
        let redo = try reverse(undo)
        XCTAssertTrue(redo.failed.isEmpty)
        try check(renamed.lastPathComponent)
    }

    func testTrashCollisionAndOccupiedRestoreCanBeRetried() throws {
        let original = root.appendingPathComponent("旅行.jpg")
        let existing = fakeTrash.appendingPathComponent("旅行.jpg")
        let moved = fakeTrash.appendingPathComponent("旅行 2.jpg")
        try Data([1]).write(to: original)
        try Data([2]).write(to: existing)
        let trash = try perform(.trash, [original])
        XCTAssertEqual(trash.done, [original])
        XCTAssertEqual(trash.reversals.map(\.source.path), [moved.path])
        XCTAssertFalse(fm.fileExists(atPath: original.path))

        try Data([3]).write(to: original, options: .withoutOverwriting)
        assertRefused(try reverse(trash))
        XCTAssertEqual(try Data(contentsOf: original), Data([3]))
        XCTAssertEqual(try Data(contentsOf: moved), Data([1]))
        try fm.moveItem(at: original, to: root.appendingPathComponent("保留.jpg"))
        let undo = try reverse(trash)
        XCTAssertTrue(undo.failed.isEmpty)
        XCTAssertEqual(try Data(contentsOf: original), Data([1]))
        XCTAssertFalse(fm.fileExists(atPath: moved.path))
        XCTAssertTrue(try reverse(undo).failed.isEmpty)
        XCTAssertFalse(fm.fileExists(atPath: original.path))
        XCTAssertEqual(try Data(contentsOf: moved), Data([1]))
        XCTAssertEqual(try Data(contentsOf: existing), Data([2]))
    }

    func testMoveAndCopyUndoRedoUseActualDestinationAndLeaveNamesakesAlone() throws {
        for move in [true, false] {
            let stem = move ? "move" : "copy"
            let original = root.appendingPathComponent("\(stem).jpg")
            let existing = folder.appendingPathComponent(original.lastPathComponent)
            let placed = folder.appendingPathComponent("\(stem) 2.jpg")
            try Data([1]).write(to: original)
            try Data([2]).write(to: existing)
            let paste = try perform(.transfer(destination: folder, move: move), [original])
            XCTAssertEqual(paste.done, [original])
            XCTAssertEqual(paste.reversals.map(\.source.path), [placed.path])
            XCTAssertEqual(fm.fileExists(atPath: original.path), !move)
            XCTAssertEqual(try Data(contentsOf: placed), Data([1]))
            let undo = try reverse(paste)
            XCTAssertTrue(undo.failed.isEmpty)
            XCTAssertFalse(fm.fileExists(atPath: placed.path))
            XCTAssertEqual(try Data(contentsOf: original), Data([1]))
            if !move {
                XCTAssertEqual(undo.reversals.first?.source.deletingLastPathComponent().path, fakeTrash.path)
                // Redo must restore the saved copy, even if the original changes.
                try Data([3]).write(to: original, options: .atomic)
            }
            let redo = try reverse(undo)
            XCTAssertTrue(redo.failed.isEmpty)
            XCTAssertEqual(try Data(contentsOf: placed), Data([1]))
            XCTAssertEqual(try Data(contentsOf: existing), Data([2]))
            if move { XCTAssertFalse(fm.fileExists(atPath: original.path)) }
            else { XCTAssertEqual(try Data(contentsOf: original), Data([3])) }
        }
    }

    func testUndoRejectsReplacedTrashEntryAndModifiedCopy() throws {
        let original = root.appendingPathComponent("A.jpg")
        let trashed = fakeTrash.appendingPathComponent(original.lastPathComponent)
        try Data([1]).write(to: original)
        let trash = try perform(.trash, [original])
        XCTAssertEqual(trash.reversals.map(\.source.path), [trashed.path])
        try Data([2]).write(to: trashed, options: .atomic)
        assertRefused(try reverse(trash))
        XCTAssertEqual(try Data(contentsOf: trashed), Data([2]))
        XCTAssertFalse(fm.fileExists(atPath: original.path))

        try Data([3]).write(to: original, options: .withoutOverwriting)
        let copy = try perform(.transfer(destination: folder, move: false), [original])
        let placed = folder.appendingPathComponent(original.lastPathComponent)
        let handle = try FileHandle(forWritingTo: placed)
        try handle.write(contentsOf: Data([4, 5]))
        try handle.close()
        assertRefused(try reverse(copy))
        XCTAssertEqual(try Data(contentsOf: placed), Data([4, 5]))
        XCTAssertEqual(try Data(contentsOf: original), Data([3]))
    }

    func testUndoRejectsReplacedParentEvenWhenMovedFileIsUnchanged() throws {
        let original = root.appendingPathComponent("A.jpg")
        let placed = folder.appendingPathComponent(original.lastPathComponent)
        let previous = root.appendingPathComponent("Previous", isDirectory: true)
        try Data([1]).write(to: original)
        let move = try perform(.transfer(destination: folder, move: true), [original])
        try fm.moveItem(at: folder, to: previous)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        try fm.moveItem(at: previous.appendingPathComponent(original.lastPathComponent), to: placed)
        assertRefused(try reverse(move))
        XCTAssertEqual(try Data(contentsOf: placed), Data([1]))
        XCTAssertFalse(fm.fileExists(atPath: original.path))
    }

    func testUndoRejectsNewFilesInsideCopiedSubfolder() throws {
        let album = root.appendingPathComponent("Album", isDirectory: true)
        try fm.createDirectory(at: album.appendingPathComponent("Day"), withIntermediateDirectories: true)
        try Data([1]).write(to: album.appendingPathComponent("Day/old.jpg"))
        let copy = try perform(.transfer(destination: folder, move: false), [album])
        let copied = folder.appendingPathComponent("Album/Day")
        try Data([2]).write(to: copied.appendingPathComponent("new.jpg"))
        assertRefused(try reverse(copy))
        XCTAssertEqual(try Data(contentsOf: copied.appendingPathComponent("old.jpg")), Data([1]))
        XCTAssertEqual(try Data(contentsOf: copied.appendingPathComponent("new.jpg")), Data([2]))
    }

    func testCopyOfNestedFolderCanBeUndoneAndRedoneButNeverPermanentlyDeleted() throws {
        let album = root.appendingPathComponent("Album", isDirectory: true)
        try fm.createDirectory(at: album.appendingPathComponent("Day"), withIntermediateDirectories: true)
        let original = album.appendingPathComponent("Day/A.jpg")
        let duplicate = folder.appendingPathComponent("Album/Day/A.jpg")
        try Data([42]).write(to: original)
        let copy = try perform(.transfer(destination: folder, move: false), [album])
        XCTAssertTrue(copy.failed.isEmpty)
        // 让模拟废纸篓不可用，撤销拷贝不得直接删除文件夹。
        try fm.removeItem(at: fakeTrash)
        assertRefused(try reverse(copy))
        XCTAssertEqual(try Data(contentsOf: duplicate), Data([42]))
        try fm.createDirectory(at: fakeTrash, withIntermediateDirectories: false)
        let undo = try reverse(copy)
        XCTAssertTrue(undo.failed.isEmpty)
        XCTAssertFalse(fm.fileExists(atPath: duplicate.path))
        XCTAssertEqual(try Data(contentsOf: original), Data([42]))
        XCTAssertTrue(try reverse(undo).failed.isEmpty)
        XCTAssertEqual(try Data(contentsOf: duplicate), Data([42]))
    }

    func testPartialBatchRegistersOnlySuccessfulTransfers() throws {
        let source = root.appendingPathComponent("local.jpg")
        let missing = root.appendingPathComponent("gone.jpg")
        let placed = folder.appendingPathComponent(source.lastPathComponent)
        try Data([1]).write(to: source)
        let move = try perform(.transfer(destination: folder, move: true), [missing, source])
        XCTAssertEqual(move.done, [source])
        XCTAssertEqual(move.failed.count, 1)
        XCTAssertEqual(move.reversals.map(\.source.path), [placed.path])
        let undo = try reverse(move)
        XCTAssertTrue(undo.failed.isEmpty)
        XCTAssertEqual(undo.reversals.map(\.source.path), [source.path])
        XCTAssertEqual(try Data(contentsOf: source), Data([1]))
        XCTAssertFalse(fm.fileExists(atPath: placed.path))
        XCTAssertFalse(fm.fileExists(atPath: missing.path))
    }
}

/// Let AppKit dispatch the keys. Only this window's private fixtures can be file targets.
final class FileHistoryIntegrationTests: WallTestCase {
    /// 不向系统发送鼠标拖动，不使用通用剪贴板，测试期间其他窗口不能接收样本。
    final class TestDrag: NSObject, NSDraggingInfo {
        var draggingDestinationWindow: NSWindow?
        var draggingSourceOperationMask: NSDragOperation = [.copy, .move]
        var draggingLocation: NSPoint = .zero
        var draggedImageLocation: NSPoint = .zero
        var draggedImage: NSImage? { nil }
        let draggingPasteboard = NSPasteboard.withUniqueName()
        var draggingSource: Any?
        var draggingSequenceNumber = 1
        func slideDraggedImage(to screenPoint: NSPoint) {}
        var draggingFormation: NSDraggingFormation = .none
        var animatesToDestination = false
        var numberOfValidItemsForDrop = 0
        func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions = [], for view: NSView?,
                                    classes classArray: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
                                    using block: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
        var springLoadingHighlight: NSSpringLoadingHighlight { .none }
        func resetSpringLoading() {}
    }

    private lazy var fakeTrash = root.appendingPathComponent("Trash", isDirectory: true)
    private lazy var operations = FileOperations(trashDirectory: fakeTrash)

    @MainActor
    private func withBrowser(_ body: (BrowserController, FileClipboard) throws -> Void) throws {
        try fm.createDirectory(at: fakeTrash, withIntermediateDirectories: false)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let clipboard = FileClipboard(pasteboard: board)
        // XCTest 宿主经常不是前台应用。注入本地窗口，保留真实 responder 和菜单路由，
        // 既不抢用户焦点，也不把测试按键发给别的程序。
        weak var commandWindow: NSWindow?
        let browser = BrowserController(fileOperations: operations, fileClipboard: clipboard,
                                        commandWindow: { commandWindow })
        let window = try XCTUnwrap(browser.window)
        commandWindow = window
        let previousMenu = NSApp.mainMenu
        let previousWindowsMenu = NSApp.windowsMenu
        NSApp.mainMenu = AppMenus.make(browser: browser)
        defer {
            window.orderOut(nil)
            NSApp.mainMenu = previousMenu
            NSApp.windowsMenu = previousWindowsMenu
        }
        window.makeKeyAndOrderFront(nil)
        browser.open(library)
        XCTAssertTrue(spin { !browser.session.isLoading && !browser.session.items.isEmpty })
        browser.session.select(index: try XCTUnwrap(browser.session.items.firstIndex { $0.name == "Photo1.jpg" }))
        XCTAssertTrue(window.makeFirstResponder(browser.gridController.collection))
        try body(browser, clipboard)
    }

    @MainActor
    private func press(_ key: String, code: UInt16, in browser: BrowserController,
                       flags: NSEvent.ModifierFlags = .command, repeated: Bool = false,
                       editor: NSTextView? = nil) throws {
        let window = try XCTUnwrap(browser.window)
        guard editor.map({ window.firstResponder === $0 && browser.activeTextEditor === $0 }) ?? browser.hasFileFocus else {
            return XCTFail("按键前焦点已离开测试视图")
        }
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: key, charactersIgnoringModifiers: key, isARepeat: repeated, keyCode: code))
        if flags == [.command, .shift], key == "z" {
            // 直接构造的 NSEvent 无法区分 ⌘Z 与 ⇧⌘Z（performKeyEquivalent
            // 会返回 true 却指向灰掉的撤销项）。显式匹配修饰键、菜单项并执行，
            // 重做后同样逐项比对磁盘内容。物理组合键另在隔离窗口验证。
            let edit = try XCTUnwrap(NSApp.mainMenu?.items.first { $0.submenu?.title == L("编辑") }?.submenu)
            edit.update()
            let index = try XCTUnwrap(edit.items.firstIndex {
                $0.keyEquivalent == key && $0.keyEquivalentModifierMask == flags
            })
            XCTAssertEqual(edit.items[index].action, #selector(BrowserController.redoFileOperation))
            XCTAssertTrue(edit.items[index].isEnabled)
            edit.performActionForItem(at: index)
        } else if !repeated && flags.contains(.command) && editor == nil {
            let menu = try XCTUnwrap(NSApp.mainMenu)
            XCTAssertTrue(menu.performKeyEquivalent(with: event), "未分派快捷键 \(key) / \(code)")
        } else {
            NSApp.sendEvent(event)
        }
        XCTAssertTrue(spin(seconds: 3) {
            !operations.isRunning && !operations.hasPendingWrites && !browser.session.isLoading
        })
    }

    @MainActor
    func testTrashUndoRedoKeysRestorePhotoAndNonemptyFolder() throws {
        let photo = try Data(contentsOf: library.appendingPathComponent("Photo1.jpg"))
        let child = try writeJPEG(library.appendingPathComponent("folder.jpg/child.jpg"), width: 20, height: 20)
        let nested = try Data(contentsOf: child)
        try withBrowser { browser, _ in
            let folder = try XCTUnwrap(browser.session.items.firstIndex { $0.name == "folder.jpg" })
            browser.session.select(index: folder, toggling: true)
            @MainActor func check(trashed: Bool) throws {
                let current = trashed ? fakeTrash : library!
                let other = trashed ? library! : fakeTrash
                for name in ["Photo1.jpg", "folder.jpg"] {
                    XCTAssertFalse(fm.fileExists(atPath: other.appendingPathComponent(name).path))
                    XCTAssertEqual(browser.session.items.contains { $0.name == name }, !trashed)
                }
                XCTAssertEqual(try Data(contentsOf: current.appendingPathComponent("Photo1.jpg")), photo)
                XCTAssertEqual(try Data(contentsOf: current.appendingPathComponent("folder.jpg/child.jpg")), nested)
            }
            // 直接调用菜单的 keyEquivalent 接口需传 NSBackspaceCharacter。
            // 物理退格事件的 U+007F 编码在 FileShortcutTests 及下面的拦截用例覆盖。
            try press("\u{8}", code: 51, in: browser)
            try check(trashed: true)
            try press("z", code: 6, in: browser)
            try check(trashed: false)
            // 与注册的菜单项一致，Shift 单独放在修饰键里。
            try press("z", code: 6, in: browser, flags: [.command, .shift])
            try check(trashed: true)
            browser.putBackLastTrash()
            XCTAssertTrue(spin { !self.operations.hasPendingWrites && !browser.scanning })
            try check(trashed: false)
        }
    }

    @MainActor
    func testTrashingInDetailNeverArmsSidecarOrFolderForTheNextCommand() throws {
        let album = root.appendingPathComponent("Album", isDirectory: true)
        let subfolder = album.appendingPathComponent("Keep", isDirectory: true)
        try fm.createDirectory(at: subfolder, withIntermediateDirectories: true)
        let child = try writeJPEG(subfolder.appendingPathComponent("keep.jpg"), width: 32, height: 32)
        let first = try writeJPEG(album.appendingPathComponent("1.jpg"), width: 32, height: 32)
        let second = try writeJPEG(album.appendingPathComponent("2.jpg"), width: 32, height: 32)
        let sidecar = album.appendingPathComponent("1.xmp")
        try Data([7]).write(to: sidecar)
        try withBrowser { browser, _ in
            browser.open(album)
            XCTAssertTrue(spin { !browser.scanning })
            browser.session.select(first)
            browser.openItem()
            try press("\u{8}", code: 51, in: browser)
            XCTAssertTrue(browser.singleControllerIsVisible)
            XCTAssertEqual(browser.deletionTargets, [second])
            XCTAssertTrue(spin { browser.canvas.displayedURL == second })
            try press("\u{8}", code: 51, in: browser)
            XCTAssertTrue(browser.gridControllerIsVisible)
            XCTAssertTrue(browser.deletionTargets.isEmpty)
            XCTAssertTrue(browser.gridController.collection.selectionIndexPaths.isEmpty)
            XCTAssertFalse(browser.validateMenuItem(NSMenuItem(title: "",
                action: #selector(BrowserController.moveFocusedSelectionToTrash), keyEquivalent: "")))
            XCTAssertEqual(try Data(contentsOf: sidecar), Data([7]))
            XCTAssertTrue(fm.fileExists(atPath: child.path))
            XCTAssertEqual(Set(try fm.contentsOfDirectory(atPath: fakeTrash.path)), ["1.jpg", "2.jpg"])
            browser.putBackLastTrash()
            XCTAssertTrue(spin { !self.operations.hasPendingWrites && !browser.scanning })
            XCTAssertTrue(fm.fileExists(atPath: second.path))
            XCTAssertTrue(browser.deletionTargets.isEmpty)
        }
    }

    @MainActor
    func testListTrashAndPutBackAnimateRowsWithoutMovingTheViewport() throws {
        try XCTSkipIf(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        try withBrowser { browser, _ in
            browser.switchMode(.list)
            let table = browser.listController.table
            let session = browser.session
            let first = try XCTUnwrap(session.selection.first)
            let next = try XCTUnwrap(session.item(at: first + 1))
            browser.window?.layoutIfNeeded()
            let viewport = browser.listController.scrollOffsetForTesting
            let count = table.numberOfRows
            let row = try XCTUnwrap(table.rowView(atRow: first + 1, makeIfNecessary: true))
            XCTAssertTrue(spin { row.layer?.presentation() != nil }, "等首帧真正提交后再观察行位移")
            let layer = try XCTUnwrap(row.layer)
            let start = row.frame.minY
            let end = table.rect(ofRow: first).minY
            func inMotion() -> Bool {
                guard let y = layer.presentation()?.frame.minY else { return false }
                return y > end + 0.25 && y < start - 0.25
            }
            browser.moveToTrash()
            XCTAssertTrue(spin(seconds: 1) { table.numberOfRows == count - 1 && inMotion() })
            XCTAssertEqual(browser.listController.scrollOffsetForTesting, viewport)
            XCTAssertEqual(session.currentURL, next.url)
            XCTAssertEqual(table.selectedRowIndexes, session.selection)
            XCTAssertTrue(spin { !self.operations.hasPendingWrites && !browser.scanning &&
                abs((layer.presentation()?.frame.minY ?? -1000) - end) < 0.01 })
            browser.putBackLastTrash()
            XCTAssertTrue(spin(seconds: 1) { table.numberOfRows == count && inMotion() })
            XCTAssertTrue(spin { !self.operations.hasPendingWrites && !browser.scanning &&
                abs((layer.presentation()?.frame.minY ?? -1000) - start) < 0.01 })
            XCTAssertEqual(browser.listController.scrollOffsetForTesting, viewport)
            XCTAssertEqual(session.currentURL, next.url)
            XCTAssertEqual(table.selectedRowIndexes, session.selection)
        }
    }

    @MainActor
    func testListCanRemoveDisjointRowsThenImmediatelyUndoAndNavigate() throws {
        try withBrowser { browser, _ in
            browser.switchMode(.list)
            let table = browser.listController.table
            let session = browser.session
            let original = session.items.map(\.url)
            session.setSelection(IndexSet([2, 4, 6]))
            browser.moveToTrash()
            XCTAssertTrue(spin { !self.operations.hasPendingWrites && !browser.scanning })
            XCTAssertEqual(table.numberOfRows, original.count - 3)
            XCTAssertEqual(session.currentURL, original[3])
            browser.putBackLastTrash()
            XCTAssertTrue(spin { !self.operations.hasPendingWrites && !browser.scanning })
            XCTAssertEqual(session.items.map(\.url), original)
            XCTAssertEqual(table.numberOfRows, original.count)
            XCTAssertEqual(session.currentURL, original[3])
            browser.open(self.root)
            XCTAssertTrue(spin { !browser.scanning })
            RunLoop.main.run(until: Date().addingTimeInterval(0.28))
            XCTAssertEqual(table.numberOfRows, session.items.count)
            XCTAssertTrue(table.selectedRowIndexes.isEmpty)
            XCTAssertTrue(browser.deletionTargets.isEmpty)
        }
    }

    @MainActor
    func testDeletingInDetailReusesThePreparedNextPhotoImmediately() throws {
        try withBrowser { browser, _ in
            browser.openSelection()
            let current = browser.index
            let next = try XCTUnwrap(browser.session.item(at: current + 1))
            XCTAssertTrue(spin {
                browser.detailTransitionForTesting == nil && browser.pipeline.cachedPreview(index: current + 1) != nil
            })
            let prepared = try XCTUnwrap(browser.pipeline.cachedPreview(index: current + 1))
            browser.moveToTrash()
            XCTAssertTrue(spin { !operations.hasPendingWrites && browser.session.currentURL == next.url })
            XCTAssertTrue(browser.canvas.displayedImage === prepared.image)
            XCTAssertTrue(browser.pipeline.cachedPreview(index: current) === prepared)
            XCTAssertEqual(browser.deletionTargets, [next.url])
            XCTAssertTrue(spin { !browser.scanning })
        }
    }

    @MainActor
    func testDetailAfterDeletionRevealsOnlyTheNewPhotoAndPagingCancelsTheEffect() throws {
        try XCTSkipIf(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        try withBrowser { browser, _ in
            browser.openSelection()
            let first = try XCTUnwrap(browser.session.currentURL)
            XCTAssertTrue(spin { browser.canvas.displayedURL == first && browser.detailTransitionForTesting == nil })
            let before = browser.canvas.bounds
            browser.moveToTrash()
            XCTAssertTrue(spin(seconds: 2) {
                guard !self.operations.hasPendingWrites, browser.session.currentURL != first,
                      let scale = browser.canvas.arrivalScaleForTesting else { return false }
                return scale >= 0.985 && scale < 1
            })
            XCTAssertEqual(browser.canvas.displayedURL, browser.session.currentURL)
            XCTAssertEqual(browser.canvas.bounds, before)
            XCTAssertEqual(browser.canvas.zoom, 1)
            browser.step(1)
            XCTAssertNil(browser.canvas.arrivalScaleForTesting)
            XCTAssertTrue(spin { browser.canvas.displayedURL == browser.session.currentURL })
            XCTAssertEqual(browser.deletionTargets, [try XCTUnwrap(browser.canvas.displayedURL)])
        }
    }

    @MainActor
    func testPermanentDeletionSheetNamesFoldersAndDefaultsToCancel() throws {
        let folder = library.appendingPathComponent("folder.jpg", isDirectory: true)
        let hidden = try writeJPEG(folder.appendingPathComponent(".hidden.jpg"), width: 30, height: 30)
        let bytes = try Data(contentsOf: hidden)
        try withBrowser { browser, _ in
            let window = try XCTUnwrap(browser.window)
            let source = try XCTUnwrap(browser.session.currentURL)
            let folderIndex = try XCTUnwrap(browser.session.index(of: folder))
            let photoIndex = try XCTUnwrap(browser.session.index(of: source))
            @MainActor func views(_ view: NSView) -> [NSView] {
                [view] + view.subviews.flatMap { views($0) }
            }
            for selection: IndexSet in [[folderIndex], [folderIndex, photoIndex], [photoIndex]] {
                browser.session.setSelection(selection)
                browser.deletePermanently()
                XCTAssertTrue(spin(seconds: 2) { window.attachedSheet?.defaultButtonCell != nil })
                let sheet = try XCTUnwrap(window.attachedSheet)
                let controls = views(try XCTUnwrap(sheet.contentView))
                let labels = controls.compactMap { ($0 as? NSTextField)?.stringValue }.joined(separator: "\n")
                let warning = L("所选文件夹中的所有内容都会一并删除，包括子文件夹和隐藏文件。")
                XCTAssertEqual(labels.contains(warning), selection.contains(folderIndex))
                if selection == [folderIndex] {
                    XCTAssertTrue(labels.contains(L("永久删除文件夹「%@」？", "folder.jpg")))
                }
                let remove = try XCTUnwrap(controls.compactMap { $0 as? NSButton }.first { $0.hasDestructiveAction })
                XCTAssertTrue(remove.keyEquivalent.isEmpty)
                XCTAssertEqual(sheet.defaultButtonCell?.title, L("取消"))
                XCTAssertFalse(browser.hasFileFocus)
                let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: sheet.windowNumber, context: nil,
                    characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
                NSApp.sendEvent(escape)
                XCTAssertTrue(spin(seconds: 2) { window.attachedSheet == nil && !operations.hasPendingWrites })
                XCTAssertEqual(try Data(contentsOf: hidden), bytes)
                XCTAssertTrue(fm.fileExists(atPath: source.path))
            }
        }
    }

    @MainActor
    func testNameSheetsSelectTheStemAndProtectChangedExtensionsAndHiddenNames() throws {
        let image = try writeJPEG(library.appendingPathComponent("山⛰️.日出.JPG"), width: 32, height: 32)
        let contents = try Data(contentsOf: image)
        try withBrowser { browser, _ in
            let window = try XCTUnwrap(browser.window)
            let session = browser.session
            @MainActor func edit(_ expected: String, proposed: String?, warning: Bool) throws {
                XCTAssertTrue(spin(seconds: 2) { window.attachedSheet?.firstResponder is NSTextView })
                let sheet = try XCTUnwrap(window.attachedSheet)
                let editor = try XCTUnwrap(sheet.firstResponder as? NSTextView)
                XCTAssertEqual((editor.string as NSString).substring(with: editor.selectedRange()), expected)
                XCTAssertFalse(browser.hasFileFocus)
                if let proposed {
                    editor.selectAll(nil)
                    editor.insertText(proposed, replacementRange: editor.selectedRange())
                    sheet.makeFirstResponder(nil)
                }
                window.endSheet(sheet, returnCode: proposed == nil ? .alertSecondButtonReturn : .alertFirstButtonReturn)
                if warning {
                    XCTAssertTrue(spin(seconds: 2) { window.attachedSheet != nil && window.attachedSheet !== sheet })
                    let confirm = try XCTUnwrap(window.attachedSheet)
                    XCTAssertEqual(confirm.defaultButtonCell?.title, L("取消"))
                    let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: confirm.windowNumber, context: nil,
                        characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
                    NSApp.sendEvent(escape)
                }
                XCTAssertTrue(spin { window.attachedSheet == nil && !self.operations.hasPendingWrites && !browser.scanning })
            }
            session.select(image)
            browser.renameSelection()
            try edit("山⛰️.日出", proposed: "new.dng", warning: true)
            XCTAssertEqual(try Data(contentsOf: image), contents)
            session.select(library.appendingPathComponent("folder.jpg", isDirectory: true))
            browser.renameSelection()
            try edit("folder.jpg", proposed: nil, warning: false)
            browser.newFolder()
            try edit(L("未命名文件夹"), proposed: ".hidden", warning: true)
            XCTAssertFalse(fm.fileExists(atPath: library.appendingPathComponent(".hidden").path))
            session.select(image)
            browser.renameSelection()
            try edit("山⛰️.日出", proposed: "Sunrise.jpg", warning: false)
            let new = library.appendingPathComponent("Sunrise.jpg")
            XCTAssertTrue(spin { session.currentURL == new })
            XCTAssertEqual(try Data(contentsOf: new), contents)
        }
    }

    @MainActor
    func testRenamingFromMultiSelectionTracksIdentityAcrossUndoRedoAndOccupiedName() throws {
        try withBrowser { browser, _ in
            let session = browser.session
            let original = try XCTUnwrap(session.current)
            let first = original.url
            let bytes = try Data(contentsOf: first)
            let second = library.appendingPathComponent("Photo3.jpg")
            let renamed = library.appendingPathComponent("保留 001.jpg")
            session.select(index: try XCTUnwrap(session.index(of: second)), toggling: true)
            browser.activateItem(original)
            session.renameInBackground(original, to: renamed.lastPathComponent)
            XCTAssertTrue(spin { !self.operations.hasPendingWrites && !browser.scanning })
            XCTAssertEqual(browser.deletionTargets, [renamed])
            XCTAssertEqual(try Data(contentsOf: renamed), bytes)
            try Data([9]).write(to: first, options: .withoutOverwriting)
            try press("z", code: 6, in: browser)
            XCTAssertEqual(try Data(contentsOf: first), Data([9]))
            XCTAssertEqual(try Data(contentsOf: renamed), bytes)
            XCTAssertEqual(browser.deletionTargets, [renamed])
            try fm.removeItem(at: first)
            try press("z", code: 6, in: browser)
            XCTAssertEqual(browser.deletionTargets, [first])
            XCTAssertEqual(try Data(contentsOf: first), bytes)
            try press("z", code: 6, in: browser, flags: [.command, .shift])
            XCTAssertEqual(browser.deletionTargets, [renamed])
            browser.goBack()
            XCTAssertEqual(Set(browser.deletionTargets), [renamed, second])
        }
    }

    @MainActor
    func testNewFolderHistoryUsesActualNameAndNeverRemovesChangedContents() throws {
        let existing = library.appendingPathComponent("Picks", isDirectory: true)
        let created = library.appendingPathComponent("Picks 2", isDirectory: true)
        try fm.createDirectory(at: existing, withIntermediateDirectories: false)
        try withBrowser { browser, _ in
            let session = browser.session
            let original = try XCTUnwrap(session.current)
            session.renameInBackground(original, to: "hero.jpg")
            XCTAssertTrue(spin { !self.operations.hasPendingWrites && !browser.scanning })
            session.createFolderInBackground(named: "Picks", in: library)
            XCTAssertTrue(spin { !self.operations.hasPendingWrites && !browser.scanning })
            XCTAssertTrue(fm.fileExists(atPath: created.path))
            let hidden = created.appendingPathComponent(".keep")
            try Data([1, 7]).write(to: hidden)
            try press("z", code: 6, in: browser)
            XCTAssertEqual(try Data(contentsOf: hidden), Data([1, 7]))
            XCTAssertTrue(try fm.contentsOfDirectory(atPath: fakeTrash.path).isEmpty)
            try fm.removeItem(at: hidden)
            try press("z", code: 6, in: browser)
            XCTAssertFalse(fm.fileExists(atPath: created.path))
            XCTAssertTrue(fm.fileExists(atPath: existing.path))
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: fakeTrash.path), ["Picks 2"])
            XCTAssertEqual(session.current?.name, "hero.jpg")
            try press("z", code: 6, in: browser)
            XCTAssertEqual(session.currentURL, original.url)
            try press("z", code: 6, in: browser, flags: [.command, .shift])
            try press("z", code: 6, in: browser, flags: [.command, .shift])
            XCTAssertTrue(fm.fileExists(atPath: created.path))
            XCTAssertTrue(fm.fileExists(atPath: existing.path))
            XCTAssertEqual(session.current?.name, "hero.jpg")
        }
    }

    @MainActor
    func testReplacingANewEmptyFolderRefusesUndoAndANewEditClearsRedo() throws {
        try withBrowser { browser, _ in
            let s = browser.session
            let original = try XCTUnwrap(s.current)
            s.renameInBackground(original, to: "A.jpg")
            XCTAssertTrue(spin { !self.operations.hasPendingWrites && !browser.scanning })
            s.renameInBackground(try XCTUnwrap(s.current), to: "B.jpg")
            XCTAssertTrue(spin { !self.operations.hasPendingWrites && !browser.scanning })
            try press("z", code: 6, in: browser)
            XCTAssertEqual(s.current?.name, "A.jpg")
            let folder = library.appendingPathComponent("Album", isDirectory: true)
            s.createFolderInBackground(named: "Album", in: library)
            XCTAssertTrue(spin { !self.operations.hasPendingWrites && !browser.scanning })
            XCTAssertFalse(browser.validateMenuItem(NSMenuItem(title: "",
                action: #selector(BrowserController.redoFileOperation), keyEquivalent: "")))
            try fm.moveItem(at: folder, to: root.appendingPathComponent("Retained"))
            try fm.createDirectory(at: folder, withIntermediateDirectories: false)
            try press("z", code: 6, in: browser)
            XCTAssertTrue(fm.fileExists(atPath: folder.path))
            XCTAssertTrue(try fm.contentsOfDirectory(atPath: fakeTrash.path).isEmpty)
        }
    }

    @MainActor
    func testBareBackspaceRepeatedCommandAndTextEditingLeavePhotoAlone() throws {
        try withBrowser { browser, _ in
            let photo = try XCTUnwrap(browser.session.currentURL)
            let original = try Data(contentsOf: photo)
            try press("\u{7f}", code: 51, in: browser, flags: [])
            try press("\u{7f}", code: 51, in: browser, repeated: true)
            let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 180, height: 32))
            editor.string = "Photo"
            let window = try XCTUnwrap(browser.window)
            window.contentView?.addSubview(editor)
            XCTAssertTrue(window.makeFirstResponder(editor))
            try press("\u{7f}", code: 51, in: browser, editor: editor)
            XCTAssertEqual(browser.session.currentURL, photo)
            XCTAssertEqual(try Data(contentsOf: photo), original)
            XCTAssertTrue(try fm.contentsOfDirectory(atPath: fakeTrash.path).isEmpty)
        }
    }

    @MainActor
    func testInvalidDragDestinationsAndModifierChangesReuseOnlyTheCurrentPayload() throws {
        try withBrowser { browser, _ in
            let info = TestDrag()
            defer { info.draggingPasteboard.releaseGlobally() }
            info.draggingDestinationWindow = browser.window
            var reads = 0
            let receiver = MediaDropReceiver { board in
                reads += 1
                return MediaDrag.read(board)
            }
            let folder = try XCTUnwrap(browser.session.items.first(where: \.isDirectory))
            let urls = (0..<2000).map { library.appendingPathComponent("\($0).jpg", isDirectory: false) }
            XCTAssertTrue(MediaDrag.write(urls, to: info.draggingPasteboard))
            for i in 0..<120 {
                info.draggingSourceOperationMask = i.isMultiple(of: 3) ? .move : .copy
                XCTAssertEqual(receiver.validate(info, browser: browser, over: folder), info.draggingSourceOperationMask)
                XCTAssertEqual(receiver.validate(info, browser: browser, over: nil), [])
                XCTAssertEqual(receiver.validate(info, browser: browser, over: browser.session.current), [])
            }
            XCTAssertEqual(reads, 1)
            XCTAssertFalse(receiver.accept(info, browser: browser, over: folder))
            XCTAssertEqual(receiver.validate(info, browser: browser, over: nil), [])
            XCTAssertEqual(reads, 2)
            info.draggingSequenceNumber += 1
            XCTAssertEqual(receiver.validate(info, browser: browser, over: folder), .copy)
            XCTAssertEqual(reads, 3)
            info.draggingPasteboard.clearContents()
            info.draggingPasteboard.setString("text", forType: .string)
            XCTAssertEqual(receiver.validate(info, browser: browser, over: folder), [])
            XCTAssertEqual(receiver.validate(info, browser: browser, over: nil), [])
            XCTAssertEqual(reads, 4)
            XCTAssertFalse(receiver.accept(info, browser: browser, over: folder))
        }
    }

    @MainActor
    func testDropRequiresTheLastAdvertisedDestinationSourceOperationAndIdleWindow() throws {
        try withBrowser { browser, _ in
            let info = TestDrag()
            defer { info.draggingPasteboard.releaseGlobally() }
            info.draggingDestinationWindow = browser.window
            let receiver = browser.gridController.collection.dropReceiver
            let source = try XCTUnwrap(browser.session.current)
            let folder = try XCTUnwrap(browser.session.items.first(where: \.isDirectory))
            XCTAssertTrue(MediaDrag.write([source.url], to: info.draggingPasteboard))
            XCTAssertFalse(receiver.accept(info, browser: browser, over: folder), "未经验证不得写入")
            XCTAssertEqual(receiver.validate(info, browser: browser, over: folder), .copy)
            XCTAssertFalse(receiver.accept(info, browser: browser, over: nil), "不能回退到当前目录")
            XCTAssertEqual(receiver.validate(info, browser: browser, over: folder), .copy)
            info.draggingSourceOperationMask = .move
            XCTAssertFalse(receiver.accept(info, browser: browser, over: folder))
            XCTAssertEqual(receiver.validate(info, browser: browser, over: folder), .move)
            info.draggingSequenceNumber += 1
            XCTAssertFalse(receiver.accept(info, browser: browser, over: folder))
            info.draggingSourceOperationMask = .copy
            XCTAssertEqual(receiver.validate(info, browser: browser, over: folder), .copy)
            info.draggingDestinationWindow = nil
            XCTAssertFalse(receiver.accept(info, browser: browser, over: folder))
            info.draggingDestinationWindow = browser.window
            XCTAssertEqual(receiver.validate(info, browser: browser, over: folder), .copy)
            XCTAssertTrue(MediaDrag.write([source.url], to: info.draggingPasteboard))
            XCTAssertFalse(receiver.accept(info, browser: browser, over: folder))
            XCTAssertEqual(receiver.validate(info, browser: browser, over: folder), .copy)
            let gate = DispatchSemaphore(value: 0)
            operations.performEdit({ _ = gate.wait(timeout: .now() + 2) }, completion: { _ in })
            XCTAssertFalse(receiver.accept(info, browser: browser, over: folder))
            XCTAssertEqual(receiver.validate(info, browser: browser, over: folder), [])
            gate.signal()
            XCTAssertTrue(spin { !operations.hasPendingWrites })
            XCTAssertTrue(try fm.contentsOfDirectory(atPath: folder.url.path).isEmpty)
            XCTAssertTrue(fm.fileExists(atPath: source.url.path))
        }
    }

    @MainActor
    func testListDropUsesOriginalSelectionAfterFocusChangeAndReportsDestination() throws {
        try withBrowser { browser, _ in
            browser.switchMode(.list)
            let list = browser.listController, table = list.table
            let session = browser.session
            let info = TestDrag()
            defer { info.draggingPasteboard.releaseGlobally() }
            info.draggingDestinationWindow = browser.window
            let source = try XCTUnwrap(session.current)
            let row = try XCTUnwrap(session.items.firstIndex(where: \.isDirectory))
            let folder = session.items[row]
            let target = folder.url.appendingPathComponent(source.name)
            info.draggingSource = table
            table.draggedMedia = [source]
            XCTAssertTrue(list.responds(to: NSSelectorFromString("tableView:draggingSession:willBeginAtPoint:forRowIndexes:")))
            XCTAssertTrue(list.responds(to: NSSelectorFromString("tableView:draggingSession:endedAtPoint:operation:")))
            XCTAssertTrue(MediaDrag.write([source.url], to: info.draggingPasteboard))
            XCTAssertEqual(list.tableView(table, validateDrop: info, proposedRow: row, proposedDropOperation: .on), .copy)
            session.select(index: row)
            try Data("changed".utf8).write(to: source.url, options: .atomic)
            XCTAssertTrue(list.tableView(table, acceptDrop: info, row: row, dropOperation: .on))
            XCTAssertTrue(spin { !operations.hasPendingWrites && !browser.scanning })
            XCTAssertFalse(fm.fileExists(atPath: target.path), "被替换的起拖文件即便不再选中也不可复制")
            let other = try XCTUnwrap(session.items.first { $0.name == "Photo3.jpg" })
            table.draggedMedia = [other]
            info.draggingSequenceNumber += 1
            XCTAssertTrue(MediaDrag.write([other.url], to: info.draggingPasteboard))
            XCTAssertEqual(list.tableView(table, validateDrop: info, proposedRow: row, proposedDropOperation: .on), .copy)
            XCTAssertTrue(list.tableView(table, acceptDrop: info, row: row, dropOperation: .on))
            XCTAssertTrue(spin { !operations.hasPendingWrites && !browser.scanning })
            XCTAssertEqual(try Data(contentsOf: folder.url.appendingPathComponent(other.name)), try Data(contentsOf: other.url))
            XCTAssertTrue(browser.statusTextForTesting.contains(folder.name))
        }
    }

    @MainActor
    func testCopyIntoChildUpdatesCoverAndVersionThroughUndoRedo() throws {
        let target = library.appendingPathComponent("folder.jpg", isDirectory: true)
        let sibling = library.appendingPathComponent("Second", isDirectory: true)
        try fm.createDirectory(at: sibling, withIntermediateDirectories: false)
        try writeJPEG(sibling.appendingPathComponent("Ref.jpg"), width: 40, height: 20)
        try withBrowser { browser, _ in
            let source = try XCTUnwrap(browser.session.currentURL)
            let expected = try Data(contentsOf: source)
            let copy = target.appendingPathComponent(source.lastPathComponent)
            let gallery = browser.gridController
            @MainActor func cover(_ url: URL) -> CGImage? {
                browser.session.index(of: url).flatMap { gallery.folderPreviewForTesting(at: $0) }
            }
            XCTAssertTrue(spin { cover(sibling) != nil })
            let original = try XCTUnwrap(cover(sibling))
            XCTAssertNil(cover(target))
            browser.transferFiles([source], to: target, move: false)
            for (step, present) in [true, false, true, false].enumerated() {
                XCTAssertTrue(spin(seconds: 3) {
                    !operations.hasPendingWrites && !browser.scanning && (cover(target) != nil) == present
                })
                XCTAssertTrue(cover(sibling) === original, "无关目录应复用原图")
                let folder = try XCTUnwrap(browser.session.items.first { $0.url == target })
                let attrs = try fm.attributesOfItem(atPath: target.path)
                let date = try XCTUnwrap(attrs[.modificationDate] as? Date)
                XCTAssertEqual(folder.modifiedInterval, date.timeIntervalSince1970, accuracy: 0.000001)
                XCTAssertEqual(browser.session.currentURL, source)
                XCTAssertEqual(fm.fileExists(atPath: copy.path), present)
                if present { XCTAssertEqual(try Data(contentsOf: copy), expected) }
                if present { browser.undoFileOperation() }
                else if step == 1 { browser.redoFileOperation() }
            }
            XCTAssertEqual(try Data(contentsOf: source), expected)
        }
    }

    @MainActor
    func testFolderMenuPastesIntoClickedFolderWithMoveCutAndUndo() throws {
        try withBrowser { browser, clipboard in
            let session = browser.session
            let folder = try XCTUnwrap(session.items.first(where: \.isDirectory))
            let photo = try XCTUnwrap(session.currentURL)
            let original = try Data(contentsOf: photo)
            let placed = folder.url.appendingPathComponent(photo.lastPathComponent)
            session.select(folder.url)
            func menu() -> NSMenu {
                MediaContextMenu.make(browser: browser, clickedItem: session.current)
            }
            XCTAssertNil(menu().item(withTitle: L("粘贴项目")))
            for (mode, cut, move) in [(ViewMode.grid, false, false), (.list, false, true), (.grid, true, false)] {
                let sender = NSMenuItem()
                sender.representedObject = mode.rawValue
                browser.setViewMode(sender)
                let item = try XCTUnwrap(session.items.first { $0.url == photo })
                XCTAssertTrue(cut ? clipboard.cut(items: [item]) : clipboard.copy(items: [item]))
                session.select(folder.url)
                let popup = menu()
                popup.update()
                let visible = popup.items.filter { !$0.isSeparatorItem && !$0.isAlternate }
                XCTAssertEqual(visible.map(\.title), ["打开文件夹", "粘贴项目", "移到废纸篓", "显示简介",
                                                    "重新命名…", "快速查看", "拷贝", "剪切", "拷贝文件路径", "在访达中显示"])
                XCTAssertNotNil(popup.item(withTitle: "移到废纸篓")?.image)
                XCTAssertTrue(popup.item(withTitle: "打开方式")?.hasSubmenu == true)
                XCTAssertTrue(popup.item(withTitle: "立即删除…")?.isAlternate == true)
                let index = try XCTUnwrap(popup.items.firstIndex { $0.title == (move ? "移动粘贴项目" : "粘贴项目") })
                XCTAssertTrue(popup.items[index].isEnabled)
                XCTAssertEqual(popup.items[index].isAlternate, move)
                popup.performActionForItem(at: index)
                XCTAssertTrue(spin { !self.operations.hasPendingWrites && !browser.scanning })
                XCTAssertEqual(session.directory, self.library)
                XCTAssertEqual(try Data(contentsOf: placed), original)
                XCTAssertEqual(self.fm.fileExists(atPath: photo.path), !move && !cut)
                XCTAssertEqual(clipboard.isEmpty, move || cut)
                XCTAssertTrue(browser.hasFileFocus, "通过视图切换菜单后应能撤销刚刚的粘贴")
                browser.undoFileOperation()
                XCTAssertTrue(spin { !self.operations.hasPendingWrites && !browser.scanning })
                XCTAssertEqual(try Data(contentsOf: photo), original)
                XCTAssertFalse(self.fm.fileExists(atPath: placed.path))
            }
        }
    }

    @MainActor
    func testContextPasteRejectsAmbiguousOrStaleTargetsAndKeepsBackgroundScope() throws {
        try withBrowser { browser, clipboard in
            let source = self.root.appendingPathComponent("external.txt")
            try Data("test".utf8).write(to: source)
            XCTAssertTrue(clipboard.copy([source]))
            let session = browser.session
            let folder = try XCTUnwrap(session.items.first(where: \.isDirectory))
            let placed = folder.url.appendingPathComponent(source.lastPathComponent)
            let inParent = self.library.appendingPathComponent(source.lastPathComponent)
            func pasteCommand(_ target: MediaItem?) -> NSMenuItem? {
                MediaContextMenu.make(browser: browser, clickedItem: target).item(withTitle: L("粘贴项目"))
            }
            XCTAssertNil(pasteCommand(session.current))
            session.select(folder.url)
            let stale = try XCTUnwrap(pasteCommand(folder))
            session.select(index: try XCTUnwrap(session.items.firstIndex(where: \.isPhoto)), toggling: true)
            XCTAssertNil(pasteCommand(folder))
            XCTAssertFalse(browser.validateMenuItem(stale))
            browser.pasteItems(stale)
            session.select(folder.url)
            XCTAssertTrue(clipboard.copy([source]))
            XCTAssertFalse(browser.validateMenuItem(stale))
            browser.pasteItems(stale)
            XCTAssertFalse(self.operations.hasPendingWrites)
            XCTAssertFalse(self.fm.fileExists(atPath: inParent.path))
            let original = try XCTUnwrap(pasteCommand(folder))
            try self.fm.moveItem(at: folder.url, to: self.root.appendingPathComponent("before"))
            try self.fm.createDirectory(at: folder.url, withIntermediateDirectories: false)
            browser.pasteItems(original)
            XCTAssertTrue(spin { !self.operations.hasPendingWrites && !browser.scanning })
            XCTAssertFalse(self.fm.fileExists(atPath: placed.path))
            XCTAssertFalse(self.fm.fileExists(atPath: inParent.path))
            XCTAssertTrue(self.fm.fileExists(atPath: source.path))
            browser.pasteItems(try XCTUnwrap(pasteCommand(nil)))
            XCTAssertTrue(spin { !self.operations.hasPendingWrites && !browser.scanning })
            XCTAssertEqual(try Data(contentsOf: inParent), Data("test".utf8))
            XCTAssertFalse(self.fm.fileExists(atPath: placed.path))
        }
    }

    @MainActor
    func testCutCopyAndMovePasteKeysUndoInDestination() throws {
        let target = root.appendingPathComponent("Target", isDirectory: true)
        try fm.createDirectory(at: target, withIntermediateDirectories: false)
        let sentinel = try writeJPEG(target.appendingPathComponent("Other.jpg"), width: 20, height: 20)
        let shortcuts: [(String, UInt16, NSEvent.ModifierFlags)] = [
            ("x", 7, .command), ("c", 8, .command), ("c", 8, [.command, .option])
        ]
        try withBrowser { browser, clipboard in
            let photo = try XCTUnwrap(browser.session.currentURL)
            let original = try Data(contentsOf: photo)
            let placed = target.appendingPathComponent(photo.lastPathComponent)
            for (key, code, flags) in shortcuts {
                if browser.session.directory != library.standardizedFileURL {
                    browser.open(library)
                    XCTAssertTrue(spin { !browser.session.isLoading })
                    browser.session.select(photo)
                }
                try press(key, code: code, in: browser)
                XCTAssertEqual(clipboard.pending.urls, [photo])
                XCTAssertEqual(clipboard.pending.move, key == "x")
                browser.open(target)
                XCTAssertTrue(spin { !browser.session.isLoading })
                try press("v", code: 9, in: browser, flags: flags)
                XCTAssertEqual(try Data(contentsOf: placed), original)
                XCTAssertEqual(fm.fileExists(atPath: photo.path), key == "c" && !flags.contains(.option))
                XCTAssertNotNil(browser.session.index(of: placed.standardizedFileURL))
                try press("z", code: 6, in: browser)
                XCTAssertEqual(try Data(contentsOf: photo), original)
                XCTAssertFalse(fm.fileExists(atPath: placed.path))
                XCTAssertNil(browser.session.index(of: placed.standardizedFileURL))
                XCTAssertTrue(fm.fileExists(atPath: sentinel.path))
            }
        }
    }
}

extension FileHistoryIntegrationTests {
    @MainActor
    private func unavailableSheet(_ browser: BrowserController) throws -> (NSWindow, NSButton, String) {
        let window = try XCTUnwrap(browser.window)
        XCTAssertTrue(spin(seconds: 3) { window.attachedSheet?.defaultButtonCell != nil })
        let sheet = try XCTUnwrap(window.attachedSheet)
        func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap { views($0) } }
        let controls = views(try XCTUnwrap(sheet.contentView))
        let text = controls.compactMap { ($0 as? NSTextField)?.stringValue }.joined(separator: "\n")
        let remove = try XCTUnwrap(controls.compactMap { $0 as? NSButton }.first { $0.hasDestructiveAction })
        XCTAssertEqual(sheet.defaultButtonCell?.title, L("取消"))
        XCTAssertTrue(remove.keyEquivalent.isEmpty)
        XCTAssertEqual(remove.title, L("永久删除"))
        XCTAssertTrue(text.contains(L("此位置没有可用的废纸篓。删除后无法恢复。")))
        return (sheet, remove, text)
    }

    @MainActor
    func testMissingTrashRequiresExplicitApprovalEvenAfterReturnOrEscape() throws {
        operations = FileOperations(trashLookup: { _ in nil })
        try withBrowser { b, _ in
            let photo = try XCTUnwrap(b.session.currentURL)
            let bytes = try Data(contentsOf: photo)
            for (code, key) in [(UInt16(36), "\r"), (UInt16(76), "\u{3}"), (UInt16(53), "\u{1b}")] {
                try press("\u{8}", code: 51, in: b)
                let (sheet, _, text) = try unavailableSheet(b)
                XCTAssertTrue(text.contains(photo.lastPathComponent))
                let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: sheet.windowNumber,
                    context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code))
                NSApp.sendEvent(event)
                XCTAssertTrue(spin(seconds: 2) { b.window?.attachedSheet == nil && !operations.hasPendingWrites && !b.scanning })
                XCTAssertEqual(try Data(contentsOf: photo), bytes)
            }
            b.openSelection()
            XCTAssertTrue(spin { b.singleControllerIsVisible && b.detailTransitionForTesting == nil })
            b.moveToTrash()
            let (_, remove, text) = try unavailableSheet(b)
            XCTAssertTrue(text.contains(photo.lastPathComponent))
            remove.performClick(nil)
            XCTAssertTrue(spin { !operations.hasPendingWrites && !fm.fileExists(atPath: photo.path) })
            XCTAssertTrue(fm.fileExists(atPath: library.appendingPathComponent("Photo2.JPEG").path))
        }
    }

    @MainActor
    func testMixedTrashConfirmsOnlyUnavailableItemsAndKeepsSuccessfulUndo() throws {
        let trash = fakeTrash
        operations = FileOperations(trashLookup: { url in
            switch url.lastPathComponent {
            case "Photo1.jpg": return trash
            case "Photo2.JPEG": throw POSIXError(.EACCES)
            default: return nil
            }
        })
        try withBrowser { b, _ in
            let names = ["Photo1.jpg", "Photo2.JPEG", "Photo3.jpg", "folder.jpg"]
            let urls = names.map { library.appendingPathComponent($0, isDirectory: $0 == "folder.jpg") }
            let indices = try urls.map { try XCTUnwrap(b.session.index(of: $0)) }
            b.session.setSelection(IndexSet(indices))
            b.moveToTrash()
            let (_, remove, text) = try unavailableSheet(b)
            XCTAssertTrue(text.contains(L("这 %@ 项", "2")))
            XCTAssertTrue(text.contains(L("所选文件夹中的所有内容都会一并删除，包括子文件夹和隐藏文件。")))
            XCTAssertTrue(text.contains(names[2]) && text.contains(names[3]))
            XCTAssertFalse(text.contains(names[0]) || text.contains(names[1]))
            XCTAssertTrue(text.contains(L("另有 %@ 项操作失败，不会永久删除。", "1")))
            XCTAssertTrue(fm.fileExists(atPath: trash.appendingPathComponent(names[0]).path))
            XCTAssertTrue(urls.dropFirst().allSatisfy { fm.fileExists(atPath: $0.path) })
            remove.performClick(nil)
            XCTAssertTrue(spin { !operations.hasPendingWrites && !b.scanning && b.window?.attachedSheet == nil &&
                !self.fm.fileExists(atPath: urls[2].path) })
            XCTAssertFalse(fm.fileExists(atPath: urls[3].path))
            XCTAssertTrue(fm.fileExists(atPath: urls[1].path))
            XCTAssertTrue(fm.fileExists(atPath: trash.appendingPathComponent(names[0]).path))
            b.putBackLastTrash()
            XCTAssertTrue(spin { !operations.hasPendingWrites && self.fm.fileExists(atPath: urls[0].path) })
        }
    }

    @MainActor
    func testTrashErrorsCancellationAndSelectionChangeNeverOfferDeletion() throws {
        let items = try MediaEnumerator.scan(library)
        for code in [POSIXErrorCode.EACCES, .ENOTCONN, .EIO, .EROFS] {
            let ops = FileOperations(trashLookup: { _ in throw POSIXError(code) })
            var outcome: FileOperations.Outcome?
            ops.run(.trash, urls: items.map(\.url), expectedItems: items, progress: { _ in }, completion: { outcome = $0 })
            XCTAssertTrue(spin { outcome != nil })
            XCTAssertEqual(outcome?.failed.count, items.count)
            XCTAssertTrue(try XCTUnwrap(outcome).withoutTrash.isEmpty)
        }
        operations = FileOperations(trashLookup: { _ in nil })
        try withBrowser { b, _ in
            let original = try XCTUnwrap(b.session.currentURL)
            b.moveToTrash()
            operations.cancel()
            XCTAssertTrue(spin { !operations.hasPendingWrites && !b.scanning })
            XCTAssertNil(b.window?.attachedSheet)
            b.moveToTrash()
            b.session.select(index: try XCTUnwrap(b.session.items.firstIndex { $0.name == "Photo3.jpg" }))
            XCTAssertTrue(spin { !operations.hasPendingWrites && !b.scanning })
            XCTAssertNil(b.window?.attachedSheet)
            XCTAssertTrue(fm.fileExists(atPath: original.path))
        }
    }

    @MainActor
    func testTrashApprovalCannotDeleteAReplacementAtTheSamePath() throws {
        operations = FileOperations(trashLookup: { _ in nil })
        try withBrowser { b, _ in
            let photo = try XCTUnwrap(b.session.currentURL)
            b.moveToTrash()
            let (_, remove, _) = try unavailableSheet(b)
            let replacement = Data("替换的文件".utf8)
            try replacement.write(to: photo, options: .atomic)
            remove.performClick(nil)
            XCTAssertTrue(spin { b.window?.attachedSheet == nil && !operations.hasPendingWrites && !b.scanning })
            XCTAssertEqual(try Data(contentsOf: photo), replacement)
        }
    }
}
