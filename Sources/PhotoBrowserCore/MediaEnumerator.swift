import Foundation

/// What a directory entry is, decided by extension only: never by opening the file.
public enum MediaKind: String, CaseIterable, Codable, Sendable {
    case image
    case raw
    case video
    case audio
    case other

    /// True when the containing item can be shown on the canvas.
    /// Extensions are matched case-insensitively, without touching the filesystem.
    private static let imageExtensions: Set<String> = [
        "jpg", "jpeg", "jpe", "jfif", "png", "heic", "heif", "gif", "bmp", "tif", "tiff", "webp", "avif", "avifs"
    ]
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

/// The attributes shared by thumbnail, poster and metadata caches. Keep the
/// existing key where a network listing cannot supply a stable file ID.
public struct MediaVersion: Hashable, Sendable {
    public let size: Int64
    public let modified: TimeInterval
    public let fileID: UInt64

    public init(size: Int64, modified: TimeInterval, fileID: UInt64 = 0) {
        self.size = size
        self.modified = modified
        self.fileID = fileID
    }

    var cacheKey: String {
        let base = "\(size)|\(modified.bitPattern)"
        return fileID == 0 ? base : base + "|id\(fileID)"
    }

    public func matches(_ current: MediaVersion) -> Bool {
        size == current.size && abs(modified - current.modified) < 0.000001 &&
            (fileID == 0 || fileID == current.fileID)
    }

    /// Check the pathname again after thumbnail decoding. The opened descriptor
    /// alone can still refer to an old file after a same-name replacement.
    /// lstat matches the directory entry (including a symlink) without asking
    /// the file server for all the extra attributes returned by FileManager.
    func matchesEntry(at url: URL) -> Bool {
        var info = stat()
        guard url.isFileURL, lstat(url.path, &info) == 0 else { return false }
        let type = info.st_mode & S_IFMT
        guard type == S_IFREG || type == S_IFLNK else { return false }
        let time = info.st_mtimespec
        let modified = Double(time.tv_sec) + Double(time.tv_nsec) / 1_000_000_000
        return matches(MediaVersion(size: info.st_size, modified: modified, fileID: info.st_ino))
    }
}

/// One directory entry, filled from a single bulk attribute call.
public struct MediaItem: Equatable, Codable, Sendable {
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
    public var version: MediaVersion { MediaVersion(size: size, modified: modifiedInterval, fileID: fileID) }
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
    /// 仅供后台读取路径使用。命名管道以 .jpg 结尾时，阻塞式打开会一直等写入端。
    public static func isRegularFile(_ url: URL) -> Bool {
        var info = stat()
        return url.isFileURL && stat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
    }

    private static func checkedKind(_ kind: MediaKind, url: URL, regular: Bool, link: Bool) -> MediaKind {
        // 普通条目不再 stat。仅媒体符号链接需要区分普通目标和特殊设备。
        if regular || (link && kind.isMedia && isRegularFile(url)) { return kind }
        return .other
    }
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

    /// Checks that a directory can still be opened before using its cached listing.
    public static func verifyReadableDirectory(_ directory: URL) throws {
        if directory.isSSHLibrary {
            _ = try SSHLibraryStore.shared.scan(directory, limit: 1)
            return
        }
        close(try openDirectory(directory))
    }

    private static func openDirectory(_ directory: URL, noFollow: Bool = false) throws -> Int32 {
        guard directory.isFileURL else { throw CocoaError(.fileReadInvalidFileName) }
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | (noFollow ? O_NOFOLLOW : 0), 0)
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
        if directory.isSSHLibrary {
            return try SSHLibraryStore.shared.scan(directory, needed: shouldContinue, onPartial: onPartial)
        }
        return try read(directory, volume: volume, firstBatchSize: firstBatchSize, shouldContinue: shouldContinue,
                 onPartial: onPartial, readBatch: systemRead)
    }

