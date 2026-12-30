import Foundation

/// One tag exactly as EXIFTool reports it, for example `EXIF:Model` = `iPhone 6s Plus`.
public struct ExifTag {
    public let group: String
    public let name: String
    public let raw: String
    /// Dotted path including the group, the same key EXIFTool prints with `-G -s`.
    public var key: String { group.isEmpty ? name : "\(group):\(name)" }
}

public struct ExifMetadata {
    public let executable: String
    public let version: String?
    public let tags: [ExifTag]
    /// Command line used to produce `tags`, shown in the inspector header.
    public let invocation: String
}

/// Runs EXIFTool and parses its JSON output.
///
/// EXIFTool is a Perl script, so it is always started in its own process. Nothing here is
/// ever called from the drawing or key-handling path: the app asks for metadata on a
/// worker queue and gets the answer back on the main queue.
public enum ExifTool {
    /// Additional search paths for a Finder-launched app, whose PATH does not include Homebrew.
    private static let searchPaths = [
        "/opt/homebrew/bin/exiftool",
        "/usr/local/bin/exiftool",
        "/opt/local/bin/exiftool",
        "/usr/bin/exiftool",
        "/sw/bin/exiftool"
    ]

    /// EXIFTool needs its own directory on PATH; launching through `env` keeps Perl's
    /// shebang working when the app itself was started with a minimal environment.
    ///
    /// Internal rather than private so the tests can run the tool in exactly the environment the
    /// app builds, instead of a copy that could drift from it.
    static let environment: [String: String] = {
        var environment = ProcessInfo.processInfo.environment
        let directories = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        let existing = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        var merged = existing
        for directory in directories where !merged.contains(directory) { merged.append(directory) }
        environment["PATH"] = merged.joined(separator: ":")
        return environment
    }()

    /// Cached probe result: `""` means "not looked up yet or not installed".
    private static let probeLock = NSLock()
    private static var probedPath = ""
    private static var didProbe = false

    public static var isAvailable: Bool { locate() != nil }

    public static var locatedPath: String? { locate() }

    public static func locate() -> String? {
        probeLock.lock()
        defer { probeLock.unlock() }
        if didProbe { return probedPath.isEmpty ? nil : probedPath }
        let found = searchPaths.first { FileManager.default.isExecutableFile(atPath: $0) }
        probedPath = found ?? ""
        didProbe = true
        return found
    }

    /// `-G -s` gives the `GROUP:Tag` names EXIFTool users see on the command line,
    /// `-n` keeps numbers numeric and `-j` makes the result machine readable.
    static let arguments = ["-json", "-G", "-s", "-n", "-api", "largefilesupport=1"]

    public static func invocationText(for url: URL) -> String {
        let executable = locate() ?? "exiftool"
        return ([executable] + arguments + [url.libraryPath]).joined(separator: " ")
    }

    /// Blocking call. Never use it from the main thread.
    public static func extract(url: URL) throws -> ExifMetadata {
        try extract(url: url, timeout: 30, cancelled: { false })
    }

