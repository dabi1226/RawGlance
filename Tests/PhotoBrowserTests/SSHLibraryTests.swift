import AppKit
import XCTest
@testable import PhotoBrowser
@testable import PhotoBrowserCore

/// The real bundled protocol over pipes. The helper itself has no intention
/// of running SSH in these tests, even for reconnect or cancellation.
final class SSHLibraryTests: WallTestCase {
    func fixture(_ folder: URL? = nil) throws -> SSHLibrary {
        let path = try XCTUnwrap(realpath((folder ?? library!).path, nil))
        defer { free(path) }
        return try SSHLibrary(name: "相册", host: "fixture.invalid", root: String(cString: path))
    }

    static func start(_ value: SSHLibrary, needed: () -> Bool) throws -> SSHLibraryChannel {
        let url = try XCTUnwrap(SSHProcessChannel.helperURL)
        return try SSHProcessChannel(executable: URL(fileURLWithPath: "/usr/bin/python3"),
            arguments: ["-I", "-B", "-u", url.path], root: value.root, needed: needed)
    }

    private func defaults() -> UserDefaults {
        let domain = "RawGlance.libraries." + UUID().uuidString
        let defaults = UserDefaults(suiteName: domain)!
        addTeardownBlock { defaults.removePersistentDomain(forName: domain) }
        return defaults
    }

    @MainActor func registered(_ value: SSHLibrary, store: SSHLibraryStore = .shared) throws -> () -> Void {
        let enabled = store.enabled
        store.setEnabled(true)
        try store.save(value, replacing: nil)
        store.setConnectionForTesting(value, factory: Self.start)
        return {
            store.remove(value)
            store.setEnabled(enabled)
            DirectoryIndexCache.shared.invalidateDirectory(value.url)
        }
    }

    @MainActor
    func testIdentityIsNotAnSMBPathAndEditsCannotReuseAnOldServer() throws {
        let settings = defaults()
        let store = SSHLibraryStore(defaults: settings, factory: Self.start)
        let first = try fixture()
        XCTAssertFalse(store.enabled)
        XCTAssertThrowsError(try store.save(first, replacing: nil))
        XCTAssertThrowsError(try SSHLibrary(name: "bad", host: "-oProxyCommand", root: first.root))
        XCTAssertThrowsError(try SSHLibrary(name: "bad", host: first.host, root: "/a/../outside"))
        store.setEnabled(true)
        try store.save(first, replacing: nil)
        try store.verify(first) { true }
        let renamed = try SSHLibrary(name: "RAW", host: first.host, root: first.root, replacing: first)
        XCTAssertEqual(first.id, renamed.id)
        try store.save(renamed, replacing: first)
        let reloaded = SSHLibraryStore(defaults: settings, factory: Self.start)
        XCTAssertEqual(reloaded.library(for: first.url), renamed)
        XCTAssertThrowsError(try store.save(first, replacing: nil))
        let replacement = try SSHLibrary(name: "RAW", host: "second", root: first.root, replacing: renamed)
        XCTAssertNotEqual(first.id, replacement.id)
        let old = try store.connection(for: first.url)
        try store.save(replacement, replacing: renamed)
        XCTAssertThrowsError(try old.perform(needed: { true }) { _ in true })
        XCTAssertThrowsError(try store.scan(first.url))
        store.setEnabled(false)
        XCTAssertThrowsError(try store.scan(replacement.url))
        XCTAssertEqual(store.libraries, [replacement])
    }

