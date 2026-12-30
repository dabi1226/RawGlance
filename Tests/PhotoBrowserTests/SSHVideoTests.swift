import AppKit
import AVFoundation
import XCTest
@testable import PhotoBrowser
@testable import PhotoBrowserCore

extension SSHLibraryTests {
    func testVideoRequestsClampEOFAndAllowLargeOffsetsOnlyForMovieReads() throws {
        let large: Int64 = 10 * 1024 * 1024 * 1024 + 51
        let v = MediaVersion(size: large, modified: 1)
        XCTAssertThrowsError(try SSHFileRequest(relative: "large.dng", version: v))
        XCTAssertNoThrow(try SSHFileRequest(relative: "large.MP4", version: v))
        let last = Int(large)
        XCTAssertEqual(try SSHVideoStream.range(offset: large - 100, current: large - 75, length: .max,
                                                toEnd: false, size: large), (last - 75)..<last)
        XCTAssertEqual(try SSHVideoStream.range(offset: 20, current: 60, length: 0, toEnd: true, size: large), 60..<last)
        XCTAssertEqual(try SSHVideoStream.range(offset: large, current: large, length: 8,
                                                toEnd: false, size: large), last..<last)
        XCTAssertThrowsError(try SSHVideoStream.range(offset: -1, current: 1, length: 2, toEnd: false, size: large))
        XCTAssertThrowsError(try SSHVideoStream.range(offset: 99, current: 5, length: 1, toEnd: true, size: large))
        XCTAssertThrowsError(try SSHVideoStream.range(offset: 0, current: 7, length: 5, toEnd: false, size: large))
        XCTAssertThrowsError(try SSHVideoStream.range(offset: 0, current: 0, length: -1, toEnd: false, size: large))
    }

    @MainActor
    func testSparseMovieTailReadAndSameNameReplacementNeverUsePhotoDownloads() throws {
        let movie = library.appendingPathComponent("sparse.mp4")
        let size = Int(MediaLimits.photoBytes) + 100_000
        let tail = Data("version-1".utf8)
        try Data().write(to: movie)
        let handle = try FileHandle(forWritingTo: movie)
        try handle.seek(toOffset: UInt64(size - tail.count))
        try handle.write(contentsOf: tail)
        try handle.close()
        let source = try fixture()
        let restore = try registered(source)
        defer { restore() }
        let entry = try XCTUnwrap(try MediaEnumerator.scan(source.url).first { $0.kind == .video })
        XCTAssertEqual(entry.size, Int64(size))
        let bytes = try SSHLibraryStore.shared.read(entry, range: (size - tail.count)..<size) { true }
        XCTAssertEqual(bytes, tail)
        XCTAssertThrowsError(try SSHLibraryStore.shared.withOriginal(entry.url, version: entry.version, needed: { true }) {
            (_: URL) in XCTFail("Never materialize remote videos as photos")
        }) { XCTAssertEqual($0 as? SSHLibraryError, .unavailable) }
        try Data("version-2".utf8).write(to: movie, options: .atomic)
        XCTAssertThrowsError(try SSHLibraryStore.shared.read(entry, range: 0..<1) { true }) {
            XCTAssertEqual($0 as? SSHLibraryError, .changed)
        }
    }

