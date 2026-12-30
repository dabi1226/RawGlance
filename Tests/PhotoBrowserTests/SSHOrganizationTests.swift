import AppKit
import XCTest
@testable import PhotoBrowserCore
@testable import PhotoBrowser

final class SSHOrganizationTests: WallTestCase {
    private func settings() -> UserDefaults {
        let name = "RawGlance.EditTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return defaults
    }

    private func fixture() throws -> SSHLibrary {
        let path = try XCTUnwrap(realpath(library.path, nil))
        defer { free(path) }
        return try SSHLibrary(name: "Fixture", host: "fixture.invalid", root: String(cString: path))
    }

    static func organizer(_ library: SSHLibrary, _ needed: () -> Bool) throws -> SSHOrganizerChannel {
        let script = try XCTUnwrap(SSHProcessChannel.organizerURL)
        return try SSHProcessChannel(executable: URL(fileURLWithPath: "/usr/bin/python3"),
            arguments: ["-IBu", script.path], root: library.root, authorized: library.grant?.root, needed: needed)
    }

    @MainActor
    private func context(allow: Bool = true, factory: @escaping SSHLibraryStore.OrganizerFactory = SSHOrganizationTests.organizer)
        throws -> (SSHLibraryStore, SSHLibrary) {
        let store = SSHLibraryStore(defaults: settings(), organizerFactory: factory, factory: SSHLibraryTests.start)
        store.setEnabled(true)
        let value = try store.verify(fixture(), allowOrganizing: allow) { true }
        try store.save(value, replacing: nil)
        addTeardownBlock { store.disconnect() }
        return (store, value)
    }

    private func find(_ name: String, in folder: URL, store: SSHLibraryStore) throws -> MediaItem {
        try XCTUnwrap(try store.scan(folder).first { $0.name == name })
    }

    @MainActor
    func testOldLibrariesStayReadOnlyAndRevocationDisablesExistingRequests() throws {
        let value = try fixture()
        let prefs = settings()
        let old: [String: Any] = ["enabled": true, "libraries": [
            ["id":value.id.uuidString, "name":value.name, "root":value.root, "host":value.host]]]
        prefs.set(try JSONSerialization.data(withJSONObject: old), forKey: "SSH.Libraries.V1")
        let store = SSHLibraryStore(defaults: prefs, organizerFactory: Self.organizer, factory: SSHLibraryTests.start)
        defer { store.disconnect() }
        XCTAssertEqual(store.libraries.first, value)
        XCTAssertFalse(store.allowsOrganizing(value.url))
        let item = try find("Photo1.jpg", in: value.url, store: store)
        XCTAssertThrowsError(try store.selection([item]))
        XCTAssertThrowsError(try SSHOrganizer(in: value.url, store: store))
        let edit = try store.verify(value, allowOrganizing: true) { true }
        try store.save(edit, replacing: value)
        XCTAssertTrue(store.allowsOrganizing(edit.url))
        XCTAssertFalse(try SSHLibrary(name: "Changed", host: "other", root: edit.root, replacing: edit).allowsOrganizing)
        XCTAssertFalse(try SSHLibrary(name: "Changed", host: edit.host, root: "/other", replacing: edit).allowsOrganizing)
        let client = try SSHOrganizer(in: edit.url, store: store)
        let change = try store.rename(store.selection([item]), to: "Changed.jpg")
        try store.makeReadOnly(edit)
        XCTAssertThrowsError(try client.apply(change))
        let again = try store.verify(value, allowOrganizing: true) { true }
        try store.save(again, replacing: value)
        XCTAssertThrowsError(try SSHOrganizer(in: value.url, store: store).apply(change))
        XCTAssertTrue(fm.fileExists(atPath: library.appendingPathComponent(item.name).path))
        XCTAssertFalse(fm.fileExists(atPath: library.appendingPathComponent(".RawGlanceTrash").path))
    }