    @MainActor
    func testStreamRoundTripAndPhotoSamplesExcludeVideosLinksAndHiddenEntries() throws {
        let odd = "雪 #100%? 可见 & ' .jpg"
        try writeJPEG(library.appendingPathComponent(odd))
        for i in 0...102 { try Data().write(to: library.appendingPathComponent("doc\(i).txt")) }
        try Data().write(to: library.appendingPathComponent("movie.mov"))
        try fm.createSymbolicLink(at: library.appendingPathComponent("link"), withDestinationURL: root)
        let remote = try fixture()
        let restore = try registered(remote)
        defer { restore() }
        var partial: [Int] = []
        let entries = try MediaEnumerator.scanStreaming(remote.url, onPartial: { partial.append($0.count) })
        XCTAssertEqual(partial, [96])
        XCTAssertEqual(entries.count, 119)
        XCTAssertFalse(entries.contains { $0.name.hasPrefix(".") || $0.name == "link" })
        XCTAssertEqual(entries.filter(\.isPlayable).map(\.name), ["movie.mov"])
        XCTAssertTrue(entries.allSatisfy { !$0.url.isFileURL && $0.url.sshLibraryID == remote.id })
        XCTAssertEqual(try MediaEnumerator.scan(remote.url), entries, "The root FD must not keep a stale read offset")
        let sample = try MediaEnumerator.sample(remote.url, count: 8)
        XCTAssertEqual(sample.count, 8)
        XCTAssertTrue(sample.allSatisfy(\.isPhoto))
        let item = try XCTUnwrap(entries.first(where: { $0.name.hasPrefix("雪") }))
        XCTAssertEqual(item.url.sshRelativePath, odd)
        XCTAssertEqual(item.url.deletingLastPathComponent().browsingPath, remote.url.browsingPath)
        XCTAssertEqual(VolumeKind.of(item.url), .network)
        XCTAssertFalse(item.url.browsingPath.hasPrefix("/"))
        let result = try SSHLibraryStore.shared.thumbnail(item, edge: 180) { true }
        XCTAssertEqual(result.image.width, 180)
        XCTAssertThrowsError(try MediaEnumerator.scan(remote.url.appendingPathComponent("link")))
        XCTAssertThrowsError(try MediaEnumerator.scan(remote.url.appendingPathComponent(".hidden")))
        let directory = remote.url.appendingPathComponent("folder.jpg", isDirectory: true)
        XCTAssertEqual(URL.directoryForCacheKey(directory.browsingPath), directory)
        XCTAssertEqual(FolderAddressBar.destination(for: directory.libraryPath, relativeTo: remote.url), directory)
        XCTAssertEqual(FolderAddressBar.destination(for: remote.root + "/folder.jpg", relativeTo: directory), directory)
        XCTAssertEqual(FolderAddressBar.destination(for: "..", relativeTo: directory), remote.url)
        XCTAssertNil(FolderAddressBar.destination(for: "../..", relativeTo: directory))
        XCTAssertNil(FolderAddressBar.destination(for: "ssh://other/data", relativeTo: directory))
        XCTAssertNil(URL(string: remote.url.absoluteString + "a%2Fb")?.sshRelativePath)
        XCTAssertNil(URL(string: remote.url.absoluteString + "%2e%2e/x")?.sshRelativePath)
        XCTAssertNil(URL(string: remote.url.absoluteString + "file?host=local")?.sshRelativePath)
    }

    @MainActor
    func testCancellationDoesNotPoisonChannelOrPersistPartialListings() throws {
        let remote = try fixture()
        for i in 0..<650 { try Data().write(to: library.appendingPathComponent("note\(i)")) }
        let restore = try registered(remote)
        defer { restore() }
        var active = true
        XCTAssertThrowsError(try MediaEnumerator.scanStreaming(remote.url, shouldContinue: { active },
            onPartial: { _ in active = false })) { XCTAssertTrue($0 is CancellationError) }
        let items = try MediaEnumerator.scan(remote.url)
        XCTAssertEqual(items.count, 664)
        let storage = root.appendingPathComponent("cache", isDirectory: true)
        let cache = DirectoryIndexCache(root: storage, persistsToDisk: true)
        cache.store(items, for: remote.url)
        XCTAssertEqual(cache.entryCount, 1)
        let other = DirectoryIndexCache(root: storage, persistsToDisk: true)
        XCTAssertEqual(other.localSnapshot(for: remote.url)?.items, items)
        XCTAssertNil(other.localSnapshot(for: library))
        XCTAssertNil(other.localSnapshot(for: try fixture().url))
        XCTAssertNil(other.listing(for: remote.url, validate: false))
        _ = other.purgeSubtree(of: URL(fileURLWithPath: "/", isDirectory: true))
        XCTAssertEqual(other.localSnapshot(for: remote.url)?.items, items)
        let poisoned = DirectoryIndexCache(root: storage, persistsToDisk: true)
        poisoned.store(try MediaEnumerator.scan(library), for: remote.url)
        XCTAssertEqual(poisoned.entryCount, 1)
        XCTAssertNil(DirectoryIndexCache(root: storage, persistsToDisk: true).localSnapshot(for: remote.url))
    }