    /// 拼贴只取文件系统顺序的前几张静态图。默认跳过额外的隐藏位扫描，点文件始终排除。
    public static func sample(_ directory: URL, count: Int, volume: VolumeKind = .unknown,
                              skippingHidden: Bool = true,
                              shouldContinue: () -> Bool = { true }) throws -> [MediaItem] {
        guard count > 0 else { return [] }
        if directory.isSSHLibrary {
            return try SSHLibraryStore.shared.scan(directory, limit: min(32, count), sample: true, needed: shouldContinue)
        }
        return try read(directory, volume: volume, sampleLimit: count, skipFlags: skippingHidden,
                        shouldContinue: shouldContinue, readBatch: systemRead)
    }

    typealias BatchReader = (Int32, inout attrlist, UnsafeMutableRawPointer, Int) -> Int32

    private static func systemRead(_ fd: Int32, _ attrs: inout attrlist,
                                   _ buffer: UnsafeMutableRawPointer, _ capacity: Int) -> Int32 {
        getattrlistbulk(fd, &attrs, buffer, capacity, 0)
    }

    /// 清单和拼贴共用相同的错误、取消与边界检查。读取中断绝不能把半份清单写进缓存。
    static func read(_ directory: URL, volume: VolumeKind?, sampleLimit: Int? = nil,
                     skipFlags: Bool = false, firstBatchSize: Int = 96,
                     shouldContinue: () -> Bool = { true }, onPartial: (([MediaItem]) -> Void)? = nil,
                     readBatch: BatchReader) throws -> [MediaItem] {
        guard shouldContinue() else { throw CancellationError() }
        let resolved = volume ?? VolumeKind.of(directory)
        let attrs = makeAttrList(includeID: resolved == .local || resolved == .removable)
        var items = [MediaItem]()
        items.reserveCapacity(min(512, max(0, sampleLimit ?? 512)))
        var lastPartial = ProcessInfo.processInfo.systemUptime
        var lastCount = 0
        var first = true
        let supported = try batches(in: directory, attributes: attrs,
                                    capacity: sampleLimit == nil ? bufferSize : sampleBufferSize,
                                    shouldContinue: shouldContinue, readBatch: readBatch, afterBatch: {
            guard let onPartial, items.count >= firstBatchSize, shouldContinue() else { return }
            let now = ProcessInfo.processInfo.systemUptime
            // Sorting a partial directory can itself take a full time slice.
            // On slow shares, bound the total work spent sorting growing prefixes.
            guard now - lastPartial >= (first ? 0.035 : 0.25),
                  lastCount < 4096 || items.count >= lastCount + lastCount / 2 else { return }
            first = false
            lastCount = items.count
            onPartial(items)
            lastPartial = ProcessInfo.processInfo.systemUptime
        }) { record in
            guard let item = try record.item(in: directory, shouldContinue: shouldContinue) else { return true }
            if let limit = sampleLimit {
                guard item.kind == .image || item.kind == .raw else { return true }
                items.append(item)
                return items.count < limit
            }
            items.append(item)
            return true
        }
        guard shouldContinue() else { throw CancellationError() }
        guard supported else {
            return try fallbackScan(directory, sampleLimit: sampleLimit, shouldContinue: shouldContinue)
        }
        guard !skipFlags, resolved != .network, !items.isEmpty else { return items }

        // FILEID 和 FLAGS 在部分 SMB 上合并请求会导致两者都错。网络卷不额外重扫。
        var hidden = Set<String>()
        let flagsAvailable = try batches(in: directory, attributes: makeFlagAttrList(), capacity: bufferSize,
                                         shouldContinue: shouldContinue, readBatch: readBatch) { record in
            guard let name = try record.name(), record.has(ATTR_CMN_FLAGS) else { return true }
            if try record.take(UInt32.self) & UInt32(UF_HIDDEN) != 0 { hidden.insert(name) }
            return true
        }
        guard flagsAvailable else {
            return try fallbackScan(directory, sampleLimit: sampleLimit, shouldContinue: shouldContinue)
        }
        return hidden.isEmpty ? items : items.filter { !hidden.contains($0.name) }
    }

