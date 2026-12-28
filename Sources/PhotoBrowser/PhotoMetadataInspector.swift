import Foundation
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
        if ExifTool.isAvailable {
            properties = try readBatch(photos, cancelled: cancelled)
        } else {
            properties = [:]
        }

        var verified: [(MediaItem, PhotoMetadata)] = []
        for item in photos {
            guard !cancelled() else { throw CancellationError() }
            // 未安装 ExifTool、个别格式无法解析时用系统解析器。有效的空记录不重复读。
            let info = properties[item.url.path] ?? ThumbnailDecoder.metadataForInspection(of: item.url) { !cancelled() }
            guard !cancelled() else { throw CancellationError() }
            guard let info else { continue }
            let stamp = ThumbnailCache.stamp(of: item.url)
            guard item.version.matches(stamp) else { continue }
            verified.append((item, info))
        }
        return verified
    }

    private static func readBatch(_ items: [MediaItem],
                                  cancelled: @escaping () -> Bool) throws -> [String: PhotoMetadata] {
        let data = try ExifTool.inspectionData(for: items.map(\.url), cancelled: cancelled)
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
    var canHavePhotoMetadata: Bool { isPhoto || (kind == .video && !isDirectory && url.pathExtension.lowercased() == "mov") }
}

extension PhotoMetadata {
    var needsInspection: Bool { !inspected && (camera == nil || lens == nil || date == nil) }
}
