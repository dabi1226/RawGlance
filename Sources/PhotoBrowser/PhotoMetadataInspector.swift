import Foundation
import ImageIO
import PhotoBrowserCore

/// 仅用于用户明确要求的补读。日常缩略图和筛选均不走这条读取原件的路径。
enum PhotoMetadataInspector {
    static let batchSize = 24

    static func read(items: [MediaItem], cancelled: @escaping () -> Bool) throws -> [(MediaItem, PhotoMetadata)] {
        precondition(!Thread.isMainThread)
        guard !cancelled() else { throw CancellationError() }
        let photos = items.filter(\.isPhoto)
        guard !photos.isEmpty else { return [] }
        let properties: [String: PhotoMetadata]
        if let tool = ExifTool.locatedPath {
            properties = try readBatch(photos, using: tool, cancelled: cancelled)
        } else {
            properties = [:]
        }

        var verified: [(MediaItem, PhotoMetadata)] = []
        for item in photos {
            guard !cancelled() else { throw CancellationError() }
            // 未安装 ExifTool、个别格式无法解析时用系统解析器。有效的空记录不重复读。
            guard let info = properties[item.url.path] ?? imageProperties(item.url) else { continue }
            let stamp = ThumbnailCache.stamp(of: item.url)
            guard stamp.size == item.size, abs(stamp.modified - item.modifiedInterval) < 0.000001 else { continue }
            verified.append((item, info))
        }
        return verified
    }

    private static func imageProperties(_ url: URL) -> PhotoMetadata? {
        autoreleasepool {
            let options = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let source = CGImageSourceCreateWithURL(url as CFURL, options),
                  let fields = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any] else { return nil }
            let info = PhotoMetadata(properties: fields)
            return info.merging(PhotoMetadata(inspected: true))
        }
    }

    private static func readBatch(_ items: [MediaItem], using tool: String,
                                  cancelled: @escaping () -> Bool) throws -> [String: PhotoMetadata] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.qualityOfService = .utility
        process.arguments = ["-json", "-G", "-s", "-api", "largefilesupport=1",
                             "-Model", "-LensModel", "-LensID", "-Lens", "-DateTimeOriginal",
                             "-MakerNotes:ContentIdentifier", "-Error"] + items.map(\.url.path)
        let output = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardOutput = output
        try process.run()
        let interrupt = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        interrupt.schedule(deadline: .now() + .milliseconds(150), repeating: .milliseconds(150))
        interrupt.setEventHandler {
            if cancelled(), process.isRunning { process.terminate() }
        }
        interrupt.resume()
        defer { interrupt.cancel() }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard !cancelled() else { throw CancellationError() }
        // 一批里可能只有一个文件出错；按路径认领结果，不能根据数组顺序推测。
        guard let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [:] }
        var results = [String: PhotoMetadata]()
        for row in rows {
            guard let path = row["SourceFile"] as? String,
                  row["ExifTool:Error"] == nil, row["Error"] == nil else { continue }
            func tag(_ names: String...) -> String? {
                for name in names {
                    for group in ["EXIF", "MakerNotes", "XMP", "Composite", "QuickTime", "IFD0", "ExifIFD"] {
                        if let text = row[group + ":" + name] as? String,
                           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return text }
                    }
                }
                return nil
            }
            results[path] = PhotoMetadata(camera: tag("Model"), lens: tag("LensModel", "LensID", "Lens"),
                                          date: tag("DateTimeOriginal"), liveID: row["MakerNotes:ContentIdentifier"] as? String,
                                          inspected: true)
        }
        return results
    }
}

extension MediaItem {
    var isPhoto: Bool { !isDirectory && (kind == .image || kind == .raw) }
    var canHavePhotoMetadata: Bool { isPhoto || (!isDirectory && url.pathExtension.lowercased() == "mov") }
}

extension PhotoMetadata {
    var needsInspection: Bool { !inspected && (camera == nil || lens == nil || date == nil) }
}
