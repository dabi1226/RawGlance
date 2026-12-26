import Foundation

/// What a directory entry is, decided by extension only: never by opening the file.
public enum MediaKind: String, CaseIterable, Codable {
    case image
    case raw
    case video
    case audio
    case other

    /// True when the containing item can be shown on the canvas.
    /// Extensions are matched case-insensitively, without touching the filesystem.
    private static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "heic", "heif", "gif", "bmp", "tif", "tiff", "webp", "avif", "jfif"]
    private static let rawExtensions: Set<String> = ["dng", "cr2", "cr3", "nef", "arw", "raf", "rw2", "orf", "pef", "srw", "srw2"]
    /// Containers that AVFoundation and QuickTime Player open natively. These play in the app.
    private static let nativeVideoExtensions: Set<String> = ["mov", "mp4", "m4v", "qt"]
    /// Video containers the system does **not** open. They are still video — a tile shows a film
    /// icon, the length if AVFoundation can read the header, and "系统无法播放" instead of pretending
    /// to be an unknown document — but the app never decodes them itself.
    private static let foreignVideoExtensions: Set<String> = ["mkv", "webm", "avi", "mts", "m2ts", "ts", "mpg", "mpeg",
                                                             "vob", "flv", "wmv", "asf", "3gp", "3g2", "ogv", "rm", "rmvb", "divx", "f4v"]
    private static let videoExtensions: Set<String> = nativeVideoExtensions.union(foreignVideoExtensions)
    private static let audioExtensions: Set<String> = ["wav", "aif", "aiff", "m4a", "mp3", "aac", "flac", "caf", "ogg", "opus", "wma"]

    public init(extension ext: String) {
        let lowered = ext.lowercased()
        if Self.imageExtensions.contains(lowered) { self = .image }
        else if Self.rawExtensions.contains(lowered) { self = .raw }
        else if Self.videoExtensions.contains(lowered) { self = .video }
        else if Self.audioExtensions.contains(lowered) { self = .audio }
        else { self = .other }
    }

    public var isMedia: Bool { self == .image || self == .raw || self == .video || self == .audio }
    /// True when the preview or playback path can show this kind visually on the canvas.
    /// Audio has no visual frame of its own, and `.other` documents belong to external apps.
    public var isDisplayable: Bool { self == .image || self == .raw || self == .video }
    /// True when the canvas can show this kind at all: pictures as pixels, video and audio
    /// through AVFoundation.
    public var isPlayable: Bool { self == .video || self == .audio }
    /// True when a tile can show a picture of the file itself. Audio has no frame of its own.
    public var hasPoster: Bool { self == .image || self == .raw || self == .video }

    /// Containers the system can decode without extra code. The browser never decodes video
    /// itself: it hands playable files to AVFoundation and labels the rest.
    public static func isNativelyPlayable(videoExtension ext: String) -> Bool {
        nativeVideoExtensions.contains(ext.lowercased())
    }

    public var localizedName: String {
        switch self {
        case .image: return L("图像")
        case .raw: return "RAW"
        case .video: return L("视频")
        case .audio: return L("音频")
        case .other: return L("其他")
        }
    }
}

/// One directory entry, filled from a single bulk attribute call.
public struct MediaItem: Equatable, Codable {
    public let url: URL
    public let name: String
    public let kind: MediaKind
    /// True for sub-directories, which are shown so the browser can walk the tree.
    public let isDirectory: Bool
    public let size: Int64
    public let modified: Date
    public let created: Date
    public let fileID: UInt64

    public var modifiedInterval: TimeInterval { modified.timeIntervalSince1970 }
    /// A directory or an unsupported kind cannot be shown by the preview pipeline.
    public var isDisplayable: Bool { !isDirectory && kind.isDisplayable }
    /// Pictures, video and audio: what the canvas is able to put on screen.
    public var isPlayable: Bool { !isDirectory && kind.isPlayable }
    /// A video container AVFoundation can open. Foreign ones (.mkv, .avi…) are still videos, but
    /// the app shows what they are instead of handing them to a decoder that will refuse them.
    public var isNativelyPlayableVideo: Bool {
        !isDirectory && kind == .video && MediaKind.isNativelyPlayable(videoExtension: url.pathExtension)
    }

