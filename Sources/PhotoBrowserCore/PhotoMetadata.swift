import Foundation
import ImageIO

/// 按源文件版本复用的浏览摘要。没有记录表示尚未读取，空记录表示尝试过但没有这些字段。
public struct PhotoMetadata: Codable, Equatable, Sendable {
    public let camera: String?
    public let lens: String?
    /// 相机记录的本地拍摄日。保留原日历日期，不根据电脑时区换日。
    public let date: String?
    private let captureTime: String?
    /// 标题沿用相机当地的钟表时间。旧摘要只有拍摄日时，不虚构午夜时间。
    public var captureTimestamp: String? {
        guard let date, let captureTime else { return self.date }
        return date + " " + captureTime
    }
    public let liveID: String?
    /// 只有用户发起的补读才设置该标记。
    public let inspected: Bool

    public init(camera: String? = nil, lens: String? = nil, date: String? = nil,
                liveID: String? = nil, inspected: Bool = false) {
        self.camera = Self.clean(camera)
        self.lens = Self.clean(lens)
        let original = Self.clean(date)
        self.date = original.flatMap(Self.captureDay)
        self.captureTime = self.date == nil ? nil : original.flatMap(Self.clockTime)
        self.liveID = Self.clean(liveID)
        self.inspected = inspected
    }

    public init(properties: [CFString: Any]) {
        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let apple = properties[kCGImagePropertyMakerAppleDictionary] as? NSDictionary
        let identifier = apple?["17"] as? String ?? apple?[17] as? String
            ?? apple?["ContentIdentifier"] as? String
        self.init(camera: tiff?[kCGImagePropertyTIFFModel] as? String,
                  lens: exif?[kCGImagePropertyExifLensModel] as? String,
                  date: exif?[kCGImagePropertyExifDateTimeOriginal] as? String,
                  liveID: identifier)
    }

    public init(exif: ExifMetadata, inspected: Bool = false) {
        func text(_ names: String...) -> String? {
            for name in names {
                let matches = exif.tags.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }
                let preferred = matches.first { $0.group == "EXIF" }.flatMap { Self.clean($0.raw) }
                if let value = preferred ?? matches.lazy.compactMap({ Self.clean($0.raw) }).first { return value }
            }
            return nil
        }
        // 同名的 XMP 或导出程序字段不能证明静态照片与视频配对。
        let liveID = exif.tags.first {
            ($0.group == "MakerNotes" || $0.group == "Apple") && $0.name == "ContentIdentifier"
        }?.raw
        self.init(camera: text("Model"), lens: text("LensModel", "LensID", "Lens"),
                  date: text("DateTimeOriginal"), liveID: liveID, inspected: inspected)
    }

    public func merging(_ newer: PhotoMetadata) -> PhotoMetadata {
        let preferNew = newer.inspected || !inspected
        let first = preferNew ? newer : self
        let second = preferNew ? self : newer
        // 同一天优先保留精度更高的记录。两天冲突时，不把另一天的时间移过来。
        let useOtherTime = first.date == nil || (first.date == second.date && first.captureTime == nil)
        return PhotoMetadata(camera: first.camera ?? second.camera,
                             lens: first.lens ?? second.lens,
                             date: useOtherTime ? second.captureTimestamp : first.captureTimestamp,
                             liveID: first.liveID ?? second.liveID,
                             inspected: inspected || newer.inspected)
    }

    private static func clean(_ text: String?) -> String? {
        guard let text else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
        guard !trimmed.isEmpty, trimmed.utf8.count <= 512, !trimmed.contains("\0") else { return nil }
        return trimmed
    }

    /// EXIF 的 yyyy:MM:dd 和已经规范化的 yyyy-MM-dd 都允许。拒绝零值和非法日期。
    public static func standardizedDate(_ value: String?) -> String? {
        clean(value).flatMap(captureDay)
    }

    private static func captureDay(_ value: String) -> String? {
        var day = Array(value.utf8.prefix(10))
        guard day.count == 10, day[4] == day[7], day[4] == 58 || day[4] == 45 else { return nil }
        for index in day.indices where index != 4 && index != 7 {
            guard (48...57).contains(day[index]) else { return nil }
        }
        let year = day[0..<4].reduce(0) { $0 * 10 + Int($1 - 48) }
        let month = Int(day[5] - 48) * 10 + Int(day[6] - 48)
        let number = Int(day[8] - 48) * 10 + Int(day[9] - 48)
        let leap = year.isMultiple(of: 4) && (!year.isMultiple(of: 100) || year.isMultiple(of: 400))
        let lengths = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        guard year > 0, (1...12).contains(month), (1...lengths[month - 1]).contains(number) else { return nil }
        day[4] = 45
        day[7] = 45
        return String(decoding: day, as: UTF8.self)
    }

    /// EXIF 用空格分隔，ISO 8601 也可用 T。小数秒和偏移量不参与显示或换日。
    private static func clockTime(_ value: String) -> String? {
        let bytes = Array(value.utf8.dropFirst(10).prefix(9))
        guard bytes.count == 9, bytes[0] == 32 || bytes[0] == 84,
              bytes[3] == 58, bytes[6] == 58 else { return nil }
        for index in [1, 2, 4, 5, 7, 8] where !(48...57).contains(bytes[index]) { return nil }
        func pair(_ i: Int) -> Int { Int(bytes[i] - 48) * 10 + Int(bytes[i + 1] - 48) }
        guard pair(1) < 24, pair(4) < 60, pair(7) < 60 else { return nil }
        return String(decoding: bytes.dropFirst(), as: UTF8.self)
    }
}
