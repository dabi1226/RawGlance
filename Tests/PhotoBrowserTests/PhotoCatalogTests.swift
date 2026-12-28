import XCTest
import ImageIO
import UniformTypeIdentifiers
@testable import PhotoBrowser
@testable import PhotoBrowserCore

final class PhotoCatalogTests: WallTestCase {
    func testLateCameraAndLiveMetadataDoNotCrossSameStampReplacement() throws {
        let cache = ThumbnailCache(root: cacheDir, byteLimit: 0)
        let session = BrowserSession(cache: cache)
        let file = library.appendingPathComponent("Photo1.jpg")
        let modified = Date(timeIntervalSince1970: 1_700_000_000)
        try fm.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)
        load(session, library)
        let first = try XCTUnwrap(session.items.first { $0.url == file })
        let info = PhotoMetadata(camera: "First", liveID: "Old")
        session.mergeMetadata(info, for: first)
        try Data(contentsOf: file).write(to: file, options: .atomic)
        try fm.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)
        session.refresh(forceRescan: true)
        XCTAssertTrue(spin { !session.isLoading && !session.photoCatalog.loadingCache })
        let next = try XCTUnwrap(session.items.first { $0.url == file })
        XCTAssertNotEqual(first.fileID, next.fileID)
        XCTAssertFalse(LivePhotoPair.unchanged(first))
        session.mergeMetadata(info, for: first)
        XCTAssertNil(session.metadata(for: next))
        XCTAssertNil(session.photoCatalog.counts.cameras["First"])
        session.mergeMetadata(PhotoMetadata(camera: "Second"), for: next)
        XCTAssertEqual(session.metadata(for: next)?.camera, "Second")
        XCTAssertNil(session.metadata(for: next)?.liveID)
    }

    private func load(_ session: BrowserSession, _ folder: URL) {
        session.load(folder)
        XCTAssertTrue(spin { !session.isLoading && !session.photoCatalog.loadingCache })
        XCTAssertNil(session.loadError)
    }

    private var cacheDir: URL { root.appendingPathComponent("Cache", isDirectory: true) }

    func testRemovalKeepsUnchangedPhotoCountsAndInvalidatesLateLiveComponents() throws {
        let cache = ThumbnailCache(root: cacheDir, byteLimit: 0)
        let session = BrowserSession(cache: cache)
        let movie = library.appendingPathComponent("Photo1.MOV")
        try Data().write(to: movie)
        load(session, library)
        func named(_ name: String) throws -> MediaItem {
            try XCTUnwrap(session.unfilteredItems.first { $0.name == name })
        }
        let still = try named("Photo1.jpg"), clip = try named("Photo1.MOV")
        let second = try named("Photo3.jpg"), keep = try named("Photo5.jpg")
        let known = PhotoMetadata(camera: "A", lens: "35", date: "2026-12-27")
        let live = PhotoMetadata(camera: "B", lens: "50", date: "2026-12-25", liveID: "shared-id")
        let video = PhotoMetadata(liveID: "shared-id")
        session.mergeMetadata(live, for: still)
        session.mergeMetadata(video, for: clip)
        for item in [second, keep] { session.mergeMetadata(known, for: item) }
        let catalog = session.photoCatalog
        XCTAssertTrue(catalog.isLiveComponent(still))
        XCTAssertEqual(catalog.pendingCount, 9)
        session.filters = PhotoFilters(cameras: ["A"])
        session.setSort(key: .name, ascending: false)
        session.select(keep.url)
        session.forget([clip.url, second.url])
        XCTAssertEqual(session.currentURL, keep.url)
        XCTAssertFalse(catalog.isLiveComponent(still))
        XCTAssertTrue(catalog.liveCatalog.movies.isEmpty)
        XCTAssertEqual(catalog.counts.cameras, ["A": 1, "B": 1])
        XCTAssertEqual(catalog.counts.lenses, ["35": 1, "50": 1])
        XCTAssertEqual(catalog.pendingCount, 9)
        XCTAssertFalse(catalog.loadingCache)
        session.forget([still.url])
        session.mergeMetadata(live, for: still)
        session.mergeMetadata(video, for: clip)
        cache.mergePhotoMetadata([(second, known), (clip, video)])
        RunLoop.main.run(until: Date().addingTimeInterval(0.16))
        XCTAssertEqual(catalog.counts.cameras, ["A": 1])
        XCTAssertEqual(catalog.counts.dates, ["2026-12-27": 1])
        XCTAssertTrue(catalog.counts.liveMovies.isEmpty)
        XCTAssertEqual(catalog.counts.inspectedMovies, 0)
        XCTAssertNil(session.metadata(for: still))
        XCTAssertNil(session.metadata(for: second))
        XCTAssertEqual(session.metadata(for: keep)?.camera, "A")
        XCTAssertEqual(session.items.filter(\.isPhoto), [keep])
        session.filters = PhotoFilters()
        session.refresh(forceRescan: true)
        XCTAssertTrue(spin { !session.isLoading && !catalog.loadingCache })
        XCTAssertNotNil(session.index(of: clip.url))
        XCTAssertTrue(catalog.isLiveComponent(still), "重扫发现文件仍在时，必须丢弃临时排除项")
        XCTAssertEqual(catalog.counts.cameras, ["A": 2, "B": 1])
    }

    func testMultiValueFiltersUseCameraDateAndUnfilteredCounts() throws {
        let session = BrowserSession(cache: ThumbnailCache(root: cacheDir)) { _, _ in
            XCTFail("打开目录、搜索、排序都不得补读原件")
            return []
        }
        load(session, library)
        let photos = session.items.filter(\.isPhoto)
        XCTAssertEqual(photos.count, 12)
        XCTAssertEqual(session.photoCatalog.pendingCount, 12)
        let first = PhotoMetadata(camera: "Alpha", lens: "35", date: "2023:05:19 23:59:59")
        let second = PhotoMetadata(camera: "Beta", lens: "35", date: "2023-05-20")
        for (photo, details) in zip(photos, [first, second, first, PhotoMetadata(camera: "Alpha", lens: "50")]) {
            session.mergeMetadata(details, for: photo)
        }

        session.filters = PhotoFilters(extensions: ["JPG", "JPEG"], cameras: ["Alpha", "Beta"], lenses: ["35"],
                                       dates: ["2023-05-19", "2023-05-20"])
        XCTAssertEqual(session.items.filter(\.isPhoto), Array(photos.prefix(3)))
        XCTAssertEqual(session.photoCatalog.counts.cameras, ["Alpha": 3, "Beta": 1])
        XCTAssertEqual(session.photoCatalog.pendingCount, 9)
        session.filters.dates = ["2023-05-19"]
        XCTAssertEqual(session.items.filter(\.isPhoto), [photos[0], photos[2]])
        session.selectAll()
        XCTAssertEqual(session.selectedItems.count, 2)
        XCTAssertFalse(session.selectedItems.contains(where: \.isDirectory))
        session.searchText = photos[2].name
        XCTAssertEqual(session.items, [photos[2]])
        XCTAssertEqual(session.photoCatalog.counts.lenses["35"], 3)
        session.searchText = ""
        session.filters = PhotoFilters(lenses: [""])
        XCTAssertTrue(session.items.allSatisfy(\.isDirectory), "未读不等于无镜头记录")
        session.mergeMetadata(PhotoMetadata(inspected: true), for: photos[5])
        XCTAssertTrue(spin { session.items.contains(photos[5]) })
        XCTAssertEqual(session.items.filter(\.isPhoto), [photos[5]])
        session.filters = PhotoFilters()
        XCTAssertEqual(session.items, session.unfilteredItems.sorted { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        })
    }

    func testManualReadingSkipsKnownAndNonPhotosAndSurvivesRelaunch() throws {
        let cache = ThumbnailCache(root: cacheDir)
        let all = try MediaEnumerator.scan(library).filter(\.isPhoto)
        let known = try XCTUnwrap(all.first)
        let unknown = try XCTUnwrap(all.last)
        let details = PhotoMetadata(camera: "One", lens: "35mm", date: "2026-12-26")
        cache.mergePhotoMetadata(all.dropLast().map { ($0, details) } + [(unknown, PhotoMetadata(camera: "Two"))])
        let session = BrowserSession(cache: cache) { batch, _ in
            XCTAssertFalse(Thread.isMainThread)
            XCTAssertEqual(batch, [unknown])
            return [(unknown, PhotoMetadata(lens: "50mm", inspected: true))]
        }
        load(session, library)
        XCTAssertEqual(session.photoCatalog.pendingCount, 1)
        session.filters.cameras = ["One"]
        session.photoCatalog.inspectMissing()
        XCTAssertTrue(spin { session.photoCatalog.progress == nil })
        XCTAssertEqual(session.photoCatalog.pendingCount, 0)
        XCTAssertEqual(session.metadata(for: unknown)?.camera, "Two")
        XCTAssertEqual(session.metadata(for: unknown)?.lens, "50mm")
        XCTAssertNil(session.photoCatalog.failure)
        XCTAssertTrue(session.items.contains(known))
        let reopened = BrowserSession(cache: ThumbnailCache(root: cacheDir))
        load(reopened, library)
        XCTAssertEqual(reopened.photoCatalog.pendingCount, 0)
        XCTAssertEqual(reopened.photoCatalog.counts.dates[""], 1)
        reopened.filters.dates = [""]
        XCTAssertEqual(reopened.items.filter(\.isPhoto), [unknown])
        XCTAssertTrue(cache.purgeAll().succeeded)
    }

    func testRefreshPreservesSelectionAndRejectsOldVersionAndPurgedMetadata() throws {
        let cache = ThumbnailCache(root: cacheDir)
        let session = BrowserSession(cache: cache)
        load(session, library)
        let photos = session.items.filter(\.isPhoto)
        let info = PhotoMetadata(camera: "A", lens: "B", date: "2010:06:07")
        for photo in photos { session.mergeMetadata(info, for: photo) }
        session.filters.cameras = ["A"]
        let kept = photos[8]
        session.select(kept.url)
        let stale = photos[0]
        try Data("replaced".utf8).write(to: stale.url)
        session.refresh(trustingCache: false, forceRescan: true)
        XCTAssertTrue(spin { !session.isLoading && !session.photoCatalog.loadingCache })
        XCTAssertEqual(session.current, kept)
        session.mergeMetadata(info, for: stale)
        XCTAssertEqual(session.photoCatalog.counts.cameras["A"], 11)
        XCTAssertFalse(session.items.contains { $0.url == stale.url })
        XCTAssertTrue(cache.purgeSubtree(of: library).succeeded)
        XCTAssertTrue(spin { session.photoCatalog.counts.cameras.isEmpty })
        XCTAssertEqual(session.photoCatalog.pendingCount, 12)
        XCTAssertTrue(session.items.allSatisfy(\.isDirectory))
    }

    func testSwitchingDirectoriesCancelsInspectionAndDoesNotStoreLateResults() throws {
        let cache = ThumbnailCache(root: cacheDir)
        let started = expectation(description: "Reader started")
        let stopped = expectation(description: "Reader stopped")
        let session = BrowserSession(cache: cache) { batch, cancelled in
            started.fulfill()
            let end = Date().addingTimeInterval(3)
            while !cancelled() && Date() < end { Thread.sleep(forTimeInterval: 0.005) }
            XCTAssertTrue(cancelled())
            stopped.fulfill()
            return batch.map { ($0, PhotoMetadata(camera: "late", inspected: true)) }
        }
        load(session, library)
        let old = session.items
        session.photoCatalog.inspectMissing()
        wait(for: [started], timeout: 2)
        load(session, library.appendingPathComponent("folder.jpg", isDirectory: true))
        wait(for: [stopped], timeout: 3)
        XCTAssertNil(session.photoCatalog.progress)
        XCTAssertTrue(session.photoCatalog.counts.cameras.isEmpty)
        XCTAssertTrue(cache.photoMetadata(for: old).isEmpty)
    }

    func testManualReaderUsesOriginalDayAndOnlyMarksReadableFiles() throws {
        let path = library.appendingPathComponent("样例 01.jpg")
        let image = try PreviewDecoder.decode(url: library.appendingPathComponent("Photo1.jpg"), maxPixelSize: 80)
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(path as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        let fields: [CFString: Any] = [
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFModel: "Camera Y"],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifLensModel: "Prime 50",
                                              kCGImagePropertyExifDateTimeOriginal: "2001:01:02 09:18:34"]
        ]
        CGImageDestinationAddImage(destination, image.image, fields as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        // Exercise the system reader even on machines which have ExifTool installed.
        let system = try XCTUnwrap(ThumbnailDecoder.metadataForInspection(of: path, shouldContinue: { true }))
        XCTAssertTrue(system.inspected)
        XCTAssertEqual(system.camera, "Camera Y")
        XCTAssertEqual(system.lens, "Prime 50")
        XCTAssertEqual(system.captureTimestamp, "2001-01-02 09:18:34")
        let items = try MediaEnumerator.scan(library)
        let target = try XCTUnwrap(items.first { $0.url == path })
        let missing = try XCTUnwrap(items.first { $0.name == "Photo2.JPEG" })
        try fm.removeItem(at: missing.url)
        let done = expectation(description: "Batch")
        DispatchQueue.global(qos: .userInitiated).async {
            defer { done.fulfill() }
            do {
                let results = try PhotoMetadataInspector.read(items: [missing, target], cancelled: { false })
                XCTAssertEqual(results.map(\.0), [target])
                XCTAssertEqual(results.first?.1, PhotoMetadata(camera: "Camera Y", lens: "Prime 50",
                                                              date: "2001-01-02 09:18:34", inspected: true))
                XCTAssertEqual(results.first?.1.date, "2001-01-02")
                XCTAssertEqual(results.first?.1.captureTimestamp, "2001-01-02 09:18:34")
            } catch { XCTFail(error.localizedDescription) }
        }
        wait(for: [done], timeout: 8)
    }

    func testLiveTagsRequireOneVerifiedMovieAndNeverHideOriginalFiles() throws {
        let session = BrowserSession(cache: ThumbnailCache(root: cacheDir, byteLimit: 0))
        for name in ["Photo1.MOV", "Photo1.HEIC", "copy.MOV"] {
            try Data().write(to: library.appendingPathComponent(name))
        }
        load(session, library)
        let original = session.items
        func file(_ name: String) throws -> MediaItem { try XCTUnwrap(original.first { $0.name == name }) }
        let jpg = try file("Photo1.jpg"), heic = try file("Photo1.HEIC")
        let mov = try file("Photo1.MOV"), other = try file("copy.MOV")
        for still in [jpg, heic] { session.mergeMetadata(PhotoMetadata(liveID: "unique"), for: still) }
        XCTAssertFalse(session.photoCatalog.isLiveComponent(jpg))
        session.mergeMetadata(PhotoMetadata(liveID: "unique"), for: mov)
        for item in [jpg, heic, mov] { XCTAssertTrue(session.photoCatalog.isLiveComponent(item)) }
        XCTAssertEqual(session.items, original)
        session.selectedExtensions = ["jpg"]
        XCTAssertTrue(session.photoCatalog.isLiveComponent(mov))
        XCTAssertFalse(session.items.contains(mov))
        session.mergeMetadata(PhotoMetadata(liveID: "unique"), for: other)
        XCTAssertTrue(session.photoCatalog.isLiveComponent(jpg), "角标表示已确认属于实况，不代表已选好播放版本")
        XCTAssertEqual(LivePhotoCatalog(session.unfilteredItems).choice(for: jpg, metadata: session.metadata(for:)),
                       .choose, "不为重复视频猜配")
        session.selectedExtensions = []
        XCTAssertEqual(session.items, original)
    }
}