    @MainActor
    func testVideoWallAndListUseSSHPostersAndCacheDurationWithoutEnablingLivePhoto() throws {
        try makeVideo(in: library, named: "a #1 %.mov", seconds: 3)
        try makeVideo(in: library, named: "b.mp4", seconds: 4, size: CGSize(width: 180, height: 320))
        try Data().write(to: library.appendingPathComponent("not-native.mkv"))
        try Data().write(to: library.appendingPathComponent("song.mp3"))
        let source = try fixture()
        let restore = try registered(source)
        defer { restore() }
        let entries = try MediaEnumerator.scan(source.url)
        let movies = entries.filter(\.isNativelyPlayableVideo).sorted { $0.name < $1.name }
        guard movies.count == 2 else { XCTFail("Missing supported movies"); return }
        XCTAssertTrue(LivePhotoCatalog(entries).movies.isEmpty)
        XCTAssertEqual(entries.first { $0.name == "song.mp3" }?.kind, .other)
        let other = try XCTUnwrap(entries.first { $0.name == "not-native.mkv" })
        XCTAssertEqual(other.kind, .video)
        XCTAssertFalse(other.isNativelyPlayableVideo)
        XCTAssertThrowsError(try VideoAssetSource(url: other.url, version: other.version, purpose: .playback))
        let disk = ThumbnailCache(root: root.appendingPathComponent("posters"))
        let grid = ThumbnailPipeline(maxPixelSize: 512, diskCache: disk)
        let list = ThumbnailPipeline(maxPixelSize: 128, diskCache: disk)
        defer { grid.setPaused(true); list.setPaused(true); disk.closeTestDatabase() }
        var failures: [Error] = []
        grid.onNetworkReadFailure = { _, error in failures.append(error) }
        list.onNetworkReadFailure = grid.onNetworkReadFailure
        grid.configureMediaDecoding(volume: .network, tier: .large)
        list.configureMediaDecoding(volume: .network, tier: .small)
        grid.reset(items: movies)
        list.reset(items: movies)
        var info: VideoPosterInfo?
        VideoPosterStore.shared.info(for: movies[0].url, stamp: movies[0].version) { info = $0 }
        grid.request(indices: [0])
        list.request(indices: [1])
        XCTAssertTrue(spin { !failures.isEmpty || (info != nil && grid.preview(at: 0) != nil && list.preview(at: 1) != nil) })
        XCTAssertTrue(failures.isEmpty, "\(failures)")
        XCTAssertEqual(info?.durationText, "0:03")
        XCTAssertEqual(info?.pixelSize, CGSize(width: 320, height: 180))
        let horizontal = try XCTUnwrap(grid.preview(at: 0)?.image)
        let vertical = try XCTUnwrap(list.preview(at: 1)?.image)
        XCTAssertGreaterThan(horizontal.width, horizontal.height)
        XCTAssertGreaterThan(vertical.height, vertical.width)
        XCTAssertTrue(disk.flush())
        let item = movies[0]
        XCTAssertEqual(disk.videoInfo(path: item.url.browsingPath, stamp: item.version)?.durationText, "0:03")
        let inspector = InspectorView(frame: NSRect(x: 0, y: 0, width: 330, height: 600))
        inspector.show(item: item)
        XCTAssertTrue(spin { inspector.hasPreviewImageForTesting && inspector.subtitleForTesting.contains("0:03") })
        inspector.cancelPendingReads()
    }