    static func extract(url: URL, timeout: TimeInterval, cancelled: () -> Bool) throws -> ExifMetadata {
        guard !cancelled() else { throw CancellationError() }
        guard MediaEnumerator.isRegularFile(url) else { throw CocoaError(.fileReadUnknown) }
        let invocation = invocationText(for: url)
        guard let executable = locate() else {
            throw ExifToolError.notInstalled
        }
        let result = try run(executable: executable, arguments: arguments + [url.path],
                             timeout: timeout, cancelled: cancelled)
        guard result.status == 0 else {
            let reason = String(decoding: result.errors, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw ExifToolError.failed(reason.isEmpty ? L("exiftool 退出码 %@", String(result.status)) : reason)
        }
        guard let root = try JSONSerialization.jsonObject(with: result.output) as? [[String: Any]],
              let dictionary = root.first, !root.isEmpty else {
            throw ExifToolError.unreadableOutput
        }
        guard dictionary.count <= 16_384 else { throw BoundedProcess.Failure.tooMuchOutput }
        return try metadata(from: dictionary, executable: executable, invocation: invocation, cancelled: cancelled)
    }

    private static func metadata(from dictionary: [String: Any], executable: String, invocation: String,
                                 cancelled: () -> Bool) throws -> ExifMetadata {
        var tags: [ExifTag] = []
        for (key, value) in dictionary where !(value is NSNull) {
            if tags.count.isMultiple(of: 128), cancelled() { throw CancellationError() }
            let pieces = key.split(separator: ":", maxSplits: 1).map(String.init)
            let group = pieces.count == 2 ? pieces[0] : ""
            let name = pieces.count == 2 ? pieces[1] : key
            tags.append(ExifTag(group: group, name: name, raw: text(value)))
        }
        tags.sort {
            $0.group == $1.group
                ? $0.name.localizedStandardCompare($1.name) == .orderedAscending
                : $0.group < $1.group
        }
        return ExifMetadata(executable: executable, version: version(in: dictionary), tags: tags, invocation: invocation)
    }

    /// Blocking call. The standard `exiftool -G -s` dump, as shown in a terminal.
    public static func rawDump(url: URL) throws -> String {
        try rawDump(url: url, timeout: 30, cancelled: { false })
    }

    static func rawDump(url: URL, timeout: TimeInterval, cancelled: () -> Bool) throws -> String {
        guard !cancelled() else { throw CancellationError() }
        guard MediaEnumerator.isRegularFile(url) else { throw CocoaError(.fileReadUnknown) }
        guard let executable = locate() else { throw ExifToolError.notInstalled }
        let result = try run(executable: executable,
            arguments: ["-G", "-s", "-api", "largefilesupport=1", url.path],
            timeout: timeout, cancelled: cancelled)
        guard result.status == 0 else {
            let reason = String(decoding: result.errors, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw ExifToolError.failed(reason.isEmpty ? L("exiftool 退出码 %@", String(result.status)) : reason)
        }
        return String(decoding: result.output, as: UTF8.self)
    }

    public static func describe(_ error: Error) -> String {
        switch error {
        case ExifToolError.notInstalled:
            return L("未安装 exiftool")
        case ExifToolError.failed(let reason):
            return reason.split(separator: "\n").first.map(String.init) ?? L("exiftool 读取失败")
        case ExifToolError.unreadableOutput:
            return L("exiftool 输出无法解析")
        default:
            return error.localizedDescription
        }
    }

    private static func version(in dictionary: [String: Any]) -> String? {
        for (key, value) in dictionary where key.hasSuffix(":ExifToolVersion") {
            return text(value)
        }
        return nil
    }

    private static func text(_ value: Any) -> String {
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue ? "true" : "false" }
            return number.stringValue
        }
        if let string = value as? String { return string }
        if let list = value as? [Any] { return list.map(text).joined(separator: ", ") }
        if let nested = value as? [String: Any] {
            return nested.sorted { $0.key < $1.key }.map { "\($0.key)=\(text($0.value))" }.joined(separator: ", ")
        }
        return String(describing: value)
    }

    private static func run(executable: String, arguments: [String], timeout: TimeInterval,
                            cancelled: () -> Bool) throws -> BoundedProcess.Result {
        try BoundedProcess.run(executable: URL(fileURLWithPath: executable, isDirectory: false),
            arguments: arguments, environment: environment, timeout: timeout, cancelled: cancelled)
    }

    /// Explicit folder inspection requests only this fixed set of tags. One
    /// failed item need not discard valid rows from the rest of the batch.
    public static func inspectionData(for files: [URL], cancelled: () -> Bool) throws -> Data {
        guard let tool = locate(), !files.isEmpty else { return Data() }
        let options = arguments + ["-Model", "-LensModel", "-LensID", "-Lens", "-DateTimeOriginal",
                       "-MakerNotes:ContentIdentifier", "-Error"]
        return try run(executable: tool, arguments: options + files.map(\.path),
                       timeout: 60, cancelled: cancelled).output
    }

