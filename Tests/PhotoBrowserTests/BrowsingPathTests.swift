import AppKit
import XCTest
@testable import PhotoBrowser
@testable import PhotoBrowserCore

/// mountedVolumeURLs、打开面板、拖放等给的是桥接 URL。直接从字符串新建 Swift URL
/// 会漏掉 NSURL.standardizingPath → _NSFileExists → stat 这条同步查询路径。
private final class TrackedFileURL: NSURL, @unchecked Sendable {
    private(set) var mainThreadQueries = 0

    override var standardizingPath: URL? {
        if Thread.isMainThread { mainThreadQueries += 1 }
        return super.standardizingPath
    }
}

final class BrowsingPathTests: XCTestCase {
    func testHostedTestsKeepAppCachePreferencesAndPasteboardPrivate() {
        XCTAssertTrue(BrowserStorage.isTesting)
        XCTAssertFalse(BrowserStorage.defaults === UserDefaults.standard)
        XCTAssertNotEqual(AppPreferences.pasteboard.name, NSPasteboard.Name.general)
        for root in [DirectoryIndexCache.defaultRoot(), ThumbnailCache.defaultRoot()] {
            XCTAssertEqual(root.deletingLastPathComponent().deletingLastPathComponent().browsingPath,
                           FileManager.default.temporaryDirectory.browsingPath)
        }
    }

    func testDirectoryKeysPreserveSpellingAndDirectoryTypeWithoutExistenceChecks() {
        let folder = TrackedFileURL(fileURLWithPath: "/Volumes/RAW//./2024/相册 #1%2F", isDirectory: true)
        let expected = "/Volumes/RAW/2024/相册 #1%2F"
        let url = folder as URL
        XCTAssertEqual(url.browsingPath, expected)
        let directory = url.browsingDirectoryURL
        XCTAssertEqual(directory.path, expected)
        XCTAssertTrue(directory.hasDirectoryPath)
        XCTAssertEqual(directory.deletingLastPathComponent().browsingPath, "/Volumes/RAW/2024")
        XCTAssertEqual(URL(fileURLWithPath: "/", isDirectory: true).browsingPath, "/")
        XCTAssertEqual(folder.mainThreadQueries, 0)
    }

    func testScrollingBridgedFolderTilesDoesNotProbeTheVolume() {
        let base = FileManager.default.temporaryDirectory.path
        let folder = TrackedFileURL(fileURLWithPath: base + "/RAW 目录 #1%/2024", isDirectory: true)
        let url = folder as URL
        let provider = FolderPreviewProvider()
        // 停住工作队列，保留滚动时实际走的订阅、裁剪和缓存路径。
        provider.setPaused(true)
        provider.notifyUserInteraction()
        provider.setVisibleFolders([url])
        XCTAssertNil(provider.cachedPreview(folder: url, quadrant: 180))
        provider.request(folder: url, quadrant: 180, subscriber: 1, isNetwork: true) { _ in
            XCTFail("暂停期间不应解码")
        }
        provider.setVisibleFolders([url])
        XCTAssertEqual(provider.pendingCountForTesting, 1)
        provider.setVisibleFolders([])
        XCTAssertEqual(provider.pendingCountForTesting, 0)
        provider.invalidate([url])
        XCTAssertEqual(folder.mainThreadQueries, 0)
    }

    func testSidebarAndDirectoryMemoryLookupDoNotProbeTheVolume() {
        let folder = TrackedFileURL(fileURLWithPath: FileManager.default.temporaryDirectory.path,
                                    isDirectory: true)
        let url = folder as URL
        let sidebar = SidebarView(frame: .zero)
        sidebar.selectDirectory(url)
        let index = DirectoryIndexCache(persistsToDisk: false)
        XCTAssertNil(index.memorySnapshot(for: url))
        index.releaseHistory(keeping: url)
        XCTAssertEqual(folder.mainThreadQueries, 0)
    }

    func testMediaCacheLookupsUseTheListedVersionWithoutProbingTheFile() {
        let file = TrackedFileURL(fileURLWithPath: "/Volumes/Share/2024/视频 01.mov", isDirectory: false)
        let url = file as URL
        let stamp = MediaVersion(size: 40, modified: 123, fileID: 1)
        let key = ThumbnailCache.Key(url: url, pixelSize: 256, stamp: stamp)
        XCTAssertEqual(key.path, file.path)
        XCTAssertEqual(key.stamp, stamp)
        XCTAssertNil(ThumbnailMemoryStore().preview(url: url, version: stamp, edge: 256))
        XCTAssertNil(VideoPosterStore().cachedInfo(for: url, stamp: stamp))
        let metadata = MetadataStore()
        XCTAssertNil(metadata.cached(for: url, stamp: stamp))
        metadata.invalidate(url)
        XCTAssertEqual(file.mainThreadQueries, 0)
    }

    func testDragFeedbackChecksPathsWithoutProbingEitherVolume() {
        let folder = TrackedFileURL(fileURLWithPath: "/Volumes/Share/Photos", isDirectory: true)
        let file = TrackedFileURL(fileURLWithPath: "/Volumes/Other/01.jpg", isDirectory: false)
        let dest = folder as URL
        let src = file as URL
        XCTAssertEqual(MediaDrag.plan(urls: [src], to: dest, mask: .copy)?.urls, [src])
        XCTAssertNil(MediaDrag.plan(urls: [src], to: src.deletingLastPathComponent(), mask: .move))
        XCTAssertNil(MediaDrag.plan(urls: [dest], to: dest.appendingPathComponent("2024", isDirectory: true),
                                    mask: .move))
        XCTAssertEqual(folder.mainThreadQueries, 0)
        XCTAssertEqual(file.mainThreadQueries, 0)
    }
}
