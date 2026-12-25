import Foundation

/// One display-ready line of the metadata inspector.
public struct MetadataRow {
    /// Chinese label shown on the left, for example `相机型号`.
    public let label: String
    /// Raw EXIFTool tag name, shown as secondary text, for example `Model`.
    public let tagName: String
    /// Formatted value ready for display. Never empty: an empty tag reads `—`.
    public let value: String
    /// True when the value is long or list-like, so the caller should allow wrapping.
    public let isLong: Bool
    /// True for EXIFTool's own complaints (`Warning`, `Error`): the panel colours them so a reader
    /// notices "这个文件读不全" instead of scanning past it as one more tag.
    public let isNotice: Bool

    public init(label: String, tagName: String, value: String, isLong: Bool, isNotice: Bool = false) {
        self.label = label
        self.tagName = tagName
        self.value = value
        self.isLong = isLong
        self.isNotice = isNotice
    }
}

/// A titled group of rows, rendered as one block in the side panel.
public struct MetadataSection {
    public let title: String
    /// SF Symbol the panel draws next to the title. Empty when the section has none.
    public let symbol: String
    public let rows: [MetadataRow]

    public init(title: String, symbol: String = "", rows: [MetadataRow]) {
        self.title = title
        self.symbol = symbol
        self.rows = rows
    }
}

/// Turns raw `ExifMetadata` into the grouped, Chinese, human-readable list the side panel shows.
///
/// Everything here is pure and cheap: one pass over the tags (plus one sort) per call, so it is
/// safe to run on the main thread every time the selection changes. Values are formatted once,
/// never re-parsed per row.
public enum MetadataPresenter {

    // MARK: - Public API

    /// Groups and formats tags for display. Empty sections are dropped, section order is fixed:
    /// 提示, 基本信息, 相机, 拍摄参数, 时间, 定位, 图像, 视频, 其他.
    public static func sections(for metadata: ExifMetadata) -> [MetadataSection] {
        var buckets: [Section: [MetadataRow]] = [:]
        for presented in presentedRows(for: metadata) {
            buckets[presented.section, default: []].append(presented.row)
        }
        return Section.allCases.compactMap { section in
            guard let rows = buckets[section], !rows.isEmpty else { return nil }
            return MetadataSection(title: section.title, symbol: section.symbol, rows: rows)
        }
    }

    /// One-line summary for a top bar, for example
    /// `iPhone 6s Plus · 4.2mm · f/2.2 · 1/484s · ISO 25 · 4032×3024`.
    /// Unknown parts are omitted; the result is `""` when nothing useful is known.
    public static func summary(for metadata: ExifMetadata) -> String {
        let index = TagIndex(tags: metadata.tags)
        var parts: [String] = []
        if let model = index.text("Model") ?? index.text("Make") {
            parts.append(model)
        }
        if let focal = index.number("FocalLength") {
            parts.append(decimal(focal, digits: 2) + "mm")
        }
        if let aperture = index.number("FNumber") {
            parts.append("f/" + decimal(aperture, digits: 2))
        }
        if let seconds = index.number("ExposureTime").flatMap(exposureSeconds) {
            parts.append(seconds + "s")
        }
        if let iso = index.number("ISO") ?? index.number("ISOSpeedRatings") {
            parts.append("ISO " + integer(iso))
        }
        if let size = summaryImageSize(index) {
            parts.append(size)
        }
        return parts.joined(separator: " · ")
    }

    /// Plain-text dump for the "复制全部" button: one `Group:Tag<TAB>value` line per displayed row,
    /// in the same order as `sections(for:)`.
    public static func plainText(for metadata: ExifMetadata) -> String {
        presentedRows(for: metadata)
            .map { "\($0.tag.key)\t\($0.row.value)" }
            .joined(separator: "\n")
    }

    /// Chinese label for a tag name, used for tooltips and for tags that are not in the metadata.
    /// Returns `""` when the name is unknown.
    public static func hint(forTag name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return entriesByName[trimmed]?.entry.label ?? ""
    }

    // MARK: - Sections

    private enum Section: Int, CaseIterable {
        case notice, basic, camera, capture, time, location, image, video, other

        var title: String {
            switch self {
            case .notice: return "提示"
            case .basic: return "基本信息"
            case .camera: return "相机"
            case .capture: return "拍摄参数"
            case .time: return "时间"
            case .location: return "定位"
            case .image: return "图像"
            case .video: return "视频"
            case .other: return "其他"
            }
        }

        /// Drawn in front of the title by the panel; the presenter stays free of AppKit.
        var symbol: String {
            switch self {
            case .notice: return "exclamationmark.triangle"
            case .basic: return "doc.text"
            case .camera: return "camera"
            case .capture: return "camera.aperture"
            case .time: return "clock"
            case .location: return "location"
            case .image: return "photo"
            case .video: return "film"
            case .other: return "ellipsis.circle"
            }
        }
    }

    // MARK: - Value formats