    @MainActor
    func testChunkedVersionedReadDoesNotLeaveOriginalsOrFollowAReplacement() throws {
        let source = library.appendingPathComponent("大 #?%.DNG")
        var data = Data(repeating: 0x3f, count: 2 * 1024 * 1024 + 37)
        data[data.endIndex - 1] = 0x55
        try data.write(to: source)
        let remote = try fixture()
        let store = SSHLibraryStore(defaults: defaults(), factory: Self.start)
        let restore = try registered(remote, store: store)
        defer { restore() }
        let item = try XCTUnwrap(try store.scan(remote.url).first { $0.url.pathExtension == "DNG" })
        let slice = (data.count - 100)..<data.count
        XCTAssertEqual(try store.read(item, range: slice) { true }, data.subdata(in: slice))
        var local: URL?
        try store.withOriginal(item.url, version: item.version, needed: { true }) { copy in
            local = copy
            XCTAssertTrue(copy.isFileURL)
            XCTAssertNotEqual(copy, source)
            XCTAssertEqual(try Data(contentsOf: copy), data)
            try store.withOriginal(item.url, version: item.version, needed: { true }) {
                XCTAssertEqual($0, copy, "The inspector and preview should share the same in-flight copy")
            }
        }
        XCTAssertFalse(fm.fileExists(atPath: try XCTUnwrap(local).deletingLastPathComponent().path))
        XCTAssertThrowsError(try store.withOriginal(item.url, version: item.version, needed: { true }) {
            local = $0
            throw CancellationError()
        } as Void)
        XCTAssertFalse(fm.fileExists(atPath: try XCTUnwrap(local).path))
        try data.write(to: source, options: .atomic)
        try fm.setAttributes([.modificationDate: item.modified], ofItemAtPath: source.path)
        XCTAssertThrowsError(try store.read(item, range: 0..<1) { true }) {
            XCTAssertEqual($0 as? SSHLibraryError, .changed)
        }
        try fm.removeItem(at: source)
        try fm.createSymbolicLink(at: source, withDestinationURL: library.appendingPathComponent("Photo1.jpg"))
        XCTAssertThrowsError(try store.read(item, range: 0..<1) { true })
    }

