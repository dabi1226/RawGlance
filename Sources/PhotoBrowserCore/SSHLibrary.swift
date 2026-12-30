import Foundation

/// The UUID is local and names the cache namespace. A server name is never
/// taken from a URL supplied by another app, a cached file or a directory entry.
public struct SSHLibrary: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let name: String
    public let host: String
    public let root: String
    // Missing on all pre-organizer installations. A new endpoint never
    // inherits a grant, even when reusing a friendly library name.
    private(set) var grant: SSHWriteGrant?
    public var allowsOrganizing: Bool { grant != nil }

    public init(name: String, host: String, root: String, replacing old: SSHLibrary? = nil) throws {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title.count <= 80, !title.contains("/"),
              title.rangeOfCharacter(from: .controlCharacters) == nil else { throw SSHLibraryError.name }
        guard Self.validHost(host) else { throw SSHLibraryError.host }
        guard let root = Self.normalizedRoot(root) else { throw SSHLibraryError.remotePath }
        self.name = title
        self.host = host
        self.root = root
        if let old, old.host == host, old.root.utf8.elementsEqual(root.utf8) {
            id = old.id
            grant = old.grant
        } else {
            id = UUID()
            grant = nil
        }
    }

    fileprivate func authorized(for folder: SSHFolderID?) -> Self {
        var copy = self
        copy.grant = folder.map { SSHWriteGrant(id: UUID(), root: $0) }
        return copy
    }

    public var url: URL { URL(string: "rawglance-ssh://\(id.uuidString.lowercased())/")! }

    /// A hostname or SSH config alias, optionally qualified by a login.
    /// Never accept a command, SSH options, a password or a URL here.
    static func validHost(_ name: String) -> Bool {
        let fields = name.split(separator: "@", omittingEmptySubsequences: false)
        return name.utf8.count <= 255 && fields.count <= 2 && fields.allSatisfy { field in
            guard let first = field.utf8.first, first != 45, first != 46 else { return false }
            return field.utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) ||
                $0 == 45 || $0 == 46 || $0 == 95
            }
        }
    }

    static func normalizedRoot(_ input: String) -> String? {
        guard input.hasPrefix("/") else { return nil }
        var root = input
        while root.hasSuffix("/") { root.removeLast() }
        guard !root.isEmpty, validComponents(String(root.dropFirst()), allowHidden: true) else { return nil }
        return root
    }

    /// The empty relative path identifies the configured library root.
    static func validRelativePath(_ path: String) -> Bool {
        path.isEmpty || validComponents(path, allowHidden: false)
    }

    private static func validComponents(_ path: String, allowHidden: Bool) -> Bool {
        guard path.utf8.count <= 4096, !path.utf8.contains(where: { $0 < 32 || $0 == 127 }) else { return false }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        return !parts.isEmpty && parts.count <= 256 && parts.allSatisfy {
            !$0.isEmpty && $0 != "." && $0 != ".." && (allowHidden || !$0.hasPrefix("."))
        }
    }

    public func displayPath(for item: URL) -> String {
        let suffix = item.sshRelativePath ?? ""
        return "ssh://" + host + root + (suffix.isEmpty ? "" : "/" + suffix)
    }

    /// Only navigate within this library. In particular, "/" is the library
    /// root, and a relative ".." can never select a directory on the Mac.
    public func resolve(_ input: String, from directory: URL) -> URL? {
        guard directory.sshLibraryID == id, let current = directory.sshRelativePath else { return nil }
        let absolute = displayPath(for: url)
        var pieces = current.split(separator: "/").map(String.init)
        var path = input
        if path == absolute || path.hasPrefix(absolute + "/") {
            path = String(path.dropFirst(absolute.count))
            pieces = []
        } else if path == root || path.hasPrefix(root + "/") {
            path = String(path.dropFirst(root.count))
            pieces = []
        } else if path.contains("://") || path.hasPrefix("~") {
            return nil
        } else if path.hasPrefix("/") {
            pieces = []
        }
        for part in path.split(separator: "/") {
            switch part {
            case ".": continue
            case "..":
                guard !pieces.isEmpty else { return nil }
                pieces.removeLast()
            default: pieces.append(String(part))
            }
        }
        let relative = pieces.joined(separator: "/")
        guard Self.validRelativePath(relative) else { return nil }
        return pieces.reduce(url) { $0.appendingPathComponent($1, isDirectory: true) }
    }
}

public extension URL {
    /// All rawglance-ssh URLs, including malformed ones, must fail closed at
    /// local file entry points. Paths are relative to the configured root.
    var isSSHLibrary: Bool { scheme == "rawglance-ssh" }
    var sshLibraryID: UUID? {
        guard isSSHLibrary, let host, user == nil, password == nil, port == nil,
              query == nil, fragment == nil else { return nil }
        return UUID(uuidString: host)
    }