    @MainActor
    func testOnlySelectionIsRenamedMovedCopiedTrashedAndRestoredWithoutOverwrite() throws {
        let (store, remote) = try context()
        let client = try SSHOrganizer(in: remote.url, store: store)
        let directory = try store.destination(remote.url)
        let name = "雪 #? 70% & ' .jpg"
        let original = library.appendingPathComponent("Photo1.jpg")
        let data = try Data(contentsOf: original)
        let peers = ["Photo1.DNG", "Photo1.XMP"].map { library.appendingPathComponent($0) }
        for url in peers { try Data([42, 8]).write(to: url) }
        let item = try find("Photo1.jpg", in: remote.url, store: store)
        let selection = try store.selection([item])
        for invalid in ["", ".", "..", "a/b", "../escape", ".trash", "line\nbreak"] {
            XCTAssertThrowsError(try store.rename(selection, to: invalid))
        }
        let conflicting = try store.rename(selection, to: "Photo3.jpg")
        XCTAssertThrowsError(try client.apply(conflicting)) { XCTAssertEqual($0 as? SSHOrganizeError, .collision) }
        let renamed = try client.apply(store.rename(selection, to: name))
        XCTAssertEqual(renamed.destination?.lastPathComponent, name)
        XCTAssertFalse(fm.fileExists(atPath: original.path))
        _ = try client.apply(renamed.undo)
        let folder = try client.apply(store.createFolder("Picks", in: directory))
        let picks = try find("Picks", in: remote.url, store: store)
        let destination = try store.destination(picks.url, selectedFolder: picks)
        let moved = try client.apply(store.transfer(selection, to: destination, move: true)[0])
        XCTAssertEqual(moved.destination?.deletingLastPathComponent().browsingPath, picks.url.browsingPath)
        XCTAssertThrowsError(try client.apply(folder.undo))
        _ = try client.apply(moved.undo)
        let copied = try client.apply(store.transfer(selection, to: directory, move: false)[0])
        XCTAssertEqual(copied.destination?.lastPathComponent, "Photo1 2.jpg")
        XCTAssertEqual(try Data(contentsOf: library.appendingPathComponent("Photo1 2.jpg")), data)
        let trash = try client.apply(store.trash(selection)[0])
        XCTAssertFalse(fm.fileExists(atPath: original.path))
        let reopened = try SSHOrganizer(in: remote.url, store: store)
        let bin = try reopened.contentsOfTrash()
        XCTAssertEqual(bin.entries.map(\.path), ["Photo1.jpg"])
        let restore = try XCTUnwrap(bin.restore(ids: Set(bin.entries.map(\.id))).first)
        try Data([99]).write(to: original)
        XCTAssertThrowsError(try reopened.apply(restore)) { XCTAssertEqual($0 as? SSHOrganizeError, .collision) }
        XCTAssertEqual(try Data(contentsOf: original), Data([99]))
        try fm.moveItem(at: original, to: library.appendingPathComponent("occupied"))
        _ = try reopened.apply(restore)
        XCTAssertEqual(try Data(contentsOf: original), data)
        XCTAssertThrowsError(try client.apply(trash.undo))
        XCTAssertTrue(try reopened.contentsOfTrash().entries.isEmpty)
        for peer in peers { XCTAssertEqual(try Data(contentsOf: peer), Data([42, 8])) }
    }

    @MainActor
    func testCopyCancellationAndStaleSourceCannotPublishAndPreserveUnrelatedFiles() throws {
        let (store, remote) = try context()
        let client = try SSHOrganizer(in: remote.url, store: store)
        let file = library.appendingPathComponent("busy.mp4")
        let data = Data(repeating: 72, count: 9 * 1024 * 1024)
        try data.write(to: file)
        let item = try find("busy.mp4", in: remote.url, store: store)
        let selected = try store.selection([item])
        let copy = try store.transfer(selected, to: store.destination(remote.url), move: false)[0]
        var active = true
        XCTAssertThrowsError(try client.apply(copy, needed: { active }, progress: { _ in active = false })) {
            XCTAssertTrue($0 is CancellationError)
        }
        XCTAssertFalse(try fm.contentsOfDirectory(atPath: library.path).contains { $0.hasPrefix(".rawglance-tmp-") || $0 == "busy 2.mp4" })
        try data.write(to: file, options: .atomic)
        try fm.setAttributes([.modificationDate: item.modified], ofItemAtPath: file.path)
        XCTAssertThrowsError(try client.apply(store.trash(selected)[0])) { XCTAssertEqual($0 as? SSHOrganizeError, .changed) }
        XCTAssertTrue(fm.fileExists(atPath: file.path))
        let current = try find("busy.mp4", in: remote.url, store: store)
        var granted = true
        XCTAssertThrowsError(try store.export(current, to: root.appendingPathComponent("cancel.mp4"),
            needed: { granted }, progress: { _ in granted = false }))
        XCTAssertFalse(try fm.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix(".rawglance-export-") || $0 == "cancel.mp4" })
    }

    @MainActor
    func testReadOnlyExportIsStreamingExclusiveAndDoesNotExposeVirtualURLAsFile() throws {
        let (store, remote) = try context(allow: false)
        let src = library.appendingPathComponent("Photo1.jpg")
        let row = try find("Photo1.jpg", in: remote.url, store: store)
        let dest = root.appendingPathComponent(row.name)
        XCTAssertEqual(try store.export(row, to: dest), dest)
        XCTAssertEqual(try Data(contentsOf: src), try Data(contentsOf: dest))
        XCTAssertThrowsError(try store.export(row, to: dest))
        XCTAssertEqual(try store.export(row, to: dest, chooseUniqueName: true).lastPathComponent, "Photo1 2.jpg")
        XCTAssertThrowsError(try store.export(row, to: row.url))
        try Data().write(to: library.appendingPathComponent("empty.xmp"))
        let empty = try find("empty.xmp", in: remote.url, store: store)
        try store.export(empty, to: root.appendingPathComponent("empty.xmp"))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("empty.xmp")), Data())
        XCTAssertThrowsError(try store.selection([row]))
    }
}

