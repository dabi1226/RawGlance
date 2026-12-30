import XCTest
import AppKit
import AVFoundation
@testable import PhotoBrowser
@testable import PhotoBrowserCore

final class LivePhotoPlaybackTests: WallTestCase {
    private func entry(_ name: String, directory: Bool = false) -> MediaItem {
        let url = library.appendingPathComponent(name, isDirectory: directory)
        return MediaItem(url: url, name: name, kind: MediaKind(extension: url.pathExtension),
                         isDirectory: directory, size: 1, modified: .distantPast, created: .distantPast, fileID: 0)
    }

    @MainActor
    func testLiveBadgeIsLazyIgnoresClicksAndDisappearsOnReuse() throws {
        let cell = MediaGridItem()
        cell.loadView()
        cell.view.frame = NSRect(x: 0, y: 0, width: 180, height: 180)
        cell.applyMetrics(.five, style: .fit, photoArea: 180)
        let context = try XCTUnwrap(CGContext(data: nil, width: 60, height: 40, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = try XCTUnwrap(context.makeImage())
        cell.configure(item: entry("A.JPG"), thumbnail: image)
        let frame = cell.drawnPictureFrameForTesting
        XCTAssertFalse(cell.view.subviews.contains { $0 is LiveComponentBadge })
        cell.setLiveBadge(true)
        cell.setLiveBadge(true)
        let badges = cell.view.subviews.compactMap { $0 as? LiveComponentBadge }
        XCTAssertEqual(badges.count, 1)
        let badge = try XCTUnwrap(badges.first)
        XCTAssertNil(badge.hitTest(NSPoint(x: badge.frame.midX, y: badge.frame.midY)))
        XCTAssertEqual(frame, cell.drawnPictureFrameForTesting)
        func assertInsideImage() {
            let tile = cell.thumbFrameForTesting
            let visible = cell.drawnPictureFrameForTesting.offsetBy(dx: tile.minX, dy: tile.minY).intersection(tile)
            XCTAssertFalse(badge.isHidden)
            XCTAssertTrue(visible.insetBy(dx: 1, dy: 1).contains(badge.frame),
                          "实况角标 \(badge.frame) 应在可见照片 \(visible) 内侧，不落在留白上")
            XCTAssertEqual(badge.frame.minX - visible.minX, visible.maxY - badge.frame.maxY, accuracy: 0.5)
        }
        assertInsideImage()
        cell.applyMetrics(.five, style: .square, photoArea: 180)
        assertInsideImage()
        cell.applyMetrics(.five, style: .fit, photoArea: 180)
        assertInsideImage()
        cell.configure(item: entry("B.JPG"), thumbnail: image)
        XCTAssertNil(badge.superview)
    }

    func testFourPhotosShareOneMovieAndThreePhotosRequireChoiceBetweenTwoMovies() {
        let photos = ["01.HEIC", "02.JPG", "03.JPEG", "04.HEIF"].map { entry($0) }
        let first = entry("01.MOV")
        let second = entry("02.MOV")
        let id = UUID().uuidString
        let one = LivePhotoCatalog(photos + [first])
        let two = LivePhotoCatalog(Array(photos.prefix(3)) + [first, second])
        for photo in photos {
            XCTAssertEqual(one.choice(for: photo) { _ in PhotoMetadata(liveID: id) }, .play(first))
        }
        for photo in photos.prefix(3) {
            XCTAssertEqual(two.choice(for: photo) { _ in PhotoMetadata(liveID: id) }, .choose)
            XCTAssertEqual(two.choice(for: photo) { item in
                item == second ? nil : PhotoMetadata(liveID: id)
            }, .choose, "同名也不能绕过另一份候选的核实")
            XCTAssertEqual(two.choice(for: photo) { item in
                item == first ? PhotoMetadata(inspected: true) : PhotoMetadata(liveID: id)
            }, .play(second))
        }
        let group = two.candidates(id: id) { _ in PhotoMetadata(liveID: id) }
        XCTAssertEqual(group.matching, [first, second])
        XCTAssertTrue(group.unread.isEmpty)
    }

    func testBrowsingUsesIndexWithoutScanningUnrelatedMovies() throws {
        let still = entry("still.heic")
        let movies = (0..<4000).map { entry("clip\($0).mov") }
        let catalog = LivePhotoCatalog([still] + movies)
        var index = PhotoCatalog.Counts()
        for movie in movies {
            index.add(PhotoMetadata(liveID: movie.name, inspected: true), item: movie, by: 1)
        }
        let selected = movies[3127]
        var lookups = 0
        func info(_ item: MediaItem) -> PhotoMetadata? {
            lookups += 1
            return PhotoMetadata(liveID: selected.name)
        }
        XCTAssertEqual(catalog.choice(for: still, counts: index, metadata: info), .play(selected))
        XCTAssertEqual(lookups, 1)
        let other = movies[0]
        index.add(PhotoMetadata(liveID: other.name, inspected: true), item: other, by: -1)
        XCTAssertEqual(catalog.choice(for: still, counts: index, metadata: info), .choose)
        index.add(PhotoMetadata(liveID: selected.name, inspected: true), item: other, by: 1)
        XCTAssertEqual(catalog.choice(for: still, counts: index, metadata: info), .choose)
        XCTAssertEqual(lookups, 3)
    }

    func testCancelledFileWorkReturnsBeforeBlockedReadAndIgnoresLateCompletion() async throws {
        let entered = expectation(description: "read started")
        let returned = expectation(description: "Swift caller released")
        let finished = expectation(description: "late result discarded")
        let gate = DispatchSemaphore(value: 0)
        let job = Task {
            defer { returned.fulfill() }
            do {
                _ = try await MediaFileWork.read { cancelled in
                    entered.fulfill()
                    _ = gate.wait(timeout: .now() + 5)
                    XCTAssertTrue(cancelled())
                    finished.fulfill()
                    return 1
                }
                XCTFail("late read result escaped")
            } catch is CancellationError {} catch { XCTFail("\(error)") }
        }
        await fulfillment(of: [entered], timeout: 2)
        job.cancel()
        await fulfillment(of: [returned], timeout: 1)
        gate.signal()
        await fulfillment(of: [finished], timeout: 2)
        let result = try await MediaFileWork.read { _ in 42 }
        XCTAssertEqual(result, 42)
    }

    func testLiveVerificationProbesNamesFirstAndBoundsTheFirstBatchWithoutAssumingUniqueness() async {
        let still = entry("camera.heic"), named = entry("Camera.MOV")
        let others = (0..<4000).map { entry("clip\($0).mov") }
        let catalog = LivePhotoCatalog(others + [named])
        let id = UUID().uuidString
        var counts = PhotoCatalog.Counts()
        var reads = 0
        XCTAssertEqual(catalog.firstChecks(for: still, counts: counts, id: id) { _ in reads += 1; return nil }, [named])
        XCTAssertEqual(reads, 1)
        let matched = PhotoMetadata(liveID: id, inspected: true)
        counts.add(matched, item: named, by: 1)
        let pending = await catalog.checks(for: still, id: id, checkAll: false, counts: counts, values: [named.url: matched])
        XCTAssertTrue(pending.isEmpty)
        XCTAssertEqual(catalog.choice(for: still, counts: counts) { _ in matched }, .choose)
        let explicit = await catalog.checks(for: still, id: id, checkAll: true, counts: counts, values: [named.url: matched])
        XCTAssertEqual(explicit, others)
        let noName = LivePhotoCatalog(others)
        let first = await noName.checks(for: still, id: id, checkAll: false, counts: .init(), values: [:])
        XCTAssertEqual(first, Array(others.prefix(16)))
    }

    func testSameNameAndTimestampNeverAuthorizePlayback() {
        let photo = entry("IMG_01.HEIC")
        let movie = entry("img_01.MOV")
        let catalog = LivePhotoCatalog([photo, movie, entry("IMG_01.MP4"), entry("other.mov", directory: true)])
        XCTAssertEqual(catalog.movies, [movie])
        XCTAssertEqual(catalog.choice(for: photo) { _ in nil }, .check(movie))
        XCTAssertEqual(catalog.choice(for: photo) { item in
            PhotoMetadata(liveID: item == photo ? "still" : "different")
        }, .none)
        XCTAssertEqual(catalog.choice(for: photo) { _ in PhotoMetadata(inspected: true) }, .none)
        XCTAssertEqual(catalog.choice(for: entry("IMG_01.PNG")) { _ in PhotoMetadata(liveID: "same") }, .none)
        XCTAssertEqual(catalog.choice(for: entry("IMG_01.ARW")) { _ in PhotoMetadata(liveID: "same") }, .none)
        XCTAssertEqual(catalog.choice(for: entry("unrelated.jpg")) { _ in nil }, .none)
        XCTAssertEqual(LivePhotoCatalog([]).choice(for: photo) { _ in PhotoMetadata(liveID: "same") }, .none)
    }

    func testKnownIdentifierSurvivesRenameAndDuplicatesRequireAChoice() {
        let id = UUID().uuidString
        let renamed = entry("改名.mov")
        let duplicate = entry("另一份.mov")
        for ext in ["HEIC", "HEIF", "JPG", "JPEG"] {
            let photo = entry("原照." + ext)
            let catalog = LivePhotoCatalog([photo, renamed])
            let metadata: (MediaItem) -> PhotoMetadata? = { item in
                PhotoMetadata(liveID: item == photo ? id : id.lowercased())
            }
            XCTAssertEqual(catalog.choice(for: photo, metadata: metadata), .play(renamed))
            XCTAssertEqual(catalog.choice(for: photo) { $0 == photo ? metadata($0) : nil }, .choose)
            let repeated = LivePhotoCatalog([photo, renamed, duplicate])
            XCTAssertEqual(repeated.choice(for: photo, metadata: metadata), .choose)
        }
    }

    @MainActor
    func testHiddenMOVStillPairsAndChangingSelectionCancelsThePendingRequest() throws {
        let movieURL = library.appendingPathComponent("Photo1.MOV")
        try Data().write(to: movieURL)
        let localCache = ThumbnailCache(root: root.appendingPathComponent("Store", isDirectory: true))
        let session = BrowserSession(cache: localCache)
        session.load(library)
        defer { DirectoryIndexCache.shared.invalidateDirectory(library) }
        XCTAssertTrue(spin { !session.isLoading && !session.photoCatalog.loadingCache })
        let movie = try XCTUnwrap(session.unfilteredItems.first { $0.url == movieURL })
        let photo = try XCTUnwrap(session.items.first { $0.name == "Photo1.jpg" })
        let other = try XCTUnwrap(session.items.first { $0.name == "Photo3.jpg" })
        let identifier = UUID().uuidString
        for item in [photo, movie] { session.mergeMetadata(PhotoMetadata(liveID: identifier), for: item) }
        session.selectedExtensions = ["jpg"]
        session.select(photo.url)
        XCTAssertNil(session.index(of: movie.url))
        let originalVisible = session.items
        let parent = NSView(frame: NSRect(x: 0, y: 0, width: 480, height: 360))
        let canvas = ImageCanvas(frame: parent.bounds)
        parent.addSubview(canvas)
        let playback = LivePhotoPlayback(session: session)
        playback.install(in: parent, above: canvas)
        canvas.display(try PreviewDecoder.decode(url: photo.url, maxPixelSize: 128).image, url: photo.url)
        playback.update(photo)
        XCTAssertEqual(playback.choice, .play(movie))
        playback.toggle()
        XCTAssertTrue(playback.isBusy)
        session.select(other.url)
        playback.update(other)
        XCTAssertFalse(playback.isBusy)
        XCTAssertEqual(playback.choice, .none)
        XCTAssertEqual(session.items, originalVisible)
        XCTAssertEqual(session.current, other)
        XCTAssertTrue(session.unfilteredItems.contains(movie))
    }

    /// 真实写入 MOV 的 QuickTime 内容标识。照片端注入已从 Apple MakerNote 提取的标识；
    /// 这里验证实际 AVFoundation 读出和配对条件，不把合成视频当作苹果相机原生实况样本。
    func testQuickTimeContentIdentifierAndFileVersionAreVerifiedBeforePlaying() async throws {
        let id = UUID().uuidString
        let url = library.appendingPathComponent("Photo1.MOV")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let tag = AVMutableMetadataItem()
        tag.identifier = .quickTimeMetadataContentIdentifier
        tag.value = id as NSString
        tag.dataType = kCMMetadataBaseDataType_UTF8 as String
        writer.metadata = [tag]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 64
        ])
        let buffer = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
            kCVPixelBufferWidthKey as String: 64, kCVPixelBufferHeightKey as String: 64
        ])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        var videoFrame: CVPixelBuffer?
        let pool = try XCTUnwrap(buffer.pixelBufferPool)
        XCTAssertEqual(CVPixelBufferPoolCreatePixelBuffer(nil, pool, &videoFrame), kCVReturnSuccess)
        let frame = try XCTUnwrap(videoFrame)
        CVPixelBufferLockBaseAddress(frame, [])
        memset(CVPixelBufferGetBaseAddress(frame), 80, CVPixelBufferGetDataSize(frame))
        CVPixelBufferUnlockBaseAddress(frame, [])
        XCTAssertTrue(buffer.append(frame, withPresentationTime: .zero))
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: 1, timescale: 2))
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
        let entries = try MediaEnumerator.scan(library)
        let photo = try XCTUnwrap(entries.first { $0.name == "Photo1.jpg" })
        let movie = try XCTUnwrap(entries.first { $0.name == "Photo1.MOV" })
        let verified = try await LivePhotoPair.verify(still: photo, movie: movie, known: PhotoMetadata(liveID: id))
        XCTAssertEqual(verified.movieID, id)
        XCTAssertTrue(verified.matches)
        let foreign = try await LivePhotoPair.verify(still: photo, movie: movie, known: PhotoMetadata(liveID: UUID().uuidString))
        XCTAssertFalse(foreign.matches)
        try Data().write(to: url, options: .atomic)
        do {
            _ = try await LivePhotoPair.verify(still: photo, movie: movie, known: PhotoMetadata(liveID: id))
            XCTFail("MOV 已被替换，不可沿用旧文件的标识")
        } catch LivePhotoPair.VerificationError.changedFile {}
    }
}