    var sshRelativePath: String? {
        guard sshLibraryID != nil, let parts = URLComponents(url: self, resolvingAgainstBaseURL: false),
              !parts.percentEncodedPath.lowercased().contains("%2f") else { return nil }
        var relative = path
        guard relative.hasPrefix("/") else { return nil }
        relative.removeFirst()
        if relative.hasSuffix("/") { relative.removeLast() }
        return SSHLibrary.validRelativePath(relative) ? relative : nil
    }

    var libraryPath: String {
        guard isSSHLibrary else { return path }
        return SSHLibraryStore.shared.displayPath(for: self)
    }

    var browserFolderName: String {
        if isSSHLibrary, sshRelativePath == "" { return SSHLibraryStore.shared.library(for: self)?.name ?? L("远程图库") }
        return lastPathComponent
    }

    static func directoryForCacheKey(_ path: String) -> URL {
        if path.hasPrefix("rawglance-ssh://"), let url = URL(string: path + "/"), url.sshRelativePath != nil { return url }
        return URL(filePath: path, directoryHint: .isDirectory)
    }
}

public enum SSHLibraryError: LocalizedError, Equatable {
    case name, duplicate, removed, readOnly, originalTooLarge, changed
    case host, remotePath, connection, helper, unavailable, timeout, protocolFailure

    public var errorDescription: String? {
        switch self {
        case .host: return L("请输入 SSH 主机别名或用户名@主机，端口请在 SSH 配置中设置。")
        case .remotePath: return L("请输入 NAS 上的完整文件夹路径，例如 /volume1/Photos。")
        case .connection: return L("SSH 连接失败，请先在终端确认主机身份并配置免密登录。")
        case .helper: return L("NAS 无法启动只读助手。请确认通过 SSH 可以运行 Python 3.8 或更新版本的 python3 命令。")
        case .unavailable: return L("无法读取 NAS 上的文件，请检查远程路径和读取权限。")
        case .timeout: return L("SSH 响应超时，请检查连接后重试。")
        case .protocolFailure: return L("无法识别 NAS 返回的图库数据。")
        case .name: return L("请输入不含斜杠的图库名称，最多 80 个字符。")
        case .duplicate: return L("已有同名图库或相同的 SSH 目录。")
        case .removed: return L("SSH 图库不可用，请检查实验室设置。")
        case .readOnly: return L("SSH 图库为只读模式")
        case .originalTooLarge: return L("原件超过 SSH 单次读取上限（512 MiB）")
        case .changed: return L("远程目录或文件已更改，请重新读取。")
        }
    }

    public static func isConnectionFailure(_ error: Error) -> Bool {
        guard let failure = error as? Self else { return false }
        return failure == .connection || failure == .timeout || failure == .protocolFailure
    }
}

/// A new registration (including a changed endpoint) never inherits another
/// library's channel, thumbnail keys, listing snapshots or navigation history.
public final class SSHLibraryStore: @unchecked Sendable {
    public static let shared = SSHLibraryStore()
    public static let changed = Notification.Name("RawGlance.SSHLibrariesChanged")
    private static let key = "SSH.Libraries.V1"
    private struct Preferences: Codable {
        var enabled = false
        var libraries = [SSHLibrary]()
    }
    private let lock = NSLock()
    let originals = SSHOriginalPool()
    private let defaults: UserDefaults
    private var preferences: Preferences
    private var connections = [UUID: SSHLibraryConnection]()
    private var folders = [URL: SSHFolderID]()
    typealias OrganizerFactory = (SSHLibrary, () -> Bool) throws -> SSHOrganizerChannel
    private let organizerFactory: OrganizerFactory
    #if DEBUG
    private var testOrganizers = [UUID: OrganizerFactory]()
    #endif
    typealias Factory = (SSHLibrary, () -> Bool) throws -> SSHLibraryChannel
    private let factory: Factory

    init(defaults: UserDefaults = BrowserStorage.defaults,
         organizerFactory: @escaping OrganizerFactory = SSHProcessChannel.organizer,
         factory: @escaping Factory = { try SSHProcessChannel.connect(host: $0.host, root: $0.root, needed: $1) }) {
        self.defaults = defaults
        self.organizerFactory = organizerFactory
        self.factory = factory
        if let data = defaults.data(forKey: Self.key),
           let saved = try? JSONDecoder().decode(Preferences.self, from: data),
           Set(saved.libraries.map(\.id)).count == saved.libraries.count,
           saved.libraries.allSatisfy({ (try? SSHLibrary(name: $0.name, host: $0.host, root: $0.root, replacing: $0)) == $0 }) {
            preferences = saved
        } else { preferences = Preferences() }
    }