    @MainActor
    func testVirtualPathCannotTouchAnIdenticallyNamedLocalFileOrClipboard() throws {
        let remote = try fixture()
        let sentinel = library.appendingPathComponent("Photo1.jpg")
        let original = try Data(contentsOf: sentinel)
        let fake = try XCTUnwrap(remote.resolve(library.path, from: remote.url))
        let file = fake.appendingPathComponent("Photo1.jpg", isDirectory: false)
        XCTAssertEqual(file.path, sentinel.path)
        let stamp = ThumbnailCache.stamp(of: sentinel)
        let item = MediaItem(url: file, name: file.lastPathComponent, kind: .image, isDirectory: false,
                             size: stamp.size, modified: Date(timeIntervalSince1970: stamp.modified),
                             created: Date(timeIntervalSince1970: 0), fileID: stamp.fileID)
        XCTAssertThrowsError(try FileOperations.rename(item, to: fake.appendingPathComponent("gone.jpg")))
        XCTAssertThrowsError(try FileOperations.createFolder(named: "no", in: fake))
        XCTAssertThrowsError(try FileOperations.transfer(file, to: root, move: true) { _,_,_ in })
        XCTAssertThrowsError(try FileOperations.transfer(sentinel, to: fake, move: false) { _,_,_ in })
        XCTAssertThrowsError(try FileOperations.remove(file, expected: item, progress: { _ in }))
        XCTAssertThrowsError(try FileOperations.trash(file, expected: item, trashDirectory: root))
        XCTAssertFalse(fm.fileExists(atPath: library.appendingPathComponent("no").path))
        XCTAssertEqual(try Data(contentsOf: sentinel), original)
        XCTAssertNotEqual(ThumbnailCache.stamp(of: file), stamp)
        XCTAssertNil(ThumbnailDecoder.readHead(url: file, limit: 4))
        XCTAssertNil(try ThumbnailDecoder.decodeQuickly(url: file, maxPixelSize: 100))
        XCTAssertThrowsError(try ThumbnailDecoder.decode(url: file, maxPixelSize: 100))
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("unchanged", forType: .string)
        let canvas = ImageCanvas(frame: .zero)
        canvas.displayedURL = file
        XCTAssertNil(canvas.draggableFileURL)
        canvas.displayedURL = sentinel
        XCTAssertEqual(canvas.draggableFileURL, sentinel)
        XCTAssertFalse(MediaDrag.write([file], to: board))
        XCTAssertEqual(board.string(forType: .string), "unchanged")
    }
}

extension SSHLibraryTests {
    @MainActor
    func testBrowserNeverUsesMountsAndDisablesFileWritersForLibraryOnly() throws {
        let remote = try fixture()
        let restore = try registered(remote)
        defer { restore() }
        let browser = BrowserController()
        defer { browser.stopMediaTasks(); browser.window?.orderOut(nil) }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        browser.pathPasteboard = board
        browser.session.mountedNetworkPaths = { XCTFail("A virtual library does not consult SMB mounts"); return [] }
        browser.open(remote.url)
        XCTAssertTrue(spin { !browser.scanning && browser.session.items.count == 14 })
        let photo = try XCTUnwrap(browser.session.items.first(where: \.isPhoto))
        browser.session.select(photo.url)
        XCTAssertEqual(browser.session.current, photo)
        XCTAssertTrue(browser.isReadOnlyLibrary)
        XCTAssertFalse(browser.canAcceptFileDrop)
        XCTAssertTrue(browser.deletionTargets.isEmpty)
        XCTAssertFalse(browser.session.rename(photo, to: "changed.jpg"))
        XCTAssertFalse(browser.transferFiles([library], to: remote.url, move: false))
        let menu = MediaContextMenu.make(browser: browser, clickedItem: photo)
        let background = MediaContextMenu.make(browser: browser, clickedItem: nil)
        for action in [#selector(BrowserController.moveToTrash), #selector(BrowserController.renameSelection),
                       #selector(BrowserController.deletePermanently), #selector(BrowserController.newFolder),
                       #selector(BrowserController.cutSelection), #selector(BrowserController.copySelection),
                       #selector(BrowserController.pasteSelection), #selector(BrowserController.showQuickLook),
                       #selector(BrowserController.revealInFinder), #selector(BrowserController.goUp)] {
            XCTAssertFalse(browser.validateMenuItem(NSMenuItem(title: "", action: action, keyEquivalent: "")), "\(action)")
            XCTAssertFalse((menu.items + background.items).contains { $0.action == action })
        }
        browser.goUp()
        XCTAssertEqual(browser.session.directory, remote.url)
        browser.copyFilePaths()
        XCTAssertEqual(board.string(forType: .string), remote.displayPath(for: photo.url))
        let child = try XCTUnwrap(browser.session.items.first(where: \.isDirectory))
        browser.activateItem(child)
        XCTAssertTrue(spin { !browser.scanning && browser.session.directory == child.url })
        let selected = try XCTUnwrap(browser.sidebarRowSummariesForTesting.firstIndex { $0.title == remote.name })
        XCTAssertEqual(browser.sidebarSelectedRowForTesting, selected)
        browser.goBack()
        XCTAssertTrue(spin { !browser.scanning && browser.session.directory == remote.url })
        browser.goForward()
        XCTAssertTrue(spin { !browser.scanning && browser.session.directory == child.url })
        SSHLibraryStore.shared.remove(remote)
        XCTAssertNil(browser.session.directory)
        XCTAssertTrue(browser.session.items.isEmpty)
        browser.goBack()
        XCTAssertNil(browser.session.directory, "An obsolete history entry must not revive the library")
        browser.session.mountedNetworkPaths = { [] }
        browser.open(library)
        XCTAssertTrue(spin { !browser.scanning && browser.session.items.count == 14 })
        XCTAssertFalse(browser.isReadOnlyLibrary)
        XCTAssertTrue(browser.canAcceptFileDrop)
    }