    @MainActor
    func testSSHPlayerFollowsDragWithDecodedFramesAndReleasesOnNavigation() throws {
        try makeVideo(in: library, named: "01-test.mp4", seconds: 6)
        let source = try fixture()
        let restore = try registered(source)
        defer { restore() }
        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        browser.showWindow(nil)
        defer { browser.stopMediaTasks(); window.orderOut(nil) }
        browser.session.mountedNetworkPaths = { XCTFail("An SSH movie must not consult SMB mounts"); return [] }
        browser.open(source.url)
        XCTAssertTrue(spin { !browser.scanning })
        let movie = try XCTUnwrap(browser.session.items.first(where: \.isNativelyPlayableVideo))
        browser.session.select(movie.url)
        let menu = MediaContextMenu.make(browser: browser, clickedItem: movie)
        XCTAssertTrue(menu.items.contains { $0.action == #selector(BrowserController.openContextItem(_:)) })
        XCTAssertFalse(menu.items.contains { $0.action == #selector(BrowserController.moveToTrash) })
        browser.openSelection()
        let detail = browser.singleControllerForTesting
        let controls = detail.playbackControlsForTesting
        let bar = controls.slider
        guard spin(seconds: 10, until: {
            detail.playerForTesting?.currentItem?.status == .readyToPlay && bar.isEnabled && browser.detailTransitionForTesting == nil
        }) else {
            XCTFail("Playback not ready: \(String(describing: detail.playerForTesting?.currentItem?.error)) \(browser.statusTextForTesting)")
            return
        }
        let player = try XCTUnwrap(detail.playerForTesting)
        let item = try XCTUnwrap(player.currentItem)
        XCTAssertTrue(player.isMuted)
        XCTAssertTrue(spin { player.currentTime().seconds > 0.08 })
        XCTAssertNil(browser.canvas.draggableFileURL)
        XCTAssertTrue(browser.deletionTargets.isEmpty)
        XCTAssertFalse(browser.canAcceptFileDrop)
        player.pause()
        window.layoutIfNeeded()
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: nil)
        item.add(output)
        defer { item.remove(output) }
        func scrub(to fraction: Double) throws {
            let target = fraction * bar.maxValue
            let gesture = SampleGesture()
            gesture.point = bar.convert(CGPoint(x: bar.bounds.midX, y: bar.bounds.midY), to: nil)
            gesture.x = bar.bounds.width * (target - bar.doubleValue) / bar.maxValue
            window.sendEvent(gesture)
            XCTAssertTrue(detail.videoScrubActiveForTesting)
            XCTAssertEqual(bar.doubleValue, target, accuracy: 0.02)
            var actual = CMTime.invalid
            XCTAssertTrue(spin(seconds: 3) {
                let now = player.currentTime()
                guard abs(now.seconds - target) < 0.03, output.hasNewPixelBuffer(forItemTime: now),
                      output.copyPixelBuffer(forItemTime: now, itemTimeForDisplay: &actual) != nil else { return false }
                return abs(actual.seconds - target) < 0.10
            }, "No preview at \(target), time \(player.currentTime().seconds), frame \(actual.seconds)")
            gesture.stagePhase = .ended
            gesture.x = 0
            window.sendEvent(gesture)
            XCTAssertTrue(spin { !detail.videoScrubActiveForTesting })
            XCTAssertEqual(player.currentTime().seconds, target, accuracy: 0.025)
            XCTAssertEqual(player.rate, 0)
        }
        try scrub(to: 0.80)
        try scrub(to: 0.25)
        XCTAssertTrue(detail.togglePlayback())
        XCTAssertTrue(spin { player.currentTime().seconds > 0.25 * bar.maxValue + 0.04 })
        let still = try XCTUnwrap(browser.session.items.first(where: \.isPhoto))
        browser.session.select(still.url)
        XCTAssertTrue(spin { detail.playerForTesting == nil && player.currentItem == nil })
        XCTAssertTrue(controls.bar.isHidden)
        XCTAssertEqual(browser.session.current, still)
    }
}

extension SSHLibraryTests {
    @MainActor
    func testReplacingRemoteVideoBeforeFirstRequestCannotPublishOldPosterOrDuration() throws {
        let file = try makeVideo(in: library, named: "replaced.mov", seconds: 1)
        let source = try fixture()
        let restore = try registered(source)
        defer { restore() }
        let listed = try XCTUnwrap(try MediaEnumerator.scan(source.url).first(where: \.isNativelyPlayableVideo))
        try Data(contentsOf: file).write(to: file, options: .atomic)
        try fm.setAttributes([.modificationDate: listed.modified], ofItemAtPath: file.path)
        let done = expectation(description: "stale movie refused")
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                _ = try VideoPosterStore.shared.poster(for: listed.url, maxPixelSize: 256, stamp: listed.version)
                XCTFail("A same-size, same-time replacement must not populate the cache")
            } catch {
                XCTAssertEqual(error as? SSHLibraryError, .changed)
            }
            done.fulfill()
        }
        wait(for: [done], timeout: 10)
        XCTAssertNil(VideoPosterStore.shared.cachedInfo(for: listed.url, stamp: listed.version))
        let current = try XCTUnwrap(try MediaEnumerator.scan(source.url).first(where: \.isNativelyPlayableVideo))
        XCTAssertNotEqual(current.fileID, listed.fileID)
        var duration: Double?
        VideoPosterStore.shared.info(for: current.url, stamp: current.version) { duration = $0?.duration }
        XCTAssertTrue(spin { duration != nil })
        XCTAssertEqual(duration ?? 0, 1, accuracy: 0.1)
    }

    @MainActor
    func testMovingSSHMovieResumesAfterLiftAndCannotResumeAfterLibraryCloses() throws {
        try makeVideo(in: library, named: "video.mov", seconds: 8)
        let source = try fixture()
        let restore = try registered(source)
        defer { restore() }
        let browser = BrowserController()
        browser.showWindow(nil)
        defer { browser.stopMediaTasks(); browser.window?.orderOut(nil) }
        browser.open(source.url)
        XCTAssertTrue(spin { !browser.scanning })
        let movie = try XCTUnwrap(browser.session.items.first(where: \.isNativelyPlayableVideo))
        browser.session.select(movie.url)
        browser.openSelection()
        let detail = browser.singleControllerForTesting
        let slider = detail.playbackControlsForTesting.slider
        XCTAssertTrue(spin { slider.isEnabled && detail.playerForTesting?.rate == 1 &&
            browser.detailTransitionForTesting == nil && (detail.playerForTesting?.currentTime().seconds ?? 0) > 0.06 })
        let player = try XCTUnwrap(detail.playerForTesting)
        browser.window?.layoutIfNeeded()
        let gesture = SampleGesture()
        gesture.point = slider.convert(CGPoint(x: slider.bounds.midX, y: slider.bounds.midY), to: nil)
        gesture.x = slider.bounds.width * 0.3
        browser.window?.sendEvent(gesture)
        XCTAssertEqual(player.rate, 0)
        gesture.stagePhase = .changed
        for _ in 0..<16 {
            gesture.x = slider.bounds.width * 0.02
            gesture.time += 0.008
            browser.window?.sendEvent(gesture)
        }
        let target = slider.doubleValue
        XCTAssertGreaterThan(target, 4.8)
        gesture.stagePhase = .ended
        gesture.x = 0
        browser.window?.sendEvent(gesture)
        XCTAssertTrue(spin { !detail.videoScrubActiveForTesting && player.rate == 1 &&
            player.currentTime().seconds >= target })
        gesture.stagePhase = .began
        gesture.x = -0.42 * slider.bounds.width
        browser.window?.sendEvent(gesture)
        XCTAssertTrue(detail.videoScrubActiveForTesting)
        SSHLibraryStore.shared.remove(source)
        XCTAssertTrue(spin { player.currentItem == nil && !detail.videoScrubActiveForTesting })
        XCTAssertEqual(player.rate, 0)
        XCTAssertNil(browser.session.directory)
        XCTAssertFalse(browser.singleControllerIsVisible)
    }
}