    /// ExifTool can report an error for a single file in an otherwise useful
    /// batch. Resolve each successful row by path with the single-file parser.
    public static func inspectionMetadata(from data: Data,
                                          cancelled: () -> Bool) throws -> [String: PhotoMetadata] {
        guard let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [:] }
        var results = [String: PhotoMetadata]()
        for row in rows {
            guard let path = row["SourceFile"] as? String, row.count <= 16_384,
                  row["ExifTool:Error"] == nil, row["Error"] == nil else { continue }
            let parsed = try metadata(from: row, executable: "", invocation: "", cancelled: cancelled)
            results[path] = PhotoMetadata(exif: parsed, inspected: true)
        }
        return results
    }

    static func readPipes(output: FileHandle, error: FileHandle) throws -> (Data, Data) {
        try BoundedProcess.drain(output: output, error: error, limit: 8 * 1024 * 1024, checkpoint: {})
    }
}

public enum ExifToolError: Error {
    case notInstalled
    case failed(String)
    case unreadableOutput
}

/// Main-thread facade over `ExifTool`: caches a bounded number of results, collapses
/// rapid requests for the same photo, and delivers everything back on the main queue.
public final class MetadataStore {
    public typealias Completion = (Result<ExifMetadata, Error>) -> Void

    private struct Key: Hashable {
        let path: String
        let stamp: MediaVersion
    }

    public static let shared = MetadataStore()