    /// false 仅表示文件系统不支持首个请求。已经开始枚举的目录在出错时不能当作正常 EOF。
    private static func batches(in directory: URL, attributes: attrlist, capacity: Int, noFollow: Bool = false,
                                shouldContinue: () -> Bool, readBatch: BatchReader,
                                afterBatch: () -> Void = {}, visit: (inout Record) throws -> Bool) throws -> Bool {
        guard shouldContinue() else { throw CancellationError() }
        let fd = try openDirectory(directory, noFollow: noFollow)
        defer { close(fd) }
        var attrs = attributes
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 8)
        defer { buffer.deallocate() }
        var started = false
        while true {
            guard shouldContinue() else { throw CancellationError() }
            let count = readBatch(fd, &attrs, buffer, capacity)
            if count == 0 { return true }
            if count < 0 {
                let code = errno
                if code == EINTR { continue }
                if !started && [ENOTSUP, EOPNOTSUPP, EINVAL, ENOSYS, ENOTTY].contains(code) { return false }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSFilePathErrorKey: directory.path])
            }
            // A blocked SMB call can outlive its panel. Drop that batch before parsing entries.
            guard shouldContinue() else { throw CancellationError() }
            started = true
            var offset = 0
            for _ in 0..<count {
                var entry = try Record(buffer + offset, available: capacity - offset)
                if try !visit(&entry) { return true }
                offset += entry.length
            }
            afterBatch()
        }
    }

    /// Attributes are packed in bit order without natural alignment. The name
    /// reference is relative to its own address, not the start of the record.
    private struct Record {
        let base: UnsafeRawPointer
        let length: Int
        let returned: attribute_set_t
        var cursor = 4 + MemoryLayout<attribute_set_t>.size

        init(_ base: UnsafeRawPointer, available: Int) throws {
            guard available >= 4 else { throw POSIXError(.EIO) }
            let length = Int(base.loadUnaligned(as: UInt32.self))
            guard length >= 4 + MemoryLayout<attribute_set_t>.size, length <= available else { throw POSIXError(.EIO) }
            self.base = base
            self.length = length
            returned = base.loadUnaligned(fromByteOffset: 4, as: attribute_set_t.self)
        }

        func has(_ attribute: Int32) -> Bool { returned.commonattr & attrgroup_t(attribute) != 0 }

        mutating func take<T>(_ type: T.Type) throws -> T {
            let size = MemoryLayout<T>.size
            guard size <= length - cursor else { throw POSIXError(.EIO) }
            defer { cursor += size }
            return base.loadUnaligned(fromByteOffset: cursor, as: type)
        }

        mutating func name(includingHidden: Bool = false) throws -> String? {
            guard has(ATTR_CMN_NAME) else { return nil }
            let start = cursor
            let ref = try take(attrreference_t.self)
            let offset = start + Int(ref.attr_dataoffset)
            let size = Int(ref.attr_length)
            guard offset >= cursor, size > 0, offset + size <= length,
                  base.load(fromByteOffset: offset + size - 1, as: UInt8.self) == 0 else { throw POSIXError(.EIO) }
            let bytes = UnsafeRawBufferPointer(start: base + offset, count: size - 1)
            if (!includingHidden && bytes.first == 46) || bytes.isEmpty { return nil }
            // Skip an unrepresentable filename. Lossy decoding could address
            // another file. Malformed record boundaries must still abort a scan.
            guard !bytes.contains(0), !bytes.contains(47) else { throw POSIXError(.EILSEQ) }
            guard let name = String(bytes: bytes, encoding: .utf8) else { return nil }
            return name == "." || name == ".." ? nil : name
        }

        mutating func date() throws -> Date {
            // Match FileManager's reference epoch arithmetic to the last fraction of a second.
            let time = try take(timespec.self)
            return Date(timeIntervalSinceReferenceDate: Double(time.tv_sec) - Date.timeIntervalBetween1970AndReferenceDate
                        + Double(time.tv_nsec) / 1_000_000_000)
        }

        mutating func item(in directory: URL, shouldContinue: () -> Bool) throws -> MediaItem? {
            guard let name = try name() else { return nil }
            let type = has(ATTR_CMN_OBJTYPE) ? try take(fsobj_type_t.self) : 0
            if has(ATTR_CMN_OBJTAG) { _ = try take(UInt32.self) }
            let created = has(ATTR_CMN_CRTIME) ? try date() : Date(timeIntervalSince1970: 0)
            let modified = has(ATTR_CMN_MODTIME) ? try date() : Date(timeIntervalSince1970: 0)
            let id = has(ATTR_CMN_FILEID) ? try take(UInt64.self) : 0
            let size = returned.fileattr & attrgroup_t(ATTR_FILE_DATALENGTH) != 0 ? try take(Int64.self) : 0
            let folder = type == UInt32(bitPattern: Int32(VDIR.rawValue))
            let url = directory.appendingPathComponent(name, isDirectory: folder)
            let candidate = folder ? MediaKind.other : MediaKind(extension: (name as NSString).pathExtension)
            if type == UInt32(VLNK.rawValue), !shouldContinue() { throw CancellationError() }
            let kind = MediaEnumerator.checkedKind(candidate, url: url, regular: type == 0 || type == UInt32(VREG.rawValue),
                                                   link: type == UInt32(VLNK.rawValue))
            return MediaItem(url: url, name: name, kind: kind,
                             isDirectory: folder, size: folder ? 0 : size, modified: modified, created: created, fileID: id)
        }
    }

    /// A non-bulk volume must obey the same still-only sampling and cancellation
    /// contract. Do not materialize an entire tree just to choose four pictures.
    private static func fallbackScan(_ directory: URL, sampleLimit: Int?,
                                     shouldContinue: () -> Bool) throws -> [MediaItem] {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey,
                                         .fileSizeKey, .contentModificationDateKey, .creationDateKey]
        var failure: Error?
        guard let entries = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants], errorHandler: { _, error in
                failure = error
                return false
            }) else { throw CocoaError(.fileReadUnknown) }
        var items = [MediaItem]()
        while shouldContinue() {
            guard let url = entries.nextObject() as? URL else {
                if let failure { throw failure }
                return items
            }
            let candidate = MediaKind(extension: url.pathExtension)
            if sampleLimit != nil && candidate != .image && candidate != .raw { continue }
            let values = try url.resourceValues(forKeys: keys)
            let folder = values.isDirectory == true
            let link = values.isSymbolicLink == true
            let kind = Self.checkedKind(candidate, url: url, regular: !folder && !link && values.isRegularFile != false,
                                        link: link)
            if sampleLimit != nil && (folder || kind == .other) { continue }
            let name = url.lastPathComponent
            items.append(MediaItem(url: directory.appendingPathComponent(name, isDirectory: folder), name: name,
                kind: folder ? .other : kind, isDirectory: folder, size: folder ? 0 : Int64(values.fileSize ?? 0),
                modified: values.contentModificationDate ?? Date(timeIntervalSince1970: 0),
                created: values.creationDate ?? Date(timeIntervalSince1970: 0), fileID: 0))
            if items.count == sampleLimit { return items }
        }
        throw CancellationError()
    }
}