    public init(url: URL, name: String, kind: MediaKind, isDirectory: Bool,
                size: Int64, modified: Date, created: Date, fileID: UInt64) {
        self.url = url
        self.name = name
        self.kind = kind
        self.isDirectory = isDirectory
        self.size = size
        self.modified = modified
        self.created = created
        self.fileID = fileID
    }
}

/// Directory enumeration built on `getattrlistbulk`.
///
/// `FileManager.contentsOfDirectory` plus `resourceValues` issues one `stat`-class call per
/// entry; on SMB every one of those is a network round trip, which is exactly why a folder
/// with a few thousand photos stalls. `getattrlistbulk` returns up to hundreds of entries,
/// with all attributes already filled in, per single call.
public enum MediaEnumerator {
    /// Ordered as requested: `ATTR_CMN_RETURNED_ATTRS` is always first so the parser can
    /// tell which attributes are actually present.
    /// On local disks the file ID lets a later edit detect a replacement with the
    /// same name, length and timestamps. Keep the SMB request unchanged: combining
    /// IDs and hidden flags has returned invalid fields on network volumes.
    private static func makeAttrList(includeID: Bool = false) -> attrlist {
        var attrs = attrlist()
        attrs.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        var common = attrgroup_t(0)
        common |= attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
        common |= attrgroup_t(ATTR_CMN_NAME)
        common |= attrgroup_t(ATTR_CMN_OBJTYPE)
        common |= attrgroup_t(ATTR_CMN_OBJTAG)
        common |= attrgroup_t(ATTR_CMN_MODTIME)
        common |= attrgroup_t(ATTR_CMN_CRTIME)
        if includeID { common |= attrgroup_t(ATTR_CMN_FILEID) }
        attrs.commonattr = common
        var file = attrgroup_t(0)
        file |= attrgroup_t(ATTR_FILE_DATALENGTH)
        attrs.fileattr = file
        return attrs
    }

    /// Second pass: only the flags, which stay correct on their own.
    private static func makeFlagAttrList() -> attrlist {
        var attrs = attrlist()
        attrs.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        var common = attrgroup_t(0)
        common |= attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
        common |= attrgroup_t(ATTR_CMN_NAME)
        common |= attrgroup_t(ATTR_CMN_FLAGS)
        attrs.commonattr = common
        return attrs
    }

    /// 256 KiB is enough for ~500 average entries and keeps the buffer cache-friendly.
    private static let bufferSize = 256 * 1024
    /// 32 KiB (~300 entries) is plenty for folder-collage head sampling without 256 KiB per-folder allocations.
    private static let sampleBufferSize = 32 * 1024

    /// Size of the object-tag field inside a returned entry.
    ///
    /// This was measured, not assumed: with four bytes, size and modification time match `stat`
    /// for every entry on APFS *and* on SMB (the entry's own byte layout agrees — the name
    /// reference resolves, and the scalar fields land exactly where the kernel wrote them).
    private static let objTagSize = 4

    /// Checks that a directory can still be opened before using its cached listing.
    public static func verifyReadableDirectory(_ directory: URL) throws {
        close(try openDirectory(directory))
    }