    private let work: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "PhotoBrowser.metadata"
        queue.qualityOfService = .utility
        // There is one logical active request. A cancelled file stat can still
        // be waiting in the SMB client when the user picks a new file.
        queue.maxConcurrentOperationCount = 2
        return queue
    }()
    typealias Reader = (URL, TimeInterval, () -> Bool) throws -> ExifMetadata
    private let reader: Reader
    private let cacheLimit: Int
    private var cache: [Key: Result<ExifMetadata, Error>] = [:]
    private var order: [Key] = []
    private var inFlight: (url: URL, owner: UUID?, task: BlockOperation)?
    private var invalidateInFlight = false
    private struct Request {
        let path: String
        let url: URL
        let stamp: MediaVersion?
        let owner: UUID?
        var wantsRaw: Bool
        var completions: [Completion]
        var rawCompletions: [(Result<String, Error>) -> Void]

        func deliver(_ result: Result<ExifMetadata, Error>, dump: String?) {
            for callback in completions { callback(result) }
            guard !rawCompletions.isEmpty else { return }
            let raw = result.flatMap { _ -> Result<String, Error> in
                guard let dump else { return .failure(ExifToolError.unreadableOutput) }
                return .success(dump)
            }
            for callback in rawCompletions { callback(raw) }
        }
    }
    private var pending: [Request] = []
    private var rawCache: [Key: String] = [:]
    private var costs = [Key: Int]()

    public convenience init(cacheLimit: Int = 64) {
        self.init(cacheLimit: cacheLimit, reader: ExifTool.extract)
    }

    init(cacheLimit: Int = 64, reader: @escaping Reader) {
        self.cacheLimit = max(8, cacheLimit)
        self.reader = reader
    }

    deinit { work.cancelAllOperations() }

    public var isAvailable: Bool { ExifTool.isAvailable }

    /// Synchronously returns an already-known result; never touches the filesystem.
    public func cached(for url: URL, stamp: MediaVersion? = nil) -> Result<ExifMetadata, Error>? {
        precondition(Thread.isMainThread)
        guard let key = memoryKey(for: url, stamp: stamp) else { return nil }
        return cache[key]
    }

    public func isCached(_ url: URL) -> Bool { cached(for: url) != nil }

    /// Answers from cache when possible; otherwise extracts once on a worker queue
    /// and calls back on the main queue. Never stats the file on the main thread.
    @discardableResult
    public func request(for url: URL, stamp: MediaVersion? = nil, owner: UUID? = nil,
                        completion: Completion? = nil) -> Result<ExifMetadata, Error>? {
        precondition(Thread.isMainThread)
        if let key = memoryKey(for: url, stamp: stamp), let cached = cache[key] {
            touch(key)
            completion?(cached)
            return cached
        }
        enqueue(url: url, stamp: stamp, owner: owner, wantsRaw: false, completion: completion)
        return nil
    }

    /// Same as `request`, but also prepares the plain-text `exiftool -G -s` dump so that
    /// switching the inspector to raw output is instant.
    public func requestRaw(for url: URL, stamp: MediaVersion? = nil, owner: UUID? = nil,
                           completion: ((String) -> Void)? = nil) {
        requestRawResult(for: url, stamp: stamp, owner: owner) { result in
            completion?((try? result.get()) ?? "")
        }
    }

    public func requestRawResult(for url: URL, stamp: MediaVersion? = nil, owner: UUID? = nil,
                                 completion: @escaping (Result<String, Error>) -> Void) {
        precondition(Thread.isMainThread)
        if let key = memoryKey(for: url, stamp: stamp), let dump = rawCache[key] {
            completion(.success(dump))
            return
        }
        enqueue(url: url, stamp: stamp, owner: owner, wantsRaw: true, completion: nil, raw: completion)
    }

    /// Loads the neighbouring photos in the background so browsing stays ahead of EXIFTool.
    public func prefetch(_ urls: [URL]) {
        precondition(Thread.isMainThread)
        for url in urls.prefix(4) where !isCached(url) {
            enqueue(url: url, stamp: nil, owner: nil, wantsRaw: false, completion: nil)
        }
    }

    /// The inspector can retire its own stale work without cancelling a user's
    /// Copy EXIF command or a separate file information window.
    public func cancelPending(for owner: UUID) {
        precondition(Thread.isMainThread)
        pending.removeAll { $0.owner == owner }
        if let active = inFlight, active.owner == owner {
            active.task.cancel()
            inFlight = nil
            processQueue()
        }
    }

    public func invalidate(_ url: URL) {
        precondition(Thread.isMainThread)
        let path = url.browsingPath
        if inFlight?.url.browsingPath == path { invalidateInFlight = true }
        for key in order where key.path == path {
            cache.removeValue(forKey: key)
            rawCache.removeValue(forKey: key)
            costs.removeValue(forKey: key)
        }
        order.removeAll { $0.path == path }
    }

    public func clear() {
        precondition(Thread.isMainThread)
        invalidateInFlight = true
        releaseCachedValues()
    }

    /// Pressure should release retained metadata without swallowing a pending
    /// copy request or a visible inspector's completion.
    public func releaseCachedValues() {
        precondition(Thread.isMainThread)
        cache.removeAll()
        order.removeAll()
        rawCache.removeAll()
        costs.removeAll()
    }

    private func memoryKey(for url: URL, stamp: MediaVersion?) -> Key? {
        let path = url.browsingPath
        if let stamp {
            return Key(path: path, stamp: stamp)
        }
        return order.last { $0.path == path }
    }

    private func touch(_ key: Key) {
        if let position = order.firstIndex(of: key) { order.remove(at: position) }
        order.append(key)
    }

    private func enqueue(url: URL, stamp: MediaVersion?, owner: UUID?,
                         wantsRaw: Bool, completion: Completion?, raw: ((Result<String, Error>) -> Void)? = nil) {
        let path = url.browsingPath
        if let position = pending.firstIndex(where: {
            $0.owner == owner && $0.path == path && $0.stamp == stamp
        }) {
            if wantsRaw { pending[position].wantsRaw = true }
            if let completion { pending[position].completions.append(completion) }
            if let raw { pending[position].rawCompletions.append(raw) }
        } else {
            pending.append(Request(path: path, url: url, stamp: stamp, owner: owner, wantsRaw: wantsRaw,
                                   completions: completion.map { [$0] } ?? [], rawCompletions: raw.map { [$0] } ?? []))
        }
        processQueue()
    }

    private func processQueue() {
        while inFlight == nil, !pending.isEmpty {
            let next = pending.removeFirst()
            if let key = memoryKey(for: next.url, stamp: next.stamp),
               let hit = cache[key], (!next.wantsRaw || rawCache[key] != nil) {
                next.deliver(hit, dump: rawCache[key])
            } else {
                start(next)
            }
        }
    }

    private func start(_ next: Request) {
        let task = BlockOperation()
        invalidateInFlight = false
        inFlight = (next.url, next.owner, task)
        let url = next.url
        let timeout: TimeInterval = next.owner == nil ? 30 : 12
        let existing = memoryKey(for: url, stamp: next.stamp).flatMap { cache[$0] }
        task.addExecutionBlock { [weak self, weak task, reader] in
            guard let task, !task.isCancelled else { return }
            let resolved = next.stamp ?? ThumbnailCache.stamp(of: url)
            let key = Key(path: next.path, stamp: resolved)
            var dump: String?
            let result = Result<ExifMetadata, Error> {
                guard resolved.size >= 0 else { throw CocoaError(.fileReadUnknown) }
                func read(_ local: URL) throws -> ExifMetadata {
                    let metadata: ExifMetadata
                    if case .success(let cached) = existing, next.stamp != nil {
                        metadata = cached
                    } else {
                        metadata = try reader(local, timeout) { task.isCancelled }
                    }
                    guard !task.isCancelled else { throw CancellationError() }
                    if next.wantsRaw {
                        dump = try ExifTool.rawDump(url: local, timeout: timeout) { task.isCancelled }
                    }
                    return metadata
                }
                if url.isSSHLibrary {
                    return try SSHLibraryStore.shared.withOriginal(url, version: resolved, needed: { !task.isCancelled }) { local in
                        let metadata = try read(local)
                        let folder = local.deletingLastPathComponent().path
                        let remote = url.deletingLastPathComponent().libraryPath
                        func display(_ text: String) -> String { text.replacingOccurrences(of: folder, with: remote) }
                        // ExifTool obtains these from the temporary Mac file, not the NAS.
                        let localOnly: Set<String> = ["FileCreateDate", "FileAccessDate", "FileInodeChangeDate",
                                                      "FilePermissions", "FileAttributes", "ResourceForkSize"]
                        dump = dump.map { text in
                            display(text.components(separatedBy: "\n").filter { line in
                                guard line.hasPrefix("[File]") || line.hasPrefix("[System]") else { return true }
                                let fields = line.split(maxSplits: 2, whereSeparator: \.isWhitespace)
                                return fields.count < 2 || !localOnly.contains(String(fields[1]))
                            }.joined(separator: "\n"))
                        }
                        let tags = metadata.tags.compactMap { tag -> ExifTag? in
                            if (tag.group == "File" || tag.group == "System") && localOnly.contains(tag.name) { return nil }
                            return ExifTag(group: tag.group, name: tag.name, raw: display(tag.raw))
                        }
                        return ExifMetadata(executable: metadata.executable, version: metadata.version, tags: tags,
                                            invocation: display(metadata.invocation))
                    }
                }
                let metadata = try read(url)
                guard !task.isCancelled, resolved.matches(ThumbnailCache.stamp(of: url)) else {
                    throw ExifToolError.failed(L("读取期间文件已更改"))
                }
                return metadata
            }
            guard !task.isCancelled else { return }
            var cost = dump?.utf8.count ?? 0
            if case .success(let info) = result {
                for tag in info.tags {
                    cost += MemoryLayout<ExifTag>.stride + tag.group.utf8.count + tag.name.utf8.count + tag.raw.utf8.count
                }
            }
            DispatchQueue.main.async { [weak self, dump, cost] in
                guard let self, self.inFlight?.task === task, !task.isCancelled else { return }
                self.inFlight = nil
                if !self.invalidateInFlight, case .success = result {
                    self.store(result, dump: dump, cost: cost, for: key)
                }
                next.deliver(result, dump: dump)
                self.processQueue()
            }
        }
        work.addOperation(task)
    }

    private func store(_ result: Result<ExifMetadata, Error>, dump: String?, cost: Int, for key: Key) {
        cache[key] = result
        costs[key] = cost
        touch(key)
        if let dump { rawCache[key] = dump }
        while cache.count > cacheLimit || costs.values.reduce(0, +) > 24 * 1024 * 1024,
              let oldest = order.first, oldest != key {
            costs.removeValue(forKey: oldest)
            cache.removeValue(forKey: oldest)
            rawCache.removeValue(forKey: oldest)
            order.removeFirst()
        }
    }
}