extension MediaEnumerator {
    enum SizeEntry {
        case file(Int64)
        case folder(String)
        case unreadable
    }

    /// 简介只取名称、类型、长度和挂载边界。不生成媒体清单，不读文件内容，也不按照片墙的隐藏规则过滤。
    static func sizeEntries(in directory: URL, shouldContinue: () -> Bool,
                            readBatch: BatchReader = systemRead, visit: (SizeEntry) throws -> Void) throws {
        var attrs = attrlist()
        attrs.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        attrs.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS) | attrgroup_t(ATTR_CMN_ERROR)
            | attrgroup_t(ATTR_CMN_NAME) | attrgroup_t(ATTR_CMN_OBJTYPE)
        attrs.dirattr = attrgroup_t(ATTR_DIR_MOUNTSTATUS)
        attrs.fileattr = attrgroup_t(ATTR_FILE_DATALENGTH)
        let supported = try batches(in: directory, attributes: attrs, capacity: 64 * 1024, noFollow: true,
                                    shouldContinue: shouldContinue, readBatch: readBatch) { record in
            // ATTR_CMN_ERROR 紧跟在返回位图后，不能按掩码数值的顺序解析。
            if record.has(ATTR_CMN_ERROR) {
                let code = try record.take(Int32.self)
                if code != 0 {
                    if !FolderSize.canSkip(code) { throw POSIXError(.init(rawValue: code) ?? .EIO) }
                    try visit(.unreadable)
                    return true
                }
            }
            guard let name = try record.name(includingHidden: true), record.has(ATTR_CMN_OBJTYPE) else {
                try visit(.unreadable)
                return true
            }
            let type = try record.take(fsobj_type_t.self)
            if type == UInt32(VDIR.rawValue) {
                if record.returned.dirattr & attrgroup_t(ATTR_DIR_MOUNTSTATUS) != 0 {
                    let status = try record.take(UInt32.self)
                    if status & UInt32(DIR_MNTSTATUS_MNTPOINT | DIR_MNTSTATUS_TRIGGER) != 0 { return true }
                }
                try visit(.folder(name))
            } else if type == UInt32(VREG.rawValue) {
                if record.returned.fileattr & attrgroup_t(ATTR_FILE_DATALENGTH) != 0 {
                    try visit(.file(record.take(Int64.self)))
                } else {
                    try visit(.unreadable)
                }
            }
            return true
        }
        if !supported {
            try fallbackSizes(in: directory, shouldContinue: shouldContinue, visit: visit)
        }
    }

    /// 仅在首批属性请求不受支持时使用。单层枚举，不跟随链接，逐次系统调用前检查取消。
    private static func fallbackSizes(in directory: URL, shouldContinue: () -> Bool,
                                      visit: (SizeEntry) throws -> Void) throws {
        guard shouldContinue() else { throw CancellationError() }
        let fd = try openDirectory(directory, noFollow: true)
        guard let stream = fdopendir(fd) else {
            let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            close(fd)
            throw error
        }
        defer { closedir(stream) }
        guard shouldContinue() else { throw CancellationError() }
        var parent = stat()
        guard fstat(fd, &parent) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        while shouldContinue() {
            errno = 0
            guard let entry = readdir(stream) else {
                if errno != 0 { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
                return
            }
            let name = withUnsafeBytes(of: entry.pointee.d_name) {
                String(bytes: $0.prefix(Int(entry.pointee.d_namlen)), encoding: .utf8)
            }
            guard let name else { try visit(.unreadable); continue }
            if name == "." || name == ".." { continue }
            guard shouldContinue() else { throw CancellationError() }
            var child = stat()
            if fstatat(fd, name, &child, AT_SYMLINK_NOFOLLOW) != 0 {
                let code = errno
                if !FolderSize.canSkip(code) { throw POSIXError(.init(rawValue: code) ?? .EIO) }
                try visit(.unreadable)
            } else if child.st_mode & S_IFMT == S_IFDIR && child.st_dev == parent.st_dev {
                try visit(.folder(name))
            } else if child.st_mode & S_IFMT == S_IFREG {
                try visit(.file(child.st_size))
            }
        }
        throw CancellationError()
    }
}