    @MainActor
    func testGridListCollagePreviewAndInspectorUseRealHelperAndLocalCaches() throws {
        let remote = try fixture()
        let restore = try registered(remote)
        defer { restore() }
        let photos = try MediaEnumerator.scan(remote.url).filter(\.isPhoto)
        let disk = ThumbnailCache(root: root.appendingPathComponent("render-cache"))
        defer { disk.closeTestDatabase() }
        let grid = ThumbnailPipeline(maxPixelSize: 512, diskCache: disk)
        let list = ThumbnailPipeline(maxPixelSize: 128, diskCache: disk)
        defer { grid.setPaused(true); list.setPaused(true) }
        grid.configureMediaDecoding(volume: .network, tier: .large)
        grid.reset(items: photos)
        list.configureMediaDecoding(volume: .network, tier: .small)
        list.reset(items: photos)
        grid.request(indices: [0])
        list.request(indices: [1])
        let preview = PreviewPipeline()
        defer { preview.suspend() }
        preview.reset(items: photos, displayable: IndexSet(integersIn: photos.indices), volume: .network)
        var frame: DecodedPreview?
        preview.onReady = { _, value in frame = value }
        preview.onFailure = { _, reason in XCTFail(reason) }
        _ = preview.select(index: 0, pixels: 1024, direction: 0, prefetchNeighbors: false)
        let provider = FolderPreviewProvider(diskCache: disk)
        var collage = 0
        provider.request(folder: remote.url, quadrant: 90, isNetwork: true) { collage = $0?.imageCount ?? 0 }
        XCTAssertTrue(spin { frame != nil && grid.preview(at: 0) != nil && list.preview(at: 1) != nil && collage == 4 })
        XCTAssertEqual(grid.preview(at: 0)?.image.width, 512)
        XCTAssertEqual(list.preview(at: 1)?.image.width, 128)
        XCTAssertGreaterThan(try XCTUnwrap(frame?.image.width), 512)
        XCTAssertTrue(disk.flush())
        XCTAssertGreaterThan(disk.cachedSubtree(of: remote.url).count, 0)
        XCTAssertEqual(disk.cachedSubtree(of: library).count, 0)
        let used = try XCTUnwrap(disk.topLevelUsage().first { $0.path == remote.url.browsingPath })
        XCTAssertEqual(used.count, disk.cachedSubtree(of: URL.directoryForCacheKey(used.path)).count)
        let photo = photos[0]
        var temp: URL?
        let inspector = MetadataStore { local, _, _ in
            temp = local
            let path = local.deletingLastPathComponent().path
            guard local.isFileURL, FileManager.default.fileExists(atPath: local.path) else { throw CocoaError(.fileNoSuchFile) }
            return ExifMetadata(executable: "fixture", version: nil,
                                tags: [ExifTag(group: "File", name: "Directory", raw: path),
                                       ExifTag(group: "File", name: "FilePermissions", raw: "0600"),
                                       ExifTag(group: "File", name: "FileAccessDate", raw: "temporary")],
                                invocation: local.path)
        }
        var info: Result<ExifMetadata, Error>?
        _ = inspector.request(for: photo.url, stamp: photo.version) { info = $0 }
        XCTAssertTrue(spin { info != nil })
        let metadata = try XCTUnwrap(info).get()
        XCTAssertEqual(metadata.invocation, photo.url.libraryPath)
        XCTAssertEqual(metadata.tags.first?.raw, remote.displayPath(for: remote.url))
        XCTAssertEqual(metadata.tags.count, 1)
        XCTAssertFalse(fm.fileExists(atPath: try XCTUnwrap(temp).path))
        _ = disk.purgeSubtree(of: remote.url)
        XCTAssertEqual(disk.cachedSubtree(of: remote.url).count, 0)
    }