    public var enabled: Bool { lock.withLock { preferences.enabled } }
    public var libraries: [SSHLibrary] { lock.withLock { preferences.libraries } }

    public func library(for url: URL) -> SSHLibrary? {
        guard let id = url.sshLibraryID else { return nil }
        return lock.withLock { preferences.enabled ? preferences.libraries.first { $0.id == id } : nil }
    }

    /// The cache manager can identify a saved library even while its switch
    /// is off. Looking up a label has no effect on connection permissions.
    fileprivate func displayPath(for url: URL) -> String {
        guard let id = url.sshLibraryID else { return url.absoluteString }
        let saved = lock.withLock { preferences.libraries.first { $0.id == id } }
        return saved?.displayPath(for: url) ?? url.absoluteString
    }

    @MainActor private func modify(_ action: (inout Preferences) throws -> Void) rethrows {
        let (snapshot, obsolete) = try lock.withLock { () -> (Preferences, [SSHLibraryConnection]) in
            let previous = preferences
            try action(&preferences)
            if !preferences.enabled || previous.libraries != preferences.libraries {
                let valid = Set(preferences.enabled ? preferences.libraries.filter {
                    previous.libraries.contains($0) && $0.allowsOrganizing
                }.map(\.id) : [])
                folders = folders.filter { url, _ in url.sshLibraryID.map(valid.contains) == true }
            }
            #if DEBUG
            let saved = Set(preferences.libraries.map(\.id))
            testOrganizers = testOrganizers.filter { saved.contains($0.key) }
            #endif
            let keep = Set(preferences.enabled ? preferences.libraries.map(\.id) : [])
            let removed = connections.keys.filter { !keep.contains($0) }.compactMap { connections.removeValue(forKey: $0) }
            return (preferences, removed)
        }
        for item in obsolete { item.stop() }
        defaults.set(try? JSONEncoder().encode(snapshot), forKey: Self.key)
        NotificationCenter.default.post(name: Self.changed, object: self)
    }

    @MainActor public func setEnabled(_ enabled: Bool) { modify { $0.enabled = enabled } }

    @MainActor public func save(_ library: SSHLibrary, replacing previous: SSHLibrary?) throws {
        try modify { prefs in
            guard prefs.enabled else { throw SSHLibraryError.removed }
            guard try SSHLibrary(name: library.name, host: library.host, root: library.root, replacing: library) == library else {
                throw SSHLibraryError.name
            }
            guard !prefs.libraries.contains(where: {
                $0.id != previous?.id && ($0.id == library.id || $0.name.caseInsensitiveCompare(library.name) == .orderedSame ||
                    ($0.host == library.host && $0.root == library.root))
            }) else { throw SSHLibraryError.duplicate }
            if let previous {
                guard let index = prefs.libraries.firstIndex(of: previous),
                      previous.id != library.id ||
                        (previous.host == library.host && previous.root.utf8.elementsEqual(library.root.utf8)) else {
                    throw SSHLibraryError.removed
                }
                prefs.libraries[index] = library
            } else {
                prefs.libraries.append(library)
            }
        }
    }

    @MainActor public func remove(_ library: SSHLibrary) {
        modify { $0.libraries.removeAll { $0.id == library.id } }
    }

    public func disconnect() {
        let old = lock.withLock { () -> [SSHLibraryConnection] in
            defer { connections.removeAll() }
            return Array(connections.values)
        }
        for item in old { item.stop() }
    }

    @discardableResult
    public func verify(_ library: SSHLibrary, allowOrganizing: Bool = false, needed: () -> Bool) throws -> SSHLibrary {
        let channel = try factory(library, needed)
        defer { channel.stop() }
        let listing = try channel.list("", limit: 1, sample: false, needed: needed) { _ in }
        guard allowOrganizing else { return library.authorized(for: nil) }
        guard let root = listing.folder, root.ino != 0 else { throw SSHLibraryError.protocolFailure }
        return library.authorized(for: root)
    }

    @MainActor public func makeReadOnly(_ library: SSHLibrary) throws {
        try save(library.authorized(for: nil), replacing: library)
    }

    func rememberFolder(_ url: URL, identity: SSHFolderID) {
        guard let id = url.sshLibraryID else { return }
        lock.withLock {
            guard preferences.enabled, preferences.libraries.contains(where: { $0.id == id && $0.allowsOrganizing }) else { return }
            if folders.count >= 4096 { folders.removeAll() }
            folders[url.browsingDirectoryURL] = identity
        }
    }

    func folderID(_ url: URL) -> SSHFolderID? {
        lock.withLock { folders[url.browsingDirectoryURL] }
    }