extension SSHOrganizationTests {
    private final class Wire: SSHOrganizerChannel {
        let client: SSHOrganizerChannel
        let intercept: (String, () throws -> SSHLibraryReply) throws -> SSHLibraryReply
        init(_ value: SSHLibrary, _ needed: () -> Bool,
             intercept: @escaping (String, () throws -> SSHLibraryReply) throws -> SSHLibraryReply) throws {
            client = try SSHOrganizationTests.organizer(value, needed)
            self.intercept = intercept
        }
        func transaction(_ fields: [String: Any]) throws -> SSHLibraryReply {
            try intercept(fields["op"] as! String) { try client.transaction(fields) }
        }
        func stop() { client.stop() }
    }

    @MainActor
    func testLostCommitReplyIsInspectedOnceAndNeverReplayed() throws {
        var commits = 0, probes = 0
        var loseBefore = false
        let (store, remote) = try context { library, needed in
            try Wire(library, needed) { op, send in
                if op == "commit" {
                    commits += 1
                    if !loseBefore { _ = try send() }
                    throw SSHLibraryError.connection
                }
                if op == "inspect" { probes += 1 }
                return try send()
            }
        }
        let client = try SSHOrganizer(in: remote.url, store: store)
        let item = try find("Photo1.jpg", in: remote.url, store: store)
        let result = try client.apply(store.trash(store.selection([item]))[0])
        XCTAssertEqual(try client.contentsOfTrash().entries.map(\.path), [item.name])
        XCTAssertEqual(commits, 1)
        XCTAssertEqual(probes, 1)
        _ = try client.apply(result.undo)
        XCTAssertTrue(fm.fileExists(atPath: library.appendingPathComponent(item.name).path))
        XCTAssertTrue(try client.contentsOfTrash().entries.isEmpty)
        loseBefore = true
        let rename = try store.rename(store.selection([item]), to: "do-not-repeat.jpg")
        XCTAssertThrowsError(try client.apply(rename)) { XCTAssertEqual($0 as? SSHOrganizeError, .uncertain) }
        XCTAssertEqual(commits, 3)
        XCTAssertEqual(probes, 3)
        XCTAssertTrue(fm.fileExists(atPath: library.appendingPathComponent(item.name).path))
    }