    private enum Format {
        case text
        case fileSize
        case filePermissions
        case date
        case orientation
        case exposureTime
        case fNumber
        case iso
        case focalLength
        case focalLength35
        case exposureCompensation
        case pixels
        case imageSize
        case megapixels
        case duration
        case frameRate
        case audioChannels
        case audioSampleRate
        case bits
        case bitsPerSample
        case degrees
        case meters
        case dpi
        case bitrate
        case gpsSpeed
        case gpsCoordinate
        case gpsPosition
        case subseconds
        case choice(Choice)
    }

    private enum Choice {
        case exposureProgram
        case exposureMode
        case meteringMode
        case flash
        case whiteBalance
        case sceneCaptureType
        case lightSource
        case colorSpace
        case customRendered
        case contrast
        case saturation
        case sharpness
        case sensingMethod
        case resolutionUnit
        case altitudeReference
    }

    // MARK: - Tag table
    //
    // `key` is the EXIFTool `-G -s` name. Only the canonical group is listed: a tag from another
    // group with the same name falls back to the first entry for that name, so `XMP:Model` and
    // `QuickTime:Model` both reuse `EXIF:Model`. Declaration order is the row order inside a
    // section, which keeps the panel stable between photos.

    private struct Entry {
        let key: String
        let section: Section
        let label: String
        let format: Format
        /// EXIFTool's own complaints and anything else the reader must not miss.
        var isNotice: Bool { section == .notice }
    }

