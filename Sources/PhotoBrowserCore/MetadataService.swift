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
        return ([executable] + arguments + [url.path]).joined(separator: " ")
    }

    /// Blocking call. Never use it from the main thread.
    public static func extract(url: URL) throws -> ExifMetadata {
        guard MediaEnumerator.isRegularFile(url) else { throw CocoaError(.fileReadUnknown) }
        let invocation = invocationText(for: url)
        guard let executable = locate() else {
            throw ExifToolError.notInstalled
        }
        let result = try run(executable: executable, arguments: arguments + [url.path])
        guard result.status == 0 else {
            let reason = result.error.trimmingCharacters(in: .whitespacesAndNewlines)
            throw ExifToolError.failed(reason.isEmpty ? L("exiftool 退出码 %@", String(result.status)) : reason)
        }
        guard let root = try JSONSerialization.jsonObject(with: result.output) as? [[String: Any]],
              let dictionary = root.first, !root.isEmpty else {
            throw ExifToolError.unreadableOutput
        }
        var tags: [ExifTag] = []
        for (key, value) in dictionary {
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
        guard MediaEnumerator.isRegularFile(url) else { throw CocoaError(.fileReadUnknown) }
        guard let executable = locate() else { throw ExifToolError.notInstalled }
        let result = try run(executable: executable,
            arguments: ["-G", "-s", "-api", "largefilesupport=1", url.path])
        guard result.status == 0 else {
            let reason = result.error.trimmingCharacters(in: .whitespacesAndNewlines)
            throw ExifToolError.failed(reason.isEmpty ? L("exiftool 退出码 %@", String(result.status)) : reason)
        }
        return result.text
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

    private struct ProcessResult {
        let output: Data
        let error: String
        let text: String
        let status: Int32
    }

    private static func run(executable: String, arguments: [String]) throws -> ProcessResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        do {
            try process.run()
        } catch {
            throw ExifToolError.failed(L("无法启动 exiftool：%@", error.localizedDescription))
        }
        let (output, errorData) = try readPipes(output: out.fileHandleForReading, error: err.fileHandleForReading)
        process.waitUntilExit()
        return ProcessResult(output: output,
            error: String(decoding: errorData, as: UTF8.self),
            text: String(decoding: output, as: UTF8.self),
            status: process.terminationStatus)
    }

    /// A corrupt file can generate enough warnings to fill stderr before
    /// ExifTool closes stdout. Drain both channels concurrently through EOF.
    static func readPipes(output: FileHandle, error: FileHandle) throws -> (Data, Data) {
        final class ErrorStream {
            var bytes: Result<Data, Error>?
        }
        let stream = ErrorStream()
        let done = DispatchGroup()
        DispatchQueue.global(qos: .userInitiated).async(group: done) {
            stream.bytes = Result { try error.readToEnd() ?? Data() }
        }
        let result = Result { try output.readToEnd() ?? Data() }
        done.wait()
        guard let errors = stream.bytes else { throw ExifToolError.unreadableOutput }
        return try (result.get(), errors.get())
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

    private let work = DispatchQueue(label: "PhotoBrowser.metadata", qos: .utility)
    private let cacheLimit: Int
    private var cache: [Key: Result<ExifMetadata, Error>] = [:]
    private var order: [Key] = []
    private var inFlight: URL?
    private var invalidateInFlight = false
    private struct Request {
        let url: URL
        let stamp: MediaVersion?
        let owner: UUID?
        var wantsRaw: Bool
        var completions: [Completion]

        func deliver(_ result: Result<ExifMetadata, Error>) {
            for callback in completions { callback(result) }
        }
    }
    private var pending: [Request] = []
    private var rawCache: [Key: String] = [:]

    public init(cacheLimit: Int = 64) {
        self.cacheLimit = max(8, cacheLimit)
    }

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
        precondition(Thread.isMainThread)
        if let key = memoryKey(for: url, stamp: stamp), let dump = rawCache[key] {
            completion?(dump)
            return
        }
        enqueue(url: url, stamp: stamp, owner: owner, wantsRaw: true) { [weak self] _ in
            guard let self else { return }
            let dump = self.memoryKey(for: url, stamp: stamp).flatMap { self.rawCache[$0] } ?? ""
            completion?(dump)
        }
    }

    /// Loads the neighbouring photos in the background so browsing stays ahead of EXIFTool.
    public func prefetch(_ urls: [URL]) {
        precondition(Thread.isMainThread)
        for url in urls where !isCached(url) {
            enqueue(url: url, stamp: nil, owner: nil, wantsRaw: false, completion: nil)
        }
    }

    /// The inspector can retire its own stale work without cancelling a user's
    /// Copy EXIF command or a separate file information window.
    public func cancelPending(for owner: UUID) {
        precondition(Thread.isMainThread)
        pending.removeAll { $0.owner == owner }
    }

    public func invalidate(_ url: URL) {
        precondition(Thread.isMainThread)
        let path = url.standardizedFileURL.path
        if inFlight?.standardizedFileURL.path == path { invalidateInFlight = true }
        for key in order where key.path == path {
            cache.removeValue(forKey: key)
            rawCache.removeValue(forKey: key)
        }
        order.removeAll { $0.path == path }
    }

    public func clear() {
        precondition(Thread.isMainThread)
        invalidateInFlight = true
        cache.removeAll()
        order.removeAll()
        rawCache.removeAll()
    }

    private func memoryKey(for url: URL, stamp: MediaVersion?) -> Key? {
        let path = url.standardizedFileURL.path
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
                         wantsRaw: Bool, completion: Completion?) {
        let normalized = url.standardizedFileURL
        if let position = pending.firstIndex(where: {
            $0.owner == owner && $0.url.standardizedFileURL == normalized && $0.stamp == stamp
        }) {
            if wantsRaw { pending[position].wantsRaw = true }
            if let completion { pending[position].completions.append(completion) }
        } else {
            pending.append(Request(url: url, stamp: stamp, owner: owner, wantsRaw: wantsRaw,
                                   completions: completion.map { [$0] } ?? []))
        }
        processQueue()
    }

    private func processQueue() {
        while inFlight == nil, !pending.isEmpty {
            let next = pending.removeFirst()
            if let key = memoryKey(for: next.url, stamp: next.stamp),
               let hit = cache[key], (!next.wantsRaw || rawCache[key] != nil) {
                next.deliver(hit)
            } else {
                start(next)
            }
        }
    }

    private func start(_ next: Request) {
        invalidateInFlight = false
        inFlight = next.url
        let url = next.url
        let providedStamp = next.stamp
        let wantsRaw = next.wantsRaw
        work.async { [weak self] in
            let resolved = providedStamp ?? ThumbnailCache.stamp(of: url)
            guard resolved.size >= 0 else {
                let error = ExifToolError.failed(L("无法读取文件信息（文件可能已移动或网络已断开）"))
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.inFlight = nil
                    next.deliver(.failure(error))
                    self.processQueue()
                }
                return
            }
            let key = Key(path: url.standardizedFileURL.path, stamp: resolved)
            let result: Result<ExifMetadata, Error>
            do {
                result = .success(try ExifTool.extract(url: url))
            } catch {
                result = .failure(error)
            }
            let dump = wantsRaw ? (try? ExifTool.rawDump(url: url)) : nil
            DispatchQueue.main.async {
                guard let self else { return }
                if !self.invalidateInFlight { self.store(result, dump: dump, for: key) }
                self.inFlight = nil
                next.deliver(result)
                self.processQueue()
            }
        }
    }

    private func store(_ result: Result<ExifMetadata, Error>, dump: String?, for key: Key) {
        cache[key] = result
        touch(key)
        if let dump { rawCache[key] = dump }
        while cache.count > cacheLimit, let oldest = order.first {
            cache.removeValue(forKey: oldest)
            rawCache.removeValue(forKey: oldest)
            order.removeFirst()
        }
    }
}