    @MainActor
    func testFolderExchangeAndLateDestinationCollisionAreRejectedAtCommit() throws {
        var beforeCommit: (() throws -> Void)?
        let (store, remote) = try context { library, needed in
            try Wire(library, needed) { op, send in
                if op == "commit" { try beforeCommit?() }
                return try send()
            }
        }
        let picked = try find("Photo1.jpg", in: remote.url, store: store)
        let original = library.appendingPathComponent(picked.name)
        let folder = try find("folder.jpg", in: remote.url, store: store)
        let old = library.appendingPathComponent("folder.jpg", isDirectory: true)
        let shifted = library.appendingPathComponent("exchanged", isDirectory: true)
        let selected = try store.selection([picked])
        let move = try store.transfer(selected, to: store.destination(folder.url, selectedFolder: folder), move: true)[0]
        let client = try SSHOrganizer(in: remote.url, store: store)
        beforeCommit = { [self] in
            try fm.moveItem(at: old, to: shifted)
            try fm.createDirectory(at: old, withIntermediateDirectories: false)
        }
        XCTAssertThrowsError(try client.apply(move))
        XCTAssertTrue(fm.fileExists(atPath: original.path))
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: shifted.path).isEmpty)
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: old.path).isEmpty)
        let collision = library.appendingPathComponent("conflict.jpg")
        beforeCommit = { try Data([12]).write(to: collision, options: .withoutOverwriting) }
        XCTAssertThrowsError(try client.apply(store.rename(selected, to: "conflict.jpg"))) {
            XCTAssertEqual($0 as? SSHOrganizeError, .collision)
        }
        XCTAssertEqual(try Data(contentsOf: collision), Data([12]))
        XCTAssertTrue(fm.fileExists(atPath: original.path))
    }

    @MainActor
    func testRootReplacementInvalidTrashAndCrossLibraryFailClosed() throws {
        let (store, remote) = try context()
        let original = try find("Photo1.jpg", in: remote.url, store: store)
        let selection = try store.selection([original])
        let other = try SSHLibrary(name: "Sibling", host: remote.host, root: remote.root + "/folder.jpg")
        let granted = try store.verify(other, allowOrganizing: true) { true }
        try store.save(granted, replacing: nil)
        XCTAssertThrowsError(try store.transfer(selection, to: store.destination(granted.url), move: true))
        let wrong = library.appendingPathComponent(".RawGlanceTrash", isDirectory: true)
        let external = root.appendingPathComponent("outside")
        try fm.createDirectory(at: external, withIntermediateDirectories: false)
        try fm.createSymbolicLink(at: wrong, withDestinationURL: external)
        let client = try SSHOrganizer(in: remote.url, store: store)
        XCTAssertThrowsError(try client.apply(store.trash(selection)[0]))
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: external.path).isEmpty)
        let moved = root.appendingPathComponent("old-root")
        try fm.moveItem(at: library, to: moved)
        try fm.createDirectory(at: library, withIntermediateDirectories: false)
        let create = try store.createFolder("unsafe", in: store.destination(remote.url))
        XCTAssertThrowsError(try client.apply(create)) { XCTAssertEqual($0 as? SSHOrganizeError, .rootChanged) }
        XCTAssertThrowsError(try SSHOrganizer(in: remote.url, store: store).apply(create))
        XCTAssertFalse(fm.fileExists(atPath: library.appendingPathComponent("unsafe").path))
        XCTAssertFalse(fm.fileExists(atPath: moved.appendingPathComponent("unsafe").path))
        XCTAssertTrue(fm.fileExists(atPath: moved.appendingPathComponent(original.name).path))
    }

    @MainActor
    func testFolderCopyIncludesItsContentsButRejectsLinksAndDescendantTargets() throws {
        let (store, remote) = try context()
        let first = library.appendingPathComponent("folder.jpg", isDirectory: true)
        try fm.createDirectory(at: first.appendingPathComponent("inside"), withIntermediateDirectories: false)
        try Data([1,2,3]).write(to: first.appendingPathComponent("inside/capture.jpg"))
        let folder = try find("folder.jpg", in: remote.url, store: store)
        let selection = try store.selection([folder])
        XCTAssertThrowsError(try store.transfer(selection, to: store.destination(folder.url, selectedFolder: folder), move: false))
        let client = try SSHOrganizer(in: remote.url, store: store)
        let dest = try store.destination(remote.url)
        let copy = try client.apply(store.transfer(selection, to: dest, move: false)[0])
        let copyName = try XCTUnwrap(copy.destination?.lastPathComponent)
        let file = library.appendingPathComponent(copyName).appendingPathComponent("inside/capture.jpg")
        XCTAssertEqual(try Data(contentsOf: file), Data([1,2,3]))
        let reverse = try client.apply(copy.undo)
        XCTAssertFalse(fm.fileExists(atPath: file.path))
        let restored = try client.apply(reverse.undo)
        XCTAssertEqual(try Data(contentsOf: file), Data([1,2,3]))
        let added = file.deletingLastPathComponent().appendingPathComponent("added-after-restore.jpg")
        try Data([9,8]).write(to: added)
        XCTAssertThrowsError(try client.apply(restored.undo)) {
            XCTAssertEqual($0 as? SSHOrganizeError, .changed)
        }
        XCTAssertEqual(try Data(contentsOf: added), Data([9,8]))
        try fm.createSymbolicLink(at: first.appendingPathComponent("link"), withDestinationURL: root)
        let current = try find("folder.jpg", in: remote.url, store: store)
        XCTAssertThrowsError(try client.apply(store.transfer(store.selection([current]), to: dest, move: false)[0]))
        XCTAssertFalse(try fm.contentsOfDirectory(atPath: library.path).contains { $0.hasPrefix(".rawglance-tmp-") })
    }
}