    private static let table: [Entry] = [
        // 提示：exiftool 自己说的话排在最前面，读不到的东西不该藏在几百个标签中间。
        Entry(key: "ExifTool:Error", section: .notice, label: "无法读取", format: .text),
        Entry(key: "ExifTool:Warning", section: .notice, label: "警告", format: .text),

        // 基本信息
        Entry(key: "File:FileName", section: .basic, label: "文件名", format: .text),
        Entry(key: "File:FileSize", section: .basic, label: "文件大小", format: .fileSize),
        Entry(key: "File:FileType", section: .basic, label: "文件类型", format: .text),
        Entry(key: "File:FileTypeExtension", section: .basic, label: "扩展名", format: .text),
        Entry(key: "File:MIMEType", section: .basic, label: "MIME 类型", format: .text),
        Entry(key: "File:FileModifyDate", section: .basic, label: "修改日期", format: .date),
        Entry(key: "File:FileCreateDate", section: .basic, label: "创建日期", format: .date),
        Entry(key: "File:FileAccessDate", section: .basic, label: "访问日期", format: .date),
        Entry(key: "File:FileInodeChangeDate", section: .basic, label: "状态更改日期", format: .date),
        Entry(key: "File:FilePermissions", section: .basic, label: "文件权限", format: .filePermissions),
        Entry(key: "File:Directory", section: .basic, label: "所在文件夹", format: .text),
        Entry(key: "File:ResourceForkSize", section: .basic, label: "资源分支", format: .fileSize),
        Entry(key: "File:FileVersion", section: .basic, label: "文件版本", format: .text),
        Entry(key: "ExifTool:ExifToolVersion", section: .basic, label: "ExifTool 版本", format: .text),
        Entry(key: "SourceFile", section: .basic, label: "源文件", format: .text),

        // 相机
        Entry(key: "EXIF:Make", section: .camera, label: "制造商", format: .text),
        Entry(key: "EXIF:Model", section: .camera, label: "相机型号", format: .text),
        Entry(key: "EXIF:LensMake", section: .camera, label: "镜头制造商", format: .text),
        Entry(key: "EXIF:LensModel", section: .camera, label: "镜头型号", format: .text),
        Entry(key: "EXIF:LensInfo", section: .camera, label: "镜头参数", format: .text),
        Entry(key: "EXIF:LensSerialNumber", section: .camera, label: "镜头序列号", format: .text),
        Entry(key: "Composite:LensID", section: .camera, label: "镜头标识", format: .text),
        Entry(key: "EXIF:SerialNumber", section: .camera, label: "机身序列号", format: .text),
        Entry(key: "EXIF:OwnerName", section: .camera, label: "相机所有者", format: .text),
        Entry(key: "EXIF:Software", section: .camera, label: "固件或软件", format: .text),

        // 拍摄参数
        Entry(key: "EXIF:ExposureTime", section: .capture, label: "曝光时间", format: .exposureTime),
        Entry(key: "EXIF:ShutterSpeedValue", section: .capture, label: "快门速度", format: .exposureTime),
        Entry(key: "EXIF:FNumber", section: .capture, label: "光圈", format: .fNumber),
        Entry(key: "EXIF:ApertureValue", section: .capture, label: "光圈值", format: .fNumber),
        Entry(key: "EXIF:MaxApertureValue", section: .capture, label: "最大光圈", format: .fNumber),
        Entry(key: "EXIF:ISO", section: .capture, label: "感光度", format: .iso),
        Entry(key: "EXIF:ISOSpeedRatings", section: .capture, label: "感光度", format: .iso),
        Entry(key: "EXIF:ExposureCompensation", section: .capture, label: "曝光补偿", format: .exposureCompensation),
        Entry(key: "EXIF:ExposureProgram", section: .capture, label: "曝光程序", format: .choice(.exposureProgram)),
        Entry(key: "EXIF:ExposureMode", section: .capture, label: "曝光模式", format: .choice(.exposureMode)),
        Entry(key: "EXIF:MeteringMode", section: .capture, label: "测光模式", format: .choice(.meteringMode)),
        Entry(key: "EXIF:Flash", section: .capture, label: "闪光灯", format: .choice(.flash)),
        Entry(key: "EXIF:WhiteBalance", section: .capture, label: "白平衡", format: .choice(.whiteBalance)),
        Entry(key: "EXIF:LightSource", section: .capture, label: "光源", format: .choice(.lightSource)),
        Entry(key: "EXIF:FocalLength", section: .capture, label: "焦距", format: .focalLength),
        Entry(key: "EXIF:FocalLengthIn35mmFormat", section: .capture, label: "等效焦距", format: .focalLength35),
        Entry(key: "EXIF:SubjectDistance", section: .capture, label: "主体距离", format: .meters),
        Entry(key: "EXIF:SubjectArea", section: .capture, label: "主体区域", format: .text),
        Entry(key: "EXIF:SceneCaptureType", section: .capture, label: "场景类型", format: .choice(.sceneCaptureType)),
        Entry(key: "EXIF:CustomRendered", section: .capture, label: "自定义处理", format: .choice(.customRendered)),
        Entry(key: "EXIF:DigitalZoomRatio", section: .capture, label: "数码变焦", format: .text),
        Entry(key: "EXIF:BrightnessValue", section: .capture, label: "亮度", format: .exposureCompensation),
        Entry(key: "EXIF:Contrast", section: .capture, label: "对比度", format: .choice(.contrast)),
        Entry(key: "EXIF:Saturation", section: .capture, label: "饱和度", format: .choice(.saturation)),
        Entry(key: "EXIF:Sharpness", section: .capture, label: "锐度", format: .choice(.sharpness)),
        Entry(key: "EXIF:SensingMethod", section: .capture, label: "感光方式", format: .choice(.sensingMethod)),

        // 时间
        Entry(key: "EXIF:DateTimeOriginal", section: .time, label: "拍摄时间", format: .date),
        Entry(key: "EXIF:CreateDate", section: .time, label: "创建时间", format: .date),
        Entry(key: "EXIF:ModifyDate", section: .time, label: "修改时间", format: .date),
        Entry(key: "EXIF:SubSecTimeOriginal", section: .time, label: "秒以下", format: .subseconds),
        Entry(key: "QuickTime:CreationDate", section: .time, label: "创建时间（本地）", format: .date),

        // 定位
        Entry(key: "EXIF:GPSLatitude", section: .location, label: "纬度", format: .gpsCoordinate),
        Entry(key: "EXIF:GPSLongitude", section: .location, label: "经度", format: .gpsCoordinate),
        Entry(key: "EXIF:GPSPosition", section: .location, label: "坐标", format: .gpsPosition),
        Entry(key: "QuickTime:GPSCoordinates", section: .location, label: "坐标", format: .gpsPosition),
        Entry(key: "EXIF:GPSAltitude", section: .location, label: "海拔", format: .meters),
        Entry(key: "EXIF:GPSAltitudeRef", section: .location, label: "海拔基准", format: .choice(.altitudeReference)),
        Entry(key: "EXIF:GPSSpeed", section: .location, label: "移动速度", format: .gpsSpeed),
        Entry(key: "EXIF:GPSImgDirection", section: .location, label: "拍摄方向", format: .degrees),
        Entry(key: "EXIF:GPSHPositioningError", section: .location, label: "水平定位误差", format: .meters),

        // 图像
        Entry(key: "Composite:ImageSize", section: .image, label: "图像尺寸", format: .imageSize),
        Entry(key: "EXIF:ExifImageWidth", section: .image, label: "宽度", format: .pixels),
        Entry(key: "EXIF:ExifImageHeight", section: .image, label: "高度", format: .pixels),
        Entry(key: "EXIF:ImageWidth", section: .image, label: "宽度", format: .pixels),
        Entry(key: "EXIF:ImageHeight", section: .image, label: "高度", format: .pixels),
        Entry(key: "Composite:Megapixels", section: .image, label: "像素", format: .megapixels),
        Entry(key: "EXIF:Orientation", section: .image, label: "方向", format: .orientation),
        Entry(key: "Composite:Rotation", section: .image, label: "旋转", format: .degrees),
        Entry(key: "EXIF:ColorSpace", section: .image, label: "色彩空间", format: .choice(.colorSpace)),
        Entry(key: "EXIF:BitsPerSample", section: .image, label: "位深", format: .bitsPerSample),
        Entry(key: "EXIF:XResolution", section: .image, label: "水平分辨率", format: .dpi),
        Entry(key: "EXIF:YResolution", section: .image, label: "垂直分辨率", format: .dpi),
        Entry(key: "EXIF:ResolutionUnit", section: .image, label: "分辨率单位", format: .choice(.resolutionUnit)),

        // 视频
        Entry(key: "QuickTime:Duration", section: .video, label: "时长", format: .duration),
        Entry(key: "QuickTime:VideoFrameRate", section: .video, label: "帧率", format: .frameRate),
        Entry(key: "QuickTime:CompressorName", section: .video, label: "视频编码", format: .text),
        Entry(key: "QuickTime:CompressorID", section: .video, label: "视频编码 ID", format: .text),
        Entry(key: "QuickTime:AudioFormat", section: .video, label: "音频编码", format: .text),
        Entry(key: "QuickTime:AudioChannels", section: .video, label: "音频声道", format: .audioChannels),
        Entry(key: "QuickTime:AudioSampleRate", section: .video, label: "音频采样率", format: .audioSampleRate),
        Entry(key: "QuickTime:AudioBitsPerSample", section: .video, label: "音频位深", format: .bits),
        Entry(key: "QuickTime:BitDepth", section: .video, label: "位深", format: .bits),
        Entry(key: "QuickTime:Rotation", section: .video, label: "旋转", format: .degrees),
        Entry(key: "Composite:AvgBitrate", section: .video, label: "平均码率", format: .bitrate)
    ]