    @MainActor
    func testFailedSessionReconnectsThroughSSHAndClearsOldError() throws {
        let remote = try fixture()
        let restore = try registered(remote)
        defer { restore() }
        var count = 0
        SSHLibraryStore.shared.setConnectionForTesting(remote) { value, needed in
            count += 1
            if count == 1 { throw SSHLibraryError.connection }
            return try Self.start(value, needed: needed)
        }
        let session = BrowserSession()
        session.mountedNetworkPaths = { XCTFail("SSH recovery must not check the mount table"); return [] }
        var statuses = [BrowserSession.StatusKind]()
        session.onStatus = { _, kind in statuses.append(kind) }
        session.load(remote.url)
        XCTAssertTrue(spin { session.loadError != nil && !session.isLoading })
        XCTAssertFalse(session.waitingForNetworkMount)
        XCTAssertTrue(spin(seconds: 6) { session.loadError == nil && !session.isLoading && session.items.count == 14 })
        XCTAssertEqual(statuses.last, .directoryDone)
        XCTAssertEqual(count, 2)
        session.closeLibrary()
    }

    @MainActor
    func testSettingsProbeIsCancellableAndPersistsOnlyVerifiedLibraries() throws {
        let preferences = defaults()
        let store = SSHLibraryStore(defaults: preferences, factory: Self.start)
        let model = SSHLibrarySettingsModel(store: store)
        let remote = try fixture()
        model.setEnabled(true)
        model.edit()
        model.verifyAndSave(name: remote.name, host: remote.host, root: remote.root)
        model.cancel()
        XCTAssertTrue(store.libraries.isEmpty)
        model.edit()
        model.verifyAndSave(name: "Bad", host: remote.host, root: remote.root + "/missing")
        XCTAssertTrue(spin { !model.checking && model.error != nil })
        XCTAssertTrue(store.libraries.isEmpty)
        model.verifyAndSave(name: remote.name, host: remote.host, root: remote.root)
        XCTAssertTrue(spin { !model.checking && model.draft == nil })
        XCTAssertEqual(store.libraries.first?.root, remote.root)
        let saved = SSHLibraryStore(defaults: preferences, factory: Self.start)
        XCTAssertEqual(saved.libraries, store.libraries)
        XCTAssertTrue(saved.enabled)
        model.setEnabled(false)
        XCTAssertEqual(store.libraries.count, 1)
        XCTAssertNil(store.library(for: try XCTUnwrap(store.libraries.first).url))
    }
}