extension SSHOrganizationTests {
    @MainActor
    private func withLibrary(organize: Bool, _ body: (BrowserController, SSHLibrary, NSPasteboard) throws -> Void) throws {
        let (temporary, library) = try context(allow: organize)
        _ = temporary
        let store = SSHLibraryStore.shared
        let wasEnabled = store.enabled
        store.setEnabled(true)
        try store.save(library, replacing: nil)
        store.setConnectionForTesting(library, factory: SSHLibraryTests.start)
        store.setOrganizerForTesting(library, factory: Self.organizer)
        defer {
            store.remove(library)
            store.setEnabled(wasEnabled)
            _ = DirectoryIndexCache.shared.removeSubtree(of: library.url)
        }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        weak var owner: NSWindow?
        let browser = BrowserController(fileOperations: FileOperations(), fileClipboard: FileClipboard(pasteboard: board),
                                        commandWindow: { owner })
        let window = try XCTUnwrap(browser.window)
        owner = window
        let menu = AppMenus.make(browser: browser)
        defer { browser.sshActions.trashWindow?.close(); browser.stopMediaTasks(); window.orderOut(nil) }
        window.makeKeyAndOrderFront(nil)
        browser.open(library.url)
        browser.switchMode(.grid)
        XCTAssertTrue(spin { !browser.scanning && !browser.session.items.isEmpty })
        XCTAssertTrue(window.makeFirstResponder(browser.gridController.collection))
        let fileMenu = try XCTUnwrap(menu.items.first { $0.submenu?.title == L("文件") }?.submenu)
        XCTAssertEqual(fileMenu.items.first { $0.action == #selector(BrowserController.showSSHTrash) }?.isHidden, !organize)
        try body(browser, library, board)
        withExtendedLifetime(menu) {}
    }

    @MainActor
    func testBrowserReadOnlyCanPromiseAnOriginalButNeverModifyOrPublishFileURLs() throws {
        try withLibrary(organize: false) { browser, _, board in
            let photo = try XCTUnwrap(browser.session.items.first(where: \.isPhoto))
            browser.session.select(photo.url)
            XCTAssertTrue(browser.canExportSSH)
            XCTAssertFalse(browser.canOrganizeSSH)
            browser.moveToTrash()
            browser.deletePermanently()
            browser.cutSelection()
            browser.newFolder()
            XCTAssertNil(browser.window?.attachedSheet)
            XCTAssertFalse(browser.fileOperations.hasPendingWrites)
            XCTAssertNil(browser.sshClipboard)
            let menu = MediaContextMenu.make(browser: browser, clickedItem: photo)
            XCTAssertNotNil(menu.items.first { $0.action == #selector(BrowserController.exportSSHOriginals) })
            XCTAssertFalse(menu.items.contains { $0.action == #selector(BrowserController.moveToTrash) })
            let writer = try XCTUnwrap(MediaDrag.writer(photo, internalOnly: false, browser: browser) as? NSFilePromiseProvider)
            XCTAssertFalse(writer.writableTypes(for: board).contains(.fileURL))
            let delegate = try XCTUnwrap(writer.delegate)
            XCTAssertEqual(delegate.filePromiseProvider(writer, fileNameForType: writer.fileType), photo.name)
            let target = root.appendingPathComponent(photo.name)
            let done = expectation(description: "promised bytes")
            delegate.filePromiseProvider(writer, writePromiseTo: target) { error in
                XCTAssertNil(error)
                done.fulfill()
            }
            wait(for: [done], timeout: 5)
            XCTAssertEqual(try Data(contentsOf: target), try Data(contentsOf: library.appendingPathComponent(photo.name)))
        }
    }

    @MainActor
    func testBrowserOnlyTrashesExplicitRowsAndRestoresSpecificTrashRecords() throws {
        let sidecar = library.appendingPathComponent("Photo1.xmp")
        let raw = library.appendingPathComponent("Photo1.dng")
        try Data([1]).write(to: sidecar)
        try Data([2]).write(to: raw)
        try withLibrary(organize: true) { browser, remote, _ in
            let session = browser.session
            let names: Set<String> = ["Photo1.jpg", "Photo3.jpg"]
            session.setSelection(IndexSet(session.items.indices.filter { names.contains(session.items[$0].name) }))
            XCTAssertEqual(browser.sshSelectedItems.count, 2)
            XCTAssertTrue(browser.canOrganizeSSH)
            XCTAssertFalse(browser.validateMenuItem(NSMenuItem(title: "", action: #selector(BrowserController.deletePermanently), keyEquivalent: "")))
            let context = MediaContextMenu.make(browser: browser, clickedItem: session.current)
            XCTAssertFalse(context.items.contains { $0.action == #selector(BrowserController.deletePermanently) })
            browser.moveToTrash()
            XCTAssertTrue(spin { !browser.fileOperations.hasPendingWrites && !browser.scanning })
            XCTAssertTrue(session.items.allSatisfy { !names.contains($0.name) }, browser.statusTextForTesting)
            XCTAssertTrue(session.items.contains { $0.name == raw.lastPathComponent })
            XCTAssertEqual(try Data(contentsOf: sidecar), Data([1]))
            XCTAssertEqual(try Data(contentsOf: raw), Data([2]))
            XCTAssertTrue(browser.sshHistory(false)?.isTrash == true)
            browser.putBackLastTrash()
            XCTAssertTrue(spin { !browser.fileOperations.hasPendingWrites && !browser.scanning })
            XCTAssertEqual(session.items.filter { names.contains($0.name) }.count, 2)
            browser.sshReplay(redo: true)
            XCTAssertTrue(spin { !browser.fileOperations.hasPendingWrites && !browser.scanning })
            browser.showSSHTrash()
            let bin = try XCTUnwrap(browser.sshActions.trashWindow)
            XCTAssertTrue(spin { bin.listing?.entries.count == 2 })
            let first = try XCTUnwrap(bin.listing?.entries.first { $0.path == "Photo1.jpg" })
            bin.selected = [first.id]
            bin.restore()
            XCTAssertTrue(spin { !browser.fileOperations.hasPendingWrites && !browser.scanning && browser.window?.attachedSheet == nil })
            XCTAssertTrue(session.items.contains { $0.name == "Photo1.jpg" })
            XCTAssertFalse(session.items.contains { $0.name == "Photo3.jpg" })
            XCTAssertEqual(try SSHOrganizer(in: remote.url).contentsOfTrash().entries.map(\.path), ["Photo3.jpg"])
            let remaining = browser.sshActions.histories[remote.id]?.undo.flatMap(\.operations)
                .compactMap(\.trashEntryID)
            XCTAssertEqual(remaining?.count, 1)
            XCTAssertNotEqual(remaining?.first, first.id)
            browser.sshReplay(redo: false)
            XCTAssertTrue(spin { !browser.fileOperations.hasPendingWrites && !browser.scanning })
            XCTAssertFalse(session.items.contains { $0.name == "Photo1.jpg" })
            browser.sshReplay(redo: true)
            XCTAssertTrue(spin { !browser.fileOperations.hasPendingWrites && !browser.scanning })
            XCTAssertTrue(session.items.contains { $0.name == "Photo1.jpg" })
        }
    }

    @MainActor
    func testBrowserSSHClipboardAndNameSheetsStayWithinLibrary() throws {
        try withLibrary(organize: true) { browser, remote, board in
            let session = browser.session
            let window = try XCTUnwrap(browser.window)
            @MainActor func edit(_ name: String) throws {
                XCTAssertTrue(spin(seconds: 2) { window.attachedSheet?.firstResponder is NSTextView })
                let sheet = try XCTUnwrap(window.attachedSheet)
                let field = try XCTUnwrap(sheet.firstResponder as? NSTextView)
                field.selectAll(nil)
                field.insertText(name, replacementRange: field.selectedRange())
                sheet.makeFirstResponder(nil)
                window.endSheet(sheet, returnCode: .alertFirstButtonReturn)
                XCTAssertTrue(spin { window.attachedSheet == nil && !browser.fileOperations.hasPendingWrites && !browser.scanning })
            }
            browser.newFolder()
            try edit("Selected")
            let destination = try XCTUnwrap(session.items.first { $0.name == "Selected" }, browser.statusTextForTesting)
            let photo = try XCTUnwrap(session.items.first { $0.name == "Photo1.jpg" })
            session.select(photo.url)
            browser.renameSelection()
            try edit("精选 #1.jpg")
            XCTAssertEqual(session.current?.name, "精选 #1.jpg", browser.statusTextForTesting)
            browser.copySelection()
            XCTAssertNotNil(browser.sshClipboard)
            XCTAssertFalse(board.types?.contains(.fileURL) == true)
            session.select(destination.url)
            let menu = MediaContextMenu.make(browser: browser, clickedItem: destination)
            let paste = try XCTUnwrap(menu.items.first { $0.action == #selector(BrowserController.pasteItems(_:)) })
            browser.pasteItems(paste)
            XCTAssertTrue(spin { !browser.fileOperations.hasPendingWrites && !browser.scanning })
            let nested = library.appendingPathComponent("Selected/精选 #1.jpg")
            XCTAssertTrue(fm.fileExists(atPath: nested.path), browser.statusTextForTesting)
            board.clearContents()
            board.setString("other", forType: .string)
            browser.movePastedItems(paste)
            XCTAssertNil(browser.sshClipboard)
            let second = try XCTUnwrap(session.items.first { $0.name == "Photo3.jpg" })
            session.select(second.url)
            browser.cutSelection()
            browser.open(destination.url)
            XCTAssertTrue(spin { !browser.scanning })
            browser.pasteSelection()
            XCTAssertTrue(spin { !browser.fileOperations.hasPendingWrites && !browser.scanning })
            XCTAssertTrue(session.items.contains { $0.name == second.name }, browser.statusTextForTesting)
            XCTAssertFalse(fm.fileExists(atPath: library.appendingPathComponent(second.name).path))
            XCTAssertNil(browser.sshClipboard)
            browser.sshReplay(redo: false)
            XCTAssertTrue(spin { !browser.fileOperations.hasPendingWrites && !browser.scanning })
            XCTAssertTrue(fm.fileExists(atPath: library.appendingPathComponent(second.name).path))
            try SSHLibraryStore.shared.makeReadOnly(remote)
            XCTAssertTrue(browser.isReadOnlyLibrary)
            XCTAssertNil(browser.sshHistory(true))
        }
    }
}

extension SSHOrganizationTests {
    @MainActor
    func testInheritedSharePermissionsAreTightenedOnlyForNewPrivateWorkspaces() throws {
        let (store, remote) = try context { value, needed in
            let script = try XCTUnwrap(SSHProcessChannel.organizerURL)
            let program = """
            import os,sys,runpy
            original = os.mkdir
            def inherited(name, mode=0o777, *, dir_fd=None):
                original(name, mode, dir_fd=dir_fd)
                os.chmod(name, 0o777, dir_fd=dir_fd)
            os.mkdir = inherited
            runpy.run_path(sys.argv[1], run_name='__main__')
            """
            return try SSHProcessChannel(executable: URL(fileURLWithPath: "/usr/bin/python3"),
                arguments: ["-IBu", "-c", program, script.path], root: value.root, authorized: value.grant?.root, needed: needed)
        }
        let original = try find("Photo1.jpg", in: remote.url, store: store)
        let change = try store.trash(store.selection([original]))[0]
        let client = try SSHOrganizer(in: remote.url, store: store)
        let permissions = try fm.attributesOfItem(atPath: library.path)[.posixPermissions] as? NSNumber
        _ = try client.apply(store.createFolder("Selected", in: store.destination(remote.url)))
        let moved = try client.apply(change)
        let bin = library.appendingPathComponent(".RawGlanceTrash", isDirectory: true)
        XCTAssertEqual((try fm.attributesOfItem(atPath: bin.path)[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        _ = try client.apply(moved.undo)
        XCTAssertEqual(try fm.attributesOfItem(atPath: library.path)[.posixPermissions] as? NSNumber, permissions)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.path)
        XCTAssertThrowsError(try client.apply(change)) { XCTAssertEqual($0 as? SSHOrganizeError, .invalidBin) }
        XCTAssertEqual((try fm.attributesOfItem(atPath: bin.path)[.posixPermissions] as? NSNumber)?.intValue, 0o755)
        XCTAssertTrue(fm.fileExists(atPath: library.appendingPathComponent(original.name).path))
    }
}

extension SSHOrganizationTests {
    @MainActor
    func testUncertainCommitAfterConflictStopsTheBatchAndRemainsVisible() throws {
        try withLibrary(organize: true) { browser, remote, _ in
            let store = SSHLibraryStore.shared
            let first = try XCTUnwrap(browser.session.items.first { $0.name == "Photo1.jpg" })
            let second = try XCTUnwrap(browser.session.items.first { $0.name == "Photo3.jpg" })
            let a = try store.selection([first])
            let b = try store.selection([second])
            let changes = try [store.rename(a, to: second.name), store.rename(b, to: "Maybe.jpg"),
                               store.rename(a, to: "Unexpected.jpg")]
            let counts = NSLock()
            var begins = 0
            store.setOrganizerForTesting(remote) { library, needed in
                try Wire(library, needed) { op, send in
                    if op == "begin" { counts.withLock { begins += 1 } }
                    if op == "commit" { throw SSHLibraryError.connection }
                    return try send()
                }
            }
            XCTAssertTrue(browser.runSSHChanges(changes, verb: L("重命名")))
            XCTAssertTrue(spin { !browser.fileOperations.hasPendingWrites && !browser.scanning })
            XCTAssertEqual(counts.withLock { begins }, 2)
            XCTAssertTrue(browser.statusTextForTesting.contains(SSHOrganizeError.uncertain.localizedDescription),
                          browser.statusTextForTesting)
            XCTAssertTrue(browser.statusTextForTesting.contains(second.name))
            XCTAssertNil(browser.sshHistory(false))
            XCTAssertTrue(fm.fileExists(atPath: library.appendingPathComponent(first.name).path))
            XCTAssertTrue(fm.fileExists(atPath: library.appendingPathComponent(second.name).path))
        }
    }

    @MainActor
    func testRemoteDropHonorsOriginalSelectionAndRejectsExternalStaleOrRevokedInputs() throws {
        try withLibrary(organize: true) { browser, remote, _ in
            let session = browser.session
            let row = try XCTUnwrap(session.items.first { $0.name == "Photo1.jpg" })
            let other = try XCTUnwrap(session.items.first { $0.name == "Photo3.jpg" })
            let folder = try XCTUnwrap(session.items.first(where: \.isDirectory))
            let table = browser.listController.table
            let drag = FileHistoryIntegrationTests.TestDrag()
            drag.draggingDestinationWindow = browser.window
            defer { drag.draggingPasteboard.releaseGlobally() }
            let receiver = MediaDropReceiver()
            XCTAssertTrue(receiver.validate(drag, browser: browser, over: folder).isEmpty)
            drag.draggingSource = table
            table.draggedMedia = [row]
            XCTAssertEqual(receiver.validate(drag, browser: browser, over: folder), .copy)
            table.draggedMedia = [other]
            XCTAssertFalse(receiver.accept(drag, browser: browser, over: folder))
            table.draggedMedia = [row]
            XCTAssertEqual(receiver.validate(drag, browser: browser, over: folder), .copy)
            XCTAssertFalse(receiver.accept(drag, browser: browser, over: nil))
            drag.draggingSourceOperationMask = .move
            XCTAssertEqual(receiver.validate(drag, browser: browser, over: folder), .move)
            XCTAssertTrue(receiver.accept(drag, browser: browser, over: folder))
            XCTAssertTrue(spin { !browser.fileOperations.hasPendingWrites && !browser.scanning })
            XCTAssertTrue(fm.fileExists(atPath: library.appendingPathComponent("folder.jpg/Photo1.jpg").path))
            XCTAssertTrue(fm.fileExists(atPath: library.appendingPathComponent(other.name).path))
            let fresh = try XCTUnwrap(session.items.first(where: \.isDirectory))
            table.draggedMedia = [other]
            XCTAssertEqual(receiver.validate(drag, browser: browser, over: fresh), .move)
            try SSHLibraryStore.shared.makeReadOnly(remote)
            XCTAssertFalse(receiver.accept(drag, browser: browser, over: fresh))
            XCTAssertTrue(fm.fileExists(atPath: library.appendingPathComponent(other.name).path))
        }
    }
}
