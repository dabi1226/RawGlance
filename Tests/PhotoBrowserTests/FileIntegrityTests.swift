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