extension SSHLibraryTests {
    @MainActor
    func testRemoteRAFReadsOnlyTheHeaderAndTheEmbeddedJPEGAtBothSizes() throws {
        let remote = try fixture()
        let restore = try registered(remote)
        defer { restore() }
        let jpeg = try Data(contentsOf: library.appendingPathComponent("Photo1.jpg"))
        var bytes = Data("FUJIFILMCCD-RAW ".utf8)
        bytes.append(Data(count: 84 - bytes.count))
        let offset = 1024 * 1024
        for value in [offset, jpeg.count] {
            withUnsafeBytes(of: UInt32(value).bigEndian) { bytes.append(contentsOf: $0) }
        }
        bytes.append(Data(count: offset - bytes.count))
        bytes.append(jpeg)
        bytes.append(Data(count: 2 * 1024 * 1024))
        let source = library.appendingPathComponent("sample.raf")
        try bytes.write(to: source)
        let photo = try XCTUnwrap(try MediaEnumerator.scan(remote.url).first { $0.name == "sample.raf" })
        for edge in [128, 768] {
            let image = try SSHLibraryStore.shared.thumbnail(photo, edge: edge) { true }
            XCTAssertEqual(image.image.width, edge)
            XCTAssertEqual(image.bytesRead, 512 * 1024 + jpeg.count)
            XCTAssertEqual(image.sourceDimensions?.width, 1200)
            XCTAssertLessThan(image.bytesRead, bytes.count)
        }
        XCTAssertEqual(try Data(contentsOf: source), bytes)
    }
}

extension SSHLibraryTests {
    @MainActor
    func testRejectsInvalidPagesAndStopsAfterOneRetryForChangingFolders() throws {
        let remote = try fixture()
        let store = SSHLibraryStore(defaults: defaults(), factory: Self.start)
        let restore = try registered(remote, store: store)
        defer { restore() }
        for name in ["/", ".", "..", ".hidden", "a/b", "x\0y"] {
            var page = Data(count: 35)
            page[0] = UInt8(name.utf8.count)
            page.append(contentsOf: name.utf8)
            var items = [MediaItem]()
            var seen = Set<Data>()
            XCTAssertThrowsError(try SSHLibraryStore.appendPage(page, in: remote.url, to: &items, seen: &seen, sample: false))
            XCTAssertTrue(items.isEmpty)
        }
        final class Changing: SSHLibraryChannel {
            var attempts = 0
            var stable = false
            func list(_ path: String, limit: Int, sample: Bool, needed: () -> Bool,
                      page: (Data) throws -> Void) throws -> SSHListingInfo {
                attempts += 1
                var row = Data(count: 35)
                row[0] = 1
                row.append(65)
                try page(row)
                if stable && attempts == 2 { return SSHListingInfo(count: 1, folder: nil) }
                throw SSHLibraryError.changed
            }
            func preview(_ file: SSHFileRequest, edge: Int, needed: () -> Bool) throws -> SSHLibraryReply {
                throw SSHLibraryError.unavailable
            }
            func read(_ file: SSHFileRequest, start: Int, length: Int, needed: () -> Bool) throws -> Data {
                throw SSHLibraryError.unavailable
            }
            func stop() {}
        }
        let channel = Changing()
        store.setConnectionForTesting(remote) { _,_ in channel }
        XCTAssertThrowsError(try store.scan(remote.url))
        XCTAssertEqual(channel.attempts, 2)
        channel.stable = true
        channel.attempts = 0
        XCTAssertEqual(try store.scan(remote.url).map(\.name), ["A"])
        XCTAssertEqual(channel.attempts, 2)
    }
}

extension SSHLibraryTests {
    func testExitRemovesLiveCopiesAndCrashRecoverySkipsOtherReadersAndUnknownFiles() throws {
        let folder = root.appendingPathComponent("SSHOriginals", isDirectory: true)
        let active = SSHOriginalFiles(root: folder)
        let (live, handle) = try active.create(UUID().uuidString, name: "live.dng")
        try handle.write(contentsOf: Data([1]))
        try handle.close()
        let unrelated = folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: unrelated, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let sentinel = unrelated.appendingPathComponent("original.dng")
        try Data([3]).write(to: sentinel)
        let abandoned: URL
        do {
            let previous = SSHOriginalFiles(root: folder)
            let (url, writer) = try previous.create(UUID().uuidString, name: "abandoned.jpg")
            try writer.write(contentsOf: Data([2]))
            try writer.close()
            abandoned = url
            // Simulate abnormal exit by releasing the lock without cleanup.
            withExtendedLifetime(previous) {}
        }
        XCTAssertTrue(fm.fileExists(atPath: abandoned.path))
        let next = SSHOriginalFiles(root: folder)
        let (other, writing) = try next.create(UUID().uuidString, name: "pending.jpg")
        XCTAssertFalse(fm.fileExists(atPath: abandoned.path))
        XCTAssertEqual(try Data(contentsOf: live), Data([1]))
        XCTAssertEqual(try Data(contentsOf: sentinel), Data([3]))
        next.shutdown()
        XCTAssertFalse(fm.fileExists(atPath: other.path))
        XCTAssertThrowsError(try next.create(UUID().uuidString, name: "late.jpg"))
        try writing.close()
        XCTAssertTrue(fm.fileExists(atPath: live.path))
        active.shutdown()
        XCTAssertFalse(fm.fileExists(atPath: live.path))
        XCTAssertTrue(fm.fileExists(atPath: sentinel.path))
    }
}