    private static func openDirectory(_ directory: URL) throws -> Int32 {
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY, 0)
        guard fd >= 0 else {
            let code = errno
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [
                NSLocalizedDescriptionKey: L("无法打开目录（%@）", String(cString: strerror(code)))
            ])
        }
        return fd
    }

    /// Blocking; call from a worker queue. Returns entries in filesystem order.
    public static func scan(_ directory: URL, volume: VolumeKind? = nil) throws -> [MediaItem] {
        try scanStreaming(directory, volume: volume)
    }

    /// 流式批量枚举：
    /// 1. 批次之间支持 `shouldContinue` 即时中断，用户切走目录时不再把几万项硬扫到底；
    /// 2. 慢速大目录（耗时超过 35ms 且凑够首批条目）提前回调 `onPartial` 让首屏先出格子和缩略图；
    /// 3. 网络卷（SMB/NFS）跳过第二遍全目录 `filterHidden` 重扫（点开头隐藏文件已在首遍滤掉），
    ///    避免枚举耗时翻倍及击穿 macOS `smbfs` 内核 10,000 条目录缓存上限。
    public static func scanStreaming(_ directory: URL,
                                     volume: VolumeKind? = nil,
                                     firstBatchSize: Int = 96,
                                     shouldContinue: () -> Bool = { true },
                                     onPartial: (([MediaItem]) -> Void)? = nil) throws -> [MediaItem] {
        let fd = try openDirectory(directory)
        defer { close(fd) }

        let resolvedVolume = volume ?? VolumeKind.of(directory)
        var attrs = makeAttrList(includeID: resolvedVolume == .local || resolvedVolume == .removable)
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 8)
        defer { buffer.deallocate() }
        var items: [MediaItem] = []
        items.reserveCapacity(512)
        let startedAt = CFAbsoluteTimeGetCurrent()
        var lastPartialAt = startedAt
        var sentFirstPartial = false

        while true {
            guard shouldContinue() else { throw CancellationError() }
            let count = getattrlistbulk(fd, &attrs, buffer, bufferSize, 0)
            if count == 0 { break }
            if count < 0 {
                // Some network filesystems reject bulk enumeration; fall back to Foundation.
                if items.isEmpty { return try fallbackScan(directory) }
                break
            }
            var entry = buffer
            for _ in 0..<count {
                let length = Int(entry.loadUnaligned(fromByteOffset: 0, as: UInt32.self))
                if length <= 0 { break }
                if let item = parse(entry: entry, length: length, directory: directory) { items.append(item) }
                entry += length
            }
            if let onPartial, shouldContinue() {
                let now = CFAbsoluteTimeGetCurrent()
                let elapsed = now - startedAt
                if !sentFirstPartial, items.count >= firstBatchSize, elapsed >= 0.035 {
                    sentFirstPartial = true
                    lastPartialAt = now
                    onPartial(items)
                } else if sentFirstPartial, now - lastPartialAt >= 0.25 {
                    lastPartialAt = now
                    onPartial(items)
                }
            }
        }
        guard shouldContinue() else { throw CancellationError() }
        if resolvedVolume == .network {
            return items
        }
        return try filterHidden(items, directory: directory)
    }

    /// 只为"挑几张图"而读目录：拿够 `count` 个要的条目就**立刻停手**，不把目录读完。
    ///
    /// 文件夹格子的四宫格只要 4 张图，而日期目录动辄上千个文件——整目录扫完实测一个目录要
    /// 3.1 秒，18 个可见格子就是 12.7 秒。`getattrlistbulk` 本来就是一批一批返回的，所以这里
    /// 边读边挑，代价从"整个目录"降到"够用的那几批"。
    ///
    /// 两点取舍：
    /// * 选出来的是**文件系统顺序的前几个**候选，不是全目录里最稳定的那几个。拼贴只要求
    ///   稳定（同一目录每次同样的四张），不要求穷举，所以这个偏差是划算的。
    /// * 默认不查隐藏位：查隐藏位要再开一次目录、把整个目录重读一遍（`filterHidden`），
    ///   那就把早停省下来的时间全花回去了。点开头的文件在解析阶段已经被丢掉。
    public static func sample(_ directory: URL, count: Int,
                              skippingHidden: Bool = true,
                              shouldContinue: () -> Bool = { true }) throws -> [MediaItem] {
        guard count > 0 else { return [] }
        guard shouldContinue() else { throw CancellationError() }
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY, 0)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [
                NSLocalizedDescriptionKey: L("无法打开目录（%@）", String(cString: strerror(errno)))
            ])
        }
        defer { close(fd) }

        var attrs = makeAttrList()
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: sampleBufferSize, alignment: 8)
        defer { buffer.deallocate() }
        var found: [MediaItem] = []
        found.reserveCapacity(count)

        while found.count < count {
            guard shouldContinue() else { throw CancellationError() }
            let batch = getattrlistbulk(fd, &attrs, buffer, sampleBufferSize, 0)
            if batch == 0 { break }
            if batch < 0 {
                // 批量枚举不被支持的网络文件系统：退回 Foundation，仍然只取前 count 个。
                if found.isEmpty { return Array(try fallbackScan(directory).prefix(count)) }
                break
            }
            var entry = buffer
            for _ in 0..<batch {
                let length = Int(entry.loadUnaligned(fromByteOffset: 0, as: UInt32.self))
                if length <= 0 { break }
                if let item = parse(entry: entry, length: length, directory: directory),
                   !item.isDirectory, item.kind == .image || item.kind == .raw {
                    found.append(item)
                    if found.count >= count { break }
                }
                entry += length
            }
        }
        guard !skippingHidden else { return found }
        return try filterHidden(found, directory: directory)
    }

    /// Second pass over the directory, asking only for `ATTR_CMN_FLAGS`.
    ///
    /// A separate call is the whole point: `FILEID` and `FLAGS` are each correct alone but the
    /// macOS SMB client returns both wrong when they share one `getattrlistbulk` request, which
    /// silently hid half the files on a network volume. Hidden entries are matched by name, and
    /// the pass is skipped entirely when nothing needs dropping.
    private static func filterHidden(_ items: [MediaItem], directory: URL) throws -> [MediaItem] {
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY, 0)
        guard fd >= 0 else { return items }
        defer { close(fd) }
        var attrs = makeFlagAttrList()
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 8)
        defer { buffer.deallocate() }
        var hidden = Set<String>()
        while true {
            let count = getattrlistbulk(fd, &attrs, buffer, bufferSize, 0)
            if count <= 0 { break }
            var entry = buffer
            for _ in 0..<count {
                let length = Int(entry.loadUnaligned(fromByteOffset: 0, as: UInt32.self))
                if length <= 0 { break }
                let cursor = entry + 4 + MemoryLayout<attribute_set_t>.size
                let returned = (entry + 4).loadUnaligned(as: attribute_set_t.self)
                var offset = 0
                var name: String?
                if returned.commonattr & attrgroup_t(ATTR_CMN_NAME) != 0 {
                    let reference = cursor.loadUnaligned(fromByteOffset: offset, as: attrreference_t.self)
                    let base = cursor + offset + Int(reference.attr_dataoffset)
                    name = String(cString: base.assumingMemoryBound(to: CChar.self))
                    offset += MemoryLayout<attrreference_t>.size
                }
                if returned.commonattr & attrgroup_t(ATTR_CMN_FLAGS) != 0, let name,
                   cursor.loadUnaligned(fromByteOffset: offset, as: UInt32.self) & UInt32(UF_HIDDEN) != 0 {
                    hidden.insert(name)
                }
                entry += length
            }
        }
        guard !hidden.isEmpty else { return items }
        return items.filter { !hidden.contains($0.name) }
    }

    /// Walks one raw entry: the 4-byte entry length, then an `attribute_set_t` with the returned
    /// bitmaps, then every requested attribute in request order, already naturally aligned.
    ///
    /// Two layout traps, both verified against `stat` on a real directory:
    /// * `MemoryLayout<attribute_set_t>.size` is 20 here (three 32-bit bitmaps plus four bytes of
    ///   tail padding), and the kernel writes that same 20-byte struct, so the attribute area
    ///   begins at `4 + 20`. The name reference is resolved from that origin.
    /// * No extra padding is inserted between attributes: `timespec` contributes 16 bytes and the
    ///   attribute after it starts immediately. Adding alignment of our own shifts every later
    ///   field by four bytes and silently corrupts size/mtime, so the walk stays byte-exact.
    private static func parse(entry: UnsafeMutableRawPointer, length: Int, directory: URL) -> MediaItem? {
        let cursor = entry + 4 + MemoryLayout<attribute_set_t>.size
        let returned = (entry + 4).loadUnaligned(as: attribute_set_t.self)
        let common = returned.commonattr
        var offset = 0
        func has(_ attribute: Int32) -> Bool { common & attrgroup_t(attribute) != 0 }

        var name: String?
        var objType: fsobj_type_t = 0
        var modified = Date(timeIntervalSince1970: 0)
        var created = Date(timeIntervalSince1970: 0)
        var size: Int64 = 0
        var isDirectory = false

        if has(ATTR_CMN_NAME) {
            let reference = cursor.loadUnaligned(fromByteOffset: offset, as: attrreference_t.self)
            let base = cursor + offset + Int(reference.attr_dataoffset)
            name = String(cString: base.assumingMemoryBound(to: CChar.self))
            offset += MemoryLayout<attrreference_t>.size
        }
        if has(ATTR_CMN_OBJTYPE) {
            objType = cursor.loadUnaligned(fromByteOffset: offset, as: fsobj_type_t.self)
            offset += MemoryLayout<fsobj_type_t>.size
        }
        if has(ATTR_CMN_OBJTAG) {
            // Four bytes on APFS and SMB; confirmed against stat in the enumeration tests.
            offset += Self.objTagSize
        }
        // Attributes are packed in bit order: creation time precedes modification time.
        // Swapping these went unnoticed when both fell in the same second, but broke
        // versioned cache hits and failed to notice later edits.
        // Use Foundation's reference epoch before adding nanos, matching FileManager exactly;
        // adding to the larger Unix timestamp first can differ by one floating-point ULP.
        if has(ATTR_CMN_CRTIME) {
            let seconds = cursor.loadUnaligned(fromByteOffset: offset, as: Int64.self)
            let nanos = cursor.loadUnaligned(fromByteOffset: offset + 8, as: Int64.self)
            created = Date(timeIntervalSinceReferenceDate: TimeInterval(seconds) - Date.timeIntervalBetween1970AndReferenceDate + TimeInterval(nanos) / 1_000_000_000)
            offset += 16
        }
        if has(ATTR_CMN_MODTIME) {
            let seconds = cursor.loadUnaligned(fromByteOffset: offset, as: Int64.self)
            let nanos = cursor.loadUnaligned(fromByteOffset: offset + 8, as: Int64.self)
            modified = Date(timeIntervalSinceReferenceDate: TimeInterval(seconds) - Date.timeIntervalBetween1970AndReferenceDate + TimeInterval(nanos) / 1_000_000_000)
            offset += 16
        }
        var fileID: UInt64 = 0
        if has(ATTR_CMN_FILEID) {
            fileID = cursor.loadUnaligned(fromByteOffset: offset, as: UInt64.self)
            offset += MemoryLayout<UInt64>.size
        }
        if returned.fileattr & attrgroup_t(ATTR_FILE_DATALENGTH) != 0 {
            size = cursor.loadUnaligned(fromByteOffset: offset, as: Int64.self)
            offset += MemoryLayout<Int64>.size
        }

        guard let name, !name.isEmpty, name != ".DS_Store" else { return nil }
        // Dotfiles are skipped here; the `UF_HIDDEN` bit is applied by the second pass, because
        // asking for it in this call would corrupt the values (see `makeAttrList`).
        if name.hasPrefix(".") { return nil }
        isDirectory = objType == UInt32(bitPattern: Int32(VDIR.rawValue))
        let kind = isDirectory ? MediaKind.other : MediaKind(extension: (name as NSString).pathExtension)
        return MediaItem(url: directory.appendingPathComponent(name), name: name, kind: kind,
            isDirectory: isDirectory, size: isDirectory ? 0 : size,
            modified: modified, created: created, fileID: fileID)
    }

    /// Used when the filesystem has no `getattrlistbulk` (some network mounts).
    private static func fallbackScan(_ directory: URL) throws -> [MediaItem] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey, .isHiddenKey, .fileResourceIdentifierKey]
        let entries = try FileManager.default.contentsOfDirectory(at: directory,
            includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
        return entries.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else { return nil }
            let isDirectory = values.isDirectory == true
            return MediaItem(url: url, name: url.lastPathComponent,
                kind: isDirectory ? .other : MediaKind(extension: url.pathExtension),
                isDirectory: isDirectory, size: Int64(values.fileSize ?? 0),
                modified: values.contentModificationDate ?? Date(timeIntervalSince1970: 0),
                created: values.creationDate ?? Date(timeIntervalSince1970: 0), fileID: 0)
        }
    }
}