    /// `Group:Tag` -> entry, and `Tag` -> first entry with that name.
    private static let entriesByKey: [String: (entry: Entry, rank: Int)] = {
        var result: [String: (entry: Entry, rank: Int)] = [:]
        for (rank, entry) in table.enumerated() where result[entry.key] == nil {
            result[entry.key] = (entry, rank)
        }
        return result
    }()

    private static let entriesByName: [String: (entry: Entry, rank: Int)] = {
        var result: [String: (entry: Entry, rank: Int)] = [:]
        for (rank, entry) in table.enumerated() {
            let name = entry.key.split(separator: ":", maxSplits: 1).last.map(String.init) ?? entry.key
            if result[name] == nil { result[name] = (entry, rank) }
        }
        return result
    }()

    /// Section used for tags that are not in the table, chosen by EXIFTool group.
    private static let groupSections: [String: Section] = [
        "File": .basic, "System": .basic, "ExifTool": .basic,
        "JFIF": .image, "ICC_Profile": .image, "PNG": .image, "GIF": .image, "BMP": .image,
        "QuickTime": .video, "RIFF": .video, "MXF": .video,
        "GPS": .location
    ]

    // MARK: - Row building

    private struct PresentedRow {
        let section: Section
        let rank: Int
        let tag: ExifTag
        let row: MetadataRow
    }

    private static func presentedRows(for metadata: ExifMetadata) -> [PresentedRow] {
        let index = TagIndex(tags: metadata.tags)
        var rows: [PresentedRow] = []
        rows.reserveCapacity(metadata.tags.count)
        // A photo often reports the same fact twice (EXIF:GPSLatitude and Composite:GPSLatitude);
        // one row per label per section is kept, preferring the most derived group.
        var occupied: [String: Int] = [:]

        for tag in metadata.tags {
            let hit = lookup(tag)
            let section = hit?.entry.section ?? fallbackSection(for: tag)
            let label = hit?.entry.label ?? tag.name
            let value = displayValue(for: tag, entry: hit?.entry, index: index)
            let row = MetadataRow(label: label, tagName: tag.name, value: value, isLong: isLong(value),
                                  isNotice: hit?.entry.isNotice ?? false)
            let presented = PresentedRow(section: section, rank: hit?.rank ?? Int.max, tag: tag, row: row)
            let key = "\(section.rawValue)\u{1}\(label)"
            if let existing = occupied[key] {
                if isPreferred(tag, over: rows[existing].tag) { rows[existing] = presented }
            } else {
                occupied[key] = rows.count
                rows.append(presented)
            }
        }

        // Unmapped rows keep a deterministic place: after the mapped ones, by tag key.
        rows.sort { left, right in
            left.rank == right.rank ? left.tag.key < right.tag.key : left.rank < right.rank
        }
        return rows
    }

    private static func lookup(_ tag: ExifTag) -> (entry: Entry, rank: Int)? {
        entriesByKey[tag.key] ?? entriesByName[tag.name]
    }

    private static func fallbackSection(for tag: ExifTag) -> Section {
        // GPS tags live in several groups, so they are recognised by name.
        if tag.name.hasPrefix("GPS") { return .location }
        guard !tag.group.isEmpty else { return .other }
        return groupSections[tag.group] ?? .other
    }

    /// Composite values are derived and win over the EXIF originals; File/System duplicates lose.
    private static func isPreferred(_ candidate: ExifTag, over existing: ExifTag) -> Bool {
        let candidateRank = groupRank(candidate.group)
        let existingRank = groupRank(existing.group)
        if candidateRank != existingRank { return candidateRank < existingRank }
        return candidate.key < existing.key
    }

    private static func groupRank(_ group: String) -> Int {
        switch group {
        case "Composite": return 0
        case "EXIF", "GPS": return 1
        case "QuickTime": return 2
        case "XMP": return 3
        case "File": return 4
        case "System": return 5
        default: return 6
        }
    }