extension SSHLibraryTests {
    @MainActor
    func testOldSharePreferenceDoesNotEnableOrCreateAnSSHLibrary() throws {
        let prefs = defaults()
        let old = try JSONSerialization.data(withJSONObject: [
            "enabled": true,
            "mapping": ["originalMount": "/Volumes/Photos", "subfolder": "", "host": "fixture.invalid",
                        "remote": "/data/Photos", "share": ["server": "fixture", "share": "Photos", "account": "test"]]
        ])
        prefs.set(old, forKey: "NASPreview.V1")
        let store = SSHLibraryStore(defaults: prefs, factory: { _, _ in
            XCTFail("A saved share must never trigger SSH")
            throw SSHLibraryError.connection
        })
        let model = SSHLibrarySettingsModel(store: store)
        XCTAssertFalse(model.enabled)
        XCTAssertTrue(model.libraries.isEmpty)
        model.setEnabled(true)
        XCTAssertTrue(model.libraries.isEmpty)
        XCTAssertEqual(prefs.data(forKey: "NASPreview.V1"), old)
    }

    @MainActor
    func testNetworkFileAndLibraryCannotBorrowEachOthersReadersOrThumbnails() throws {
        let remote = try fixture()
        let restore = try registered(remote)
        defer { restore() }
        let mounted = try XCTUnwrap(try MediaEnumerator.scan(library, volume: .network).first(where: \.isPhoto))
        let folder = try XCTUnwrap(remote.resolve(library.path, from: remote.url))
        let virtual = MediaItem(url: folder.appendingPathComponent(mounted.name, isDirectory: false),
            name: mounted.name, kind: mounted.kind, isDirectory: false, size: mounted.size,
            modified: mounted.modified, created: mounted.created, fileID: mounted.fileID)
        XCTAssertEqual(virtual.url.path, mounted.url.path)
        let counter = NSLock()
        var attempts = 0
        SSHLibraryStore.shared.setConnectionForTesting(remote) { _, _ in
            counter.withLock { attempts += 1 }
            throw SSHLibraryError.connection
        }
        let grid = ThumbnailPipeline(maxPixelSize: 512, upgradesThumbnails: true)
        defer { grid.setPaused(true) }
        grid.configureMediaDecoding(volume: .network, tier: .large)
        var failure: (URL, Error)?
        grid.onNetworkReadFailure = { failure = ($0, $1) }
        grid.reset(items: [mounted])
        grid.request(indices: [0])
        XCTAssertTrue(spin { grid.preview(at: 0) != nil || failure != nil })
        XCTAssertNotNil(grid.preview(at: 0))
        XCTAssertNil(failure)
        XCTAssertEqual(counter.withLock { attempts }, 0)

        grid.reset(items: [virtual])
        grid.request(indices: [0])
        XCTAssertTrue(spin { grid.preview(at: 0) != nil || failure != nil })
        XCTAssertNil(grid.preview(at: 0))
        XCTAssertEqual(failure?.0, virtual.url)
        XCTAssertEqual(failure?.1 as? SSHLibraryError, .connection)
        XCTAssertEqual(counter.withLock { attempts }, 1)
    }
}
