import XCTest
import AppKit
@testable import PhotoBrowser
@testable import PhotoBrowserCore

/// 真实照片目录上的回归：网格必须把可见范围铺满，而且解码不能陷入循环。
///
/// 这里钉住的是一个真实故障：缩略图落盘缓存接进来之后，网格里只有一个格子有图，其余全是占位
/// 符，管线"在飞"卡在某个索引上不动。根因有两个，都在这条用例的断言里：
///
/// 1. 升级请求被缓存的快捷预览顶回去，而命中的那份又写回内存缓存，于是同一个索引被无限重试，
///    串行的 worker 永远轮不到第二个文件；
/// 2. 升级解出来还是同一张内嵌预览时（单反 RAW 就是这样），它被当成"还没升级"的占位符，
///    于是每个文件都白读一次源文件。
///
/// 挂载点不在时跳过，所以它不会拖累别的机器。
final class WallRealFolderTests: XCTestCase {

    func testGridFillsItsViewportWithoutDecodingInALoop() throws {
        let folder = URL(fileURLWithPath: "/Volumes/RAW/2026/2026-08-15", isDirectory: true)
        try XCTSkipUnless(FileManager.default.fileExists(atPath: folder.path),
                          "测试用的挂载点不在，跳过")

        let browser = BrowserController()
        browser.showWindow(nil)
        defer { browser.window?.orderOut(nil) }
        browser.switchMode(.grid)
        browser.open(folder)
        let scanDeadline = Date().addingTimeInterval(60)
        while browser.scanning || browser.session.items.isEmpty, Date() < scanDeadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        browser.window?.contentView?.layoutSubtreeIfNeeded()
        let total = browser.session.items.count
        XCTAssertGreaterThan(total, 100, "这个目录应当有很多条目（\(total)）")

        let thumbnails = browser.gridController.thumbnails
        XCTAssertNotNil(thumbnails.diskCache, "管线必须接上落盘缓存")

        var decoded: [Int: Int] = [:]
        thumbnails.onThumbnail = { index, _ in decoded[index, default: 0] += 1 }

        // 等到可见的瓦片基本都有图为止——网格只负责可见范围，不是整个目录。允许个别没有：
        // 可见范围里可能有目录格，也可能有个别读不出来的文件。
        let visible = browser.gridController.visibleIndexesForTesting
        XCTAssertFalse(visible.isEmpty, "必须有可见瓦片")
        let mostlyReady = spin(seconds: 30) {
            visible.filter { thumbnails.preview(at: $0) != nil }.count >= visible.count * 9 / 10
        }
        let withImage = visible.filter { thumbnails.preview(at: $0) != nil }.count
        XCTAssertTrue(mostlyReady,
                      "可见瓦片必须基本铺满，不能只出个位数（\(withImage)/\(visible.count)）")
        XCTAssertGreaterThan(withImage, 5, "可见范围里至少要有好几张图")

        // 设计里每个条目本来就可能是两趟：先出相机内嵌的快捷预览上屏，再解一趟全尺寸替换它。
        // 这里钉的是**不能失控**——曾经出现过同一个条目被无限重试、把串行 worker 占死、
        // 后面的文件永远轮不到的情况（实测 20 秒只出一个图）。
        let runaway = decoded.filter { $0.value > 2 }
        XCTAssertTrue(runaway.isEmpty,
                      "条目不得被反复解码：\(runaway.sorted { $0.value > $1.value }.prefix(5))")
        let totalDecodes = decoded.values.reduce(0, +)
        XCTAssertLessThanOrEqual(totalDecodes, visible.count * 2,
                                 "解码次数不得远超可见格子数（\(totalDecodes) 次 / \(visible.count) 格）")
    }

    private func spin(seconds: TimeInterval, until condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        return condition()
    }
}

extension WallRealFolderTests {
    func testRealJPEGColdDiskAndMemoryReopenTimings() throws {
        let folder = URL(fileURLWithPath: "/Volumes/RAW/2026/2026-08-15", isDirectory: true)
        try XCTSkipUnless(FileManager.default.fileExists(atPath: folder.path), "真实照片挂载点不在")
        let scanStart = CACurrentMediaTime()
        let sample = Array(try MediaEnumerator.scan(folder).filter {
            !$0.isDirectory && ["jpg", "jpeg"].contains($0.url.pathExtension.lowercased())
        }.prefix(24))
        let scanMS = (CACurrentMediaTime() - scanStart) * 1000
        XCTAssertEqual(sample.count, 24)
        let cacheRoot = FileManager.default.temporaryDirectory.appendingPathComponent("ThumbnailBenchmark-\(UUID())")
        defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let disk = ThumbnailCache(root: cacheRoot)
        ThumbnailMemoryStore.shared.removeAll()
        func run(_ cache: ThumbnailCache) -> (ThumbnailPipeline, Double) {
            let pipeline = ThumbnailPipeline(maxPixelSize: 1536, diskCache: cache, boundedDecode: { url, edge in
                try ThumbnailDecoder.decode(url: url, maxPixelSize: edge, satisfies: edge)
            })
            pipeline.reset(items: sample)
            let start = CACurrentMediaTime()
            pipeline.request(indices: Array(sample.indices))
            XCTAssertTrue(spin(seconds: 60) { sample.indices.allSatisfy { pipeline.preview(at: $0) != nil } })
            return (pipeline, (CACurrentMediaTime() - start) * 1000)
        }
        let (cold, coldMS) = run(disk)
        XCTAssertEqual(cold.sourceDecodes, 24)
        XCTAssertTrue(disk.flush())
        ThumbnailMemoryStore.shared.removeAll()
        let (warm, diskMS) = run(ThumbnailCache(root: cacheRoot))
        XCTAssertEqual(warm.diskHits, 24); XCTAssertEqual(warm.sourceDecodes, 0)
        let (memory, memoryMS) = run(disk)
        XCTAssertEqual(memory.memoryHits, 24); XCTAssertEqual(memory.sourceDecodes, 0)
        print(String(format: "REAL_THUMBNAILS count=%d sourceMiB=%.1f scanMS=%.2f coldMS=%.2f diskMS=%.2f memoryMS=%.3f cacheKiB=%.1f",
                     sample.count, Double(sample.reduce(Int64(0)) { $0 + $1.size }) / 1048576,
                     scanMS, coldMS, diskMS, memoryMS, Double(disk.allocatedBytes) / 1024))
    }
}