    public func needsLiveFolder(_ url: URL) -> Bool {
        url.isSSHLibrary && library(for: url)?.allowsOrganizing == true && folderID(url) == nil
    }

    func organizer(_ library: SSHLibrary, needed: () -> Bool) throws -> SSHOrganizerChannel {
        #if DEBUG
        if let test = lock.withLock({ testOrganizers[library.id] }) { return try test(library, needed) }
        #endif
        return try organizerFactory(library, needed)
    }

    #if DEBUG
    func setOrganizerForTesting(_ library: SSHLibrary, factory: @escaping OrganizerFactory) {
        precondition(BrowserStorage.isTesting)
        lock.withLock { testOrganizers[library.id] = factory }
    }

    // Exercise the real UI and both pipelines with an isolated helper. No
    // change to the factory for any other library or to release builds.
    func setConnectionForTesting(_ library: SSHLibrary, factory: @escaping Factory) {
        precondition(BrowserStorage.isTesting)
        let replacement = SSHLibraryConnection(library: library, factory: factory)
        let old = lock.withLock { connections.updateValue(replacement, forKey: library.id) }
        old?.stop()
    }
    #endif

    func connection(for url: URL) throws -> SSHLibraryConnection {
        guard let id = url.sshLibraryID, url.sshRelativePath != nil else { throw SSHLibraryError.removed }
        return try lock.withLock {
            guard preferences.enabled, let library = preferences.libraries.first(where: { $0.id == id }) else {
                throw SSHLibraryError.removed
            }
            if let existing = connections[id] { return existing }
            let client = SSHLibraryConnection(library: library, factory: factory)
            connections[id] = client
            return client
        }
    }
}

/// Opening an independent library must work with no mounted file system.
/// Login happens off the main thread, once per active library.
final class SSHLibraryConnection: @unchecked Sendable {
    private final class Flight {
        let ready = DispatchGroup()
        var channel: SSHLibraryChannel?
        var failure: Error?
        var lastUse = ProcessInfo.processInfo.systemUptime
        var readers = 0
        init() { ready.enter() }
    }

    private let factory: SSHLibraryStore.Factory
    private let library: SSHLibrary
    private let lock = NSLock()
    private var current: Flight?
    private var stopped = false
    private var retryAfter = 0.0
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    init(library: SSHLibrary, factory: @escaping SSHLibraryStore.Factory) {
        self.library = library
        self.factory = factory
    }

    deinit { stop() }

    var isStopped: Bool { lock.withLock { stopped } }

    func stop() {
        let old = lock.withLock { () -> SSHLibraryChannel? in
            stopped = true
            defer { current = nil }
            return current?.channel
        }
        old?.stop()
    }

    private func scheduleExpiry(_ state: Flight) {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 60) { [weak self, weak state] in
            guard let self, let state else { return }
            let expired = self.lock.withLock { () -> Bool? in
                guard self.current === state else { return nil }
                guard state.readers == 0, self.now - state.lastUse >= 60 else { return false }
                self.current = nil
                return true
            }
            if expired == true { state.channel?.stop() }
            if expired == false { self.scheduleExpiry(state) }
        }
    }

    func perform<T>(needed: () -> Bool, _ work: (SSHLibraryChannel) throws -> T) throws -> T {
        guard needed() else { throw CancellationError() }
        let (state, owner) = try lock.withLock { () -> (Flight, Bool) in
            guard !stopped else { throw SSHLibraryError.removed }
            guard now >= retryAfter else { throw SSHLibraryError.connection }
            let owner = current == nil
            let state = current ?? Flight()
            current = state
            state.readers += 1
            return (state, owner)
        }
        defer { lock.withLock { state.readers -= 1; state.lastUse = now } }
        if owner {
            do {
                let candidate = try factory(library) { self.lock.withLock { self.current === state } }
                let accepted = lock.withLock { () -> Bool in
                    guard current === state else { return false }
                    state.channel = candidate
                    return true
                }
                if accepted { scheduleExpiry(state) } else { candidate.stop() }
            } catch {
                lock.withLock {
                    state.failure = error
                    if current === state { current = nil; retryAfter = now + 0.75 }
                }
            }
            state.ready.leave()
        } else {
            while state.ready.wait(timeout: .now() + 0.025) == .timedOut {
                guard needed() else { throw CancellationError() }
            }
        }
        guard let channel = state.channel else { throw state.failure ?? SSHLibraryError.removed }
        guard needed() else { throw CancellationError() }
        do {
            let value = try work(channel)
            guard needed(), lock.withLock({ !stopped }) else { throw CancellationError() }
            return value
        } catch {
            if SSHLibraryError.isConnectionFailure(error) {
                lock.withLock { if current === state { current = nil; retryAfter = now + 0.75 } }
                channel.stop()
            }
            throw error
        }
    }
}