    private static func displayValue(for tag: ExifTag, entry: Entry?, index: TagIndex) -> String {
        let raw = tag.raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return "—" }
        guard let format = entry?.format else { return raw }
        switch format {
        case .text:
            return raw
        case .fileSize:
            return fileSizeText(raw)
        case .filePermissions:
            return permissionsText(raw)
        case .date:
            return dateText(raw)
        case .orientation:
            return orientations[raw] ?? raw
        case .exposureTime:
            guard let value = seconds(raw), let text = exposureSeconds(value) else { return raw }
            return text + " 秒"
        case .fNumber:
            guard let value = number(raw) else { return raw }
            return "f/" + decimal(value, digits: 2)
        case .iso:
            guard let value = number(raw) else { return "ISO " + raw }
            return "ISO " + integer(value)
        case .focalLength:
            guard let value = number(raw) else { return raw }
            return decimal(value, digits: 2) + " mm"
        case .focalLength35:
            guard let value = number(raw) else { return raw }
            return decimal(value, digits: 2) + " mm（等效）"
        case .exposureCompensation:
            guard let value = number(raw) else { return raw }
            return signed(value, digits: 1) + " EV"
        case .pixels:
            guard let value = number(raw) else { return raw }
            return integer(value) + " px"
        case .imageSize:
            return imageSizeText(raw) ?? raw
        case .megapixels:
            guard let value = number(raw) else { return raw }
            return decimal(value, digits: 1) + " MP"
        case .duration:
            return durationText(raw) ?? raw
        case .frameRate:
            guard let value = number(raw) else { return raw }
            return decimal(value, digits: 2) + " fps"
        case .audioChannels:
            guard let value = number(raw) else { return raw }
            return integer(value) + " 声道"
        case .audioSampleRate:
            guard let value = number(raw) else { return raw }
            return value >= 1000 ? decimal(value / 1000, digits: 1) + " kHz" : integer(value) + " Hz"
        case .bits:
            guard let value = number(raw) else { return raw }
            return integer(value) + " 位"
        case .bitsPerSample:
            return bitsPerSampleText(raw) ?? raw
        case .degrees:
            guard let value = number(raw) else { return raw }
            return decimal(value, digits: 1) + "°"
        case .meters:
            guard let value = number(raw) else { return raw }
            return decimal(value, digits: 1) + " m"
        case .dpi:
            guard let value = number(raw) else { return raw }
            return integer(value) + " dpi"
        case .bitrate:
            guard let value = number(raw), value > 0 else { return raw }
            return decimal(value / 1_000_000, digits: 1) + " Mbps"
        case .gpsSpeed:
            guard let value = number(raw) else { return raw }
            let amount = decimal(value, digits: 2)
            let unit = speedUnit(index.text("GPSSpeedRef"))
            return unit.isEmpty ? amount : amount + " " + unit
        case .gpsCoordinate:
            return gpsCoordinateText(tag, raw: raw, index: index) ?? raw
        case .gpsPosition:
            return gpsPositionText(tag, raw: raw, index: index) ?? raw
        case .subseconds:
            return raw.allSatisfy { $0.isNumber } ? "0." + raw + " 秒" : raw
        case .choice(let choice):
            return choiceText(choice, raw: raw)
        }
    }

    // MARK: - Scalar helpers

    private static let posix = Locale(identifier: "en_US_POSIX")

    private static func number(_ raw: String) -> Double? {
        guard let value = Double(raw), value.isFinite else { return nil }
        return value
    }

    /// `a/b` as written by EXIFTool, or plain seconds.
    private static func seconds(_ raw: String) -> Double? {
        if let slash = raw.firstIndex(of: "/") {
            guard let numerator = number(String(raw[raw.startIndex..<slash])),
                  let denominator = number(String(raw[raw.index(after: slash)...])),
                  denominator != 0 else { return nil }
            return numerator / denominator
        }
        return number(raw)
    }

    /// Fixed-point text without a trailing `.0`; never traps on huge or non-finite input.
    private static func decimal(_ value: Double, digits: Int) -> String {
        guard value.isFinite else { return "" }
        let text = String(format: "%.\(digits)f", locale: posix, value)
        guard text.contains(".") else { return text }
        var trimmed = text
        while trimmed.hasSuffix("0") { trimmed.removeLast() }
        if trimmed.hasSuffix(".") { trimmed.removeLast() }
        return trimmed.isEmpty ? "0" : trimmed
    }

    private static func signed(_ value: Double, digits: Int) -> String {
        (value < 0 ? "-" : "+") + fixed(abs(value), digits: digits)
    }

    /// Fixed-point text that keeps its trailing zeros, for values whose width should not jump
    /// around (`+0.0 EV`, GPS degrees).
    private static func fixed(_ value: Double, digits: Int) -> String {
        guard value.isFinite else { return "" }
        return String(format: "%.\(digits)f", locale: posix, value)
    }

    private static func integer(_ value: Double) -> String {
        guard value.magnitude < 9.0e15 else { return decimal(value, digits: 0) }
        return String(Int(value.rounded()))
    }

    /// `100644` -> `rw-r--r--`. The last three octal digits are the permissions and a fourth is the
    /// setuid/setgid/sticky digit; anything that is not a mode word (exiftool usually prints the
    /// symbolic form) is left exactly as EXIFTool wrote it.
    private static func permissionsText(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        let digits = trimmed.count > 3 ? String(trimmed.suffix(4)) : trimmed
        guard digits.count == 3 || digits.count == 4, digits.allSatisfy({ $0.isNumber }),
              let bits = Int(digits, radix: 8) else { return trimmed }
        let triple = bits & 0o777
        var text = ""
        for shift in [6, 3, 0] {
            let group = (triple >> shift) & 0o7
            text.append(group & 0o4 != 0 ? "r" : "-")
            text.append(group & 0o2 != 0 ? "w" : "-")
            text.append(group & 0o1 != 0 ? "x" : "-")
        }
        guard digits.count == 4, let special = Int(String(digits.first!), radix: 8), special != 0 else {
            return text
        }
        var characters = Array(text)
        if special & 0o4 != 0 { characters[2] = characters[2] == "x" ? "s" : "S" }
        if special & 0o2 != 0 { characters[5] = characters[5] == "x" ? "s" : "S" }
        if special & 0o1 != 0 { characters[8] = characters[8] == "x" ? "t" : "T" }
        return String(characters)
    }

    private static func fileSizeText(_ raw: String) -> String {
        guard let bytes = number(raw) else { return raw }
        let units = ["B", "KB", "MB", "GB", "TB", "PB"]
        var value = abs(bytes)
        var unit = 0
        while value >= 1024, unit < units.count - 1 {
            value /= 1024
            unit += 1
        }
        let sign = bytes < 0 ? "-" : ""
        return unit == 0 ? sign + integer(value) + " B" : sign + decimal(value, digits: 1) + " " + units[unit]
    }

    /// `1/484`, `2.5`, `0.005` -> `1/484`, `2.5`, `1/200` (no unit).
    private static func exposureSeconds(_ value: Double) -> String? {
        guard value > 0 else { return nil }
        if value >= 1 { return decimal(value, digits: 1) }
        let reciprocal = 1 / value
        let rounded = reciprocal.rounded()
        if rounded >= 1, abs(reciprocal - rounded) <= max(0.02, reciprocal * 0.005) {
            return "1/" + integer(rounded)
        }
        return decimal(value, digits: 3)
    }

    private static let orientations: [String: String] = [
        "1": "正常",
        "2": "镜像 水平",
        "3": "旋转 180°",
        "4": "镜像 垂直",
        "5": "镜像 水平并顺时针旋转 270°",
        "6": "顺时针旋转 90°",
        "7": "镜像 水平并顺时针旋转 90°",
        "8": "顺时针旋转 270°"
    ]

    /// `4032 3024` and `4032x3024` both become `4032×3024`.
    private static func imageSizeText(_ raw: String) -> String? {
        let parts = raw.split { $0 == " " || $0 == "," || $0 == "x" || $0 == "×" || $0 == "\t" }
        guard parts.count >= 2 else { return nil }
        let values = parts.prefix(2).compactMap { number(String($0)) }
        guard values.count == 2 else { return nil }
        return integer(values[0]) + "×" + integer(values[1])
    }

    private static func durationText(_ raw: String) -> String? {
        guard let value = number(raw), value >= 0, value < 1.0e9 else { return nil }
        let total = Int(value.rounded())
        let seconds = total % 60
        let minutes = (total / 60) % 60
        let hours = total / 3600
        return hours > 0
            ? String(format: "%d:%02d:%02d", locale: posix, hours, minutes, seconds)
            : String(format: "%d:%02d", locale: posix, minutes, seconds)
    }

    private static func bitsPerSampleText(_ raw: String) -> String? {
        let parts = raw.split { $0 == " " || $0 == "," || $0 == "\t" }.map(String.init)
        guard !parts.isEmpty else { return nil }
        if Set(parts).count == 1 { return parts[0] + " 位/通道" }
        return parts.joined(separator: "、") + " 位"
    }

    private static func speedUnit(_ reference: String?) -> String {
        switch reference?.uppercased() {
        case "M": return "mph"
        case "N": return "kn"
        case "K": return "km/h"
        default: return ""
        }
    }

    /// EXIF stores unsigned degrees plus a hemisphere reference; Composite already carries the sign.
    private static func gpsCoordinateText(_ tag: ExifTag, raw: String, index: TagIndex) -> String? {
        guard let value = number(raw) else { return nil }
        let isLatitude = tag.name.contains("Latitude")
        let reference = index.text(isLatitude ? "GPSLatitudeRef" : "GPSLongitudeRef")
        let unsigned = tag.group == "EXIF" || tag.group == "GPS"
        return coordinateText(value, reference: reference, isLatitude: isLatitude, unsigned: unsigned)
    }

    private static func gpsPositionText(_ tag: ExifTag, raw: String, index: TagIndex) -> String? {
        let values = raw.split { $0 == " " || $0 == "," || $0 == "\t" }.compactMap { number(String($0)) }
        guard values.count >= 2 else { return nil }
        // EXIF writes `36.9 111.4` with separate hemisphere tags; QuickTime writes signed values.
        let unsigned = tag.group == "EXIF" || tag.group == "GPS"
        let latitude = coordinateText(values[0], reference: index.text("GPSLatitudeRef"),
            isLatitude: true, unsigned: unsigned)
        let longitude = coordinateText(values[1], reference: index.text("GPSLongitudeRef"),
            isLatitude: false, unsigned: unsigned)
        return latitude + ", " + longitude
    }

    private static func coordinateText(_ value: Double, reference: String?, isLatitude: Bool, unsigned: Bool) -> String {
        var result = value
        if unsigned, let reference = reference, !reference.isEmpty {
            let negative = isLatitude ? reference.hasPrefix("S") : reference.hasPrefix("W")
            result = negative ? -abs(value) : abs(value)
        }
        return fixed(result, digits: 6)
    }

    // MARK: - Dates

    private static let plainDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = posix
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        formatter.isLenient = false
        return formatter
    }()

    private static let isoDateFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }()

    private static func dateText(_ raw: String) -> String {
        guard let date = parseDate(raw) else { return raw }
        return plainDateFormatter.string(from: date)
    }

    /// Accepts EXIF `2017:07:02 11:20:38` and QuickTime `2017-07-02T11:20:38+0800`.
    /// The zone offset is dropped on purpose: the panel shows the camera's wall clock, so
    /// `11:20:38+0800` stays `11:20:38` instead of being shifted into the viewer's zone.
    private static func parseDate(_ raw: String) -> Date? {
        var core = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !core.isEmpty else { return nil }
        if core.hasSuffix("Z") || core.hasSuffix("z") { core.removeLast() }
        if let zone = zoneStart(in: core) { core = String(core[core.startIndex..<zone]) }
        if let dot = core.firstIndex(of: ".") { core = String(core[..<dot]) }
        guard core.count == 19, isDateShape(core) else { return nil }
        // Both EXIF and QuickTime spellings are normalised to `yyyy-MM-dd HH:mm:ss` first, so a
        // single non-lenient formatter validates the calendar day and the clock.
        let usesISOSpelling = core.contains("T")
        var normalized = core
        if core.dropFirst(4).first == ":" {
            let datePart = core.startIndex..<core.index(core.startIndex, offsetBy: 10)
            normalized = core.replacingOccurrences(of: ":", with: "-", options: [], range: datePart)
        }
        normalized = normalized.replacingOccurrences(of: "T", with: " ")
        let parsed = usesISOSpelling
            ? isoDateFormatter.date(from: core + "Z")
            : plainDateFormatter.date(from: normalized)
        // Reject dates DateFormatter would silently roll over (2021:02:30 -> 2021-03-02).
        guard let date = parsed, plainDateFormatter.string(from: date) == normalized else { return nil }
        return date
    }

    /// First `+`, or `-` after the date part, i.e. the start of the zone offset.
    private static func zoneStart(in value: String) -> String.Index? {
        var index = value.startIndex
        var offset = 0
        while index < value.endIndex {
            let character = value[index]
            if character == "+" || (character == "-" && offset >= 10) { return index }
            index = value.index(after: index)
            offset += 1
        }
        return nil
    }

    /// Cheap shape check so that garbage never reaches DateFormatter: `dddd-dd-dd dd:dd:dd`.
    private static func isDateShape(_ value: String) -> Bool {
        let digits: Set<Int> = [0, 1, 2, 3, 5, 6, 8, 9, 11, 12, 14, 15, 17, 18]
        let separators: Set<Int> = [4, 7, 13, 16]
        var position = 0
        for character in value {
            if digits.contains(position) {
                guard character.isASCII, character.isNumber else { return false }
            } else if separators.contains(position) {
                guard character == "-" || character == " " || character == ":" else { return false }
            } else {
                guard character == "-" || character == " " || character == ":" || character == "T" else { return false }
            }
            position += 1
        }
        return position == 19
    }

    // MARK: - Enum tables

    private static func choiceText(_ choice: Choice, raw: String) -> String {
        switch choice {
        case .flash:
            return flashText(raw)
        case .exposureProgram:
            return lookup(exposurePrograms, raw)
        case .exposureMode:
            return lookup(exposureModes, raw)
        case .meteringMode:
            return lookup(meteringModes, raw)
        case .whiteBalance:
            return lookup(whiteBalances, raw)
        case .sceneCaptureType:
            return lookup(sceneCaptureTypes, raw)
        case .lightSource:
            return lookup(lightSources, raw)
        case .colorSpace:
            return lookup(colorSpaces, raw)
        case .customRendered:
            return lookup(customRendereds, raw)
        case .contrast:
            return lookup(contrasts, raw)
        case .saturation:
            return lookup(saturations, raw)
        case .sharpness:
            return lookup(sharpnesses, raw)
        case .sensingMethod:
            return lookup(sensingMethods, raw)
        case .resolutionUnit:
            return lookup(resolutionUnits, raw)
        case .altitudeReference:
            return lookup(altitudeReferences, raw)
        }
    }

    /// EXIFTool `-n` prints enum values as numbers; unknown values stay as written.
    private static func lookup(_ table: [String: String], _ raw: String) -> String {
        if let hit = table[raw] { return hit }
        if let value = number(raw), let hit = table[integer(value)] { return hit }
        return raw
    }

    /// EXIF Flash is a bit field: 0 fired, 3-4 mode, 5 no flash function, 6 red-eye.
    private static func flashText(_ raw: String) -> String {
        guard let value = number(raw), value >= 0, value < 1000 else { return raw }
        let bits = Int(value.rounded())
        if bits & 0x20 != 0 { return "无闪光灯功能" }
        let mode = (bits >> 3) & 0x3
        if bits & 0x1 != 0 {
            var text = "使用闪光灯"
            if bits & 0x40 != 0 { text += "（防红眼）" }
            switch mode {
            case 1: text += "（强制）"
            case 3: text += "（自动）"
            default: break
            }
            return text
        }
        switch mode {
        case 1: return "未使用闪光灯（强制）"
        case 2: return "强制关闭闪光灯"
        case 3: return "未使用闪光灯（自动）"
        default: return "未使用闪光灯"
        }
    }

    private static let exposurePrograms: [String: String] = [
        "0": "未定义", "1": "手动", "2": "程序自动", "3": "光圈优先", "4": "快门优先",
        "5": "创意（景深优先）", "6": "运动", "7": "人像", "8": "风景", "9": "B 门"
    ]

    private static let exposureModes: [String: String] = [
        "0": "自动曝光", "1": "手动曝光", "2": "自动包围曝光"
    ]

    private static let meteringModes: [String: String] = [
        "0": "未知", "1": "平均", "2": "中央重点平均", "3": "点测光",
        "4": "多点测光", "5": "评价测光", "6": "局部测光", "255": "其他"
    ]

    private static let whiteBalances: [String: String] = ["0": "自动", "1": "手动"]

    private static let sceneCaptureTypes: [String: String] = [
        "0": "标准", "1": "风景", "2": "人像", "3": "夜景"
    ]

    private static let lightSources: [String: String] = [
        "0": "未知", "1": "日光", "2": "荧光灯", "3": "钨丝灯", "4": "闪光灯", "9": "晴天",
        "10": "阴天", "11": "阴影", "12": "日光荧光灯", "13": "日光白荧光灯", "14": "冷白荧光灯",
        "15": "白荧光灯", "17": "标准光 A", "18": "标准光 B", "19": "标准光 C", "20": "D55",
        "21": "D65", "22": "D75", "23": "D50", "24": "影室钨丝灯", "255": "其他"
    ]

    private static let colorSpaces: [String: String] = [
        "1": "sRGB", "2": "Adobe RGB", "65535": "未校准"
    ]

    private static let customRendereds: [String: String] = ["0": "正常处理", "1": "自定义处理"]

    private static let contrasts: [String: String] = ["0": "正常", "1": "低", "2": "高"]
    private static let saturations: [String: String] = ["0": "正常", "1": "低", "2": "高"]
    private static let sharpnesses: [String: String] = ["0": "正常", "1": "低", "2": "高"]

    private static let sensingMethods: [String: String] = [
        "1": "未定义", "2": "单芯片彩色区域传感器", "3": "双芯片彩色区域传感器",
        "4": "三芯片彩色区域传感器", "5": "彩色顺序区域传感器", "7": "三线性传感器",
        "8": "彩色顺序线性传感器"
    ]

    private static let resolutionUnits: [String: String] = ["1": "无单位", "2": "英寸", "3": "厘米"]

    private static let altitudeReferences: [String: String] = ["0": "海平面以上", "1": "海平面以下"]

    // MARK: - Summary helpers

    private static func summaryImageSize(_ index: TagIndex) -> String? {
        if let raw = index.text("ImageSize"), let text = imageSizeText(raw) { return text }
        let width = index.number("ExifImageWidth") ?? index.number("ImageWidth")
        let height = index.number("ExifImageHeight") ?? index.number("ImageHeight")
        guard let width = width, let height = height else { return nil }
        return integer(width) + "×" + integer(height)
    }

    // MARK: - Long values

    /// The caller decides how to render long values; the presenter only flags them.
    private static func isLong(_ value: String) -> Bool {
        if value.count > 40 { return true }
        if value.contains("\n") || value.contains("\r") { return true }
        var tokens = 0
        var inToken = false
        for character in value {
            let isSeparator = character == " " || character == "," || character == "，"
                || character == "\t" || character == "、"
            if isSeparator {
                inToken = false
            } else if !inToken {
                inToken = true
                tokens += 1
                if tokens > 3 { return true }
            }
        }
        return false
    }

    // MARK: - Lookup helpers

    /// Name -> tag lookup with the same group preference as the row de-duplication.
    private struct TagIndex {
        private let byName: [String: ExifTag]

        init(tags: [ExifTag]) {
            var byName: [String: ExifTag] = [:]
            byName.reserveCapacity(tags.count)
            for tag in tags {
                if let existing = byName[tag.name] {
                    if MetadataPresenter.isPreferred(tag, over: existing) { byName[tag.name] = tag }
                } else {
                    byName[tag.name] = tag
                }
            }
            self.byName = byName
        }

        func text(_ name: String) -> String? {
            guard let tag = byName[name] else { return nil }
            let value = tag.raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? nil : value
        }

        func number(_ name: String) -> Double? {
            guard let value = text(name) else { return nil }
            return MetadataPresenter.number(value)
        }
    }
}
