import Foundation

struct SSHFolderID: Codable, Equatable, Sendable {
    let dev: UInt64
    let ino: UInt64
}

struct SSHListingInfo {
    let count: Int
    let folder: SSHFolderID?
}

struct SSHWriteGrant: Codable, Equatable, Sendable {
    let id: UUID
    let root: SSHFolderID
}

public enum SSHOrganizeError: String, LocalizedError, Equatable {
    case invalid, rootChanged, differentVolume, collision, descendant, unsupported, localOnly
    case noExclusive, denied, full, invalidBin, tooMany, io, uncertain, needsListing, changed

    public var errorDescription: String? {
        switch self {
        case .localOnly: return L("请选择 Mac 本机或直连硬盘上的文件夹。")
        case .invalid: return L("名称或路径无效，不能使用隐藏名称或跳出图库。")
        case .rootChanged: return L("图库根目录已变化，请在设置中重新验证。")
        case .differentVolume: return L("仅支持同一图库、同一存储卷内的整理。")
        case .collision: return L("目标位置已有同名项目，未覆盖。")
        case .descendant: return L("不能把文件夹放入自身或其子文件夹。")
        case .unsupported: return L("无法处理链接、特殊文件或受保护的目录。")
        case .noExclusive: return L("此存储卷不支持防覆盖操作，已停止。")
        case .denied: return L("没有权限执行此操作。")
        case .full: return L("目标空间或配额不足。")
        case .invalidBin: return L("无法安全使用图库废纸篓，未删除原件。")
        case .tooMany: return L("文件夹过大或层级过深，请分批整理。")
        case .io: return L("文件操作失败，请检查存储和权限。")
        case .uncertain: return L("无法确认操作结果，已停止。请重新读取并核对原位置和目标位置。")
        case .needsListing: return L("请重新读取文件夹后再整理。")
        case .changed: return SSHLibraryError.changed.localizedDescription
        }
    }
}

/// A selection captures its parent directory and authorization while it is
/// visible. Neither a changed clipboard nor a later login can retarget it.
public struct SSHSelection: Sendable {
    public let items: [MediaItem]
    let parent: SSHFolderID
    let grant: SSHWriteGrant
    public var libraryID: UUID { items[0].url.sshLibraryID! }

    public func excluding(_ urls: Set<URL>) -> Self? {
        let remaining = items.filter { !urls.contains($0.url) }
        return remaining.isEmpty ? nil : SSHSelection(items: remaining, parent: parent, grant: grant)
    }
}

public struct SSHDestination: Sendable, Equatable {
    public let url: URL
    let folder: SSHFolderID
    let grant: SSHWriteGrant
}

struct SSHEntryStamp: Codable, Equatable, Sendable {
    let ino: UInt64
    let ns: Int64
    let size: Int64
    let directory: Bool
    var tree: String?
    var emptyOnly: Bool?

    init(_ item: MediaItem) throws {
        guard item.fileID != 0, item.size >= 0, let ns = Int64(exactly: (item.modifiedInterval * 1e9).rounded())
        else { throw SSHOrganizeError.needsListing }
        self.ino = item.fileID
        self.ns = ns
        self.size = item.isDirectory ? 0 : item.size
        self.directory = item.isDirectory
    }
}

public struct SSHTrashEntry: Decodable, Identifiable, Sendable {
    public let token: String
    public let path: String
    public let time: Int64
    let stamp: SSHEntryStamp
    let parent: SSHFolderID
    public var id: String { token }
    public var isDirectory: Bool { stamp.directory }
    public var size: Int64 { stamp.size }
}

public struct SSHTrashListing: Sendable {
    public let entries: [SSHTrashEntry]
    public let skipped: Int
    let root: URL
    let grant: SSHWriteGrant

    public func restore(ids: Set<String>) -> [SSHFileChange] {
        entries.filter { ids.contains($0.token) }.map { entry in
            SSHFileChange(root: root, grant: grant, plan: SSHPlan(action: .restore,
                token: entry.token, destination: entry.path, toFolder: entry.parent, expected: entry.stamp))
        }
    }
}

struct SSHPlan: Encodable, Sendable {
    enum Action: String, Encodable, Sendable { case move, copy, mkdir, trash, restore }
    let action: Action
    var token = UUID().uuidString.lowercased()
    var source: String?
    var destination: String?
    var fromFolder: SSHFolderID?
    var toFolder: SSHFolderID?
    var expected: SSHEntryStamp?
}

private struct SSHReceipt: Codable, Equatable {
    let token: String
    let destination: String?
    let stamp: SSHEntryStamp
}

public struct SSHFileChange: Sendable {
    public let root: URL
    let grant: SSHWriteGrant
    let plan: SSHPlan

    fileprivate func url(_ path: String?, directory: Bool) -> URL? {
        guard let path else { return nil }
        return root.appendingPathComponent(path, isDirectory: directory)
    }

    public var source: URL? { url(plan.source, directory: plan.expected?.directory == true) }
    public var destination: URL? { url(plan.destination, directory: plan.expected?.directory == true || plan.action == .mkdir) }
    public var removesSource: Bool { plan.action == .move || plan.action == .trash }
    public var isTrash: Bool { plan.action == .trash }
    public var isRestore: Bool { plan.action == .restore }
    public var trashEntryID: String? { isRestore ? plan.token : nil }
    public var title: String { source?.lastPathComponent ?? destination?.lastPathComponent ?? "" }

    fileprivate func inverse(for receipt: SSHReceipt) -> Self {
        let next: SSHPlan
        switch plan.action {
        case .trash:
            next = SSHPlan(action: .restore, token: plan.token, destination: plan.source,
                           toFolder: plan.fromFolder, expected: receipt.stamp)
        case .move:
            next = SSHPlan(action: .move, source: receipt.destination, destination: plan.source,
                           fromFolder: plan.toFolder, toFolder: plan.fromFolder, expected: receipt.stamp)
        case .mkdir, .copy, .restore:
            next = SSHPlan(action: .trash, source: receipt.destination, fromFolder: plan.toFolder,
                           expected: receipt.stamp)
        }
        return Self(root: root, grant: grant, plan: next)
    }
}

public struct SSHChangeResult: Sendable {
    public let change: SSHFileChange
    public let undo: SSHFileChange
    public var destination: URL? { undo.source }
}

extension SSHLibraryStore {
    public func isCurrent(_ selection: SSHSelection) -> Bool {
        library(for: selection.items[0].url)?.grant == selection.grant
    }

    public func isCurrent(_ change: SSHFileChange) -> Bool {
        library(for: change.root)?.grant == change.grant
    }

    public func isCurrent(_ listing: SSHTrashListing) -> Bool {
        library(for: listing.root)?.grant == listing.grant
    }

    public func allowsOrganizing(_ url: URL) -> Bool {
        url.sshRelativePath != nil && library(for: url)?.allowsOrganizing == true
    }

    public func destination(_ url: URL, selectedFolder: MediaItem? = nil) throws -> SSHDestination {
        guard let library = library(for: url), let grant = library.grant, let path = url.sshRelativePath else {
            throw SSHLibraryError.readOnly
        }
        let folder: SSHFolderID
        if let selectedFolder {
            guard selectedFolder.isDirectory, selectedFolder.url == url, selectedFolder.fileID != 0 else {
                throw SSHOrganizeError.needsListing
            }
            folder = SSHFolderID(dev: grant.root.dev, ino: selectedFolder.fileID)
        } else if path.isEmpty {
            folder = grant.root
        } else {
            guard let known = folderID(url) else { throw SSHOrganizeError.needsListing }
            folder = known
        }
        guard folder.dev == grant.root.dev else { throw SSHOrganizeError.differentVolume }
        return SSHDestination(url: url.browsingDirectoryURL, folder: folder, grant: grant)
    }

    public func selection(_ items: [MediaItem]) throws -> SSHSelection {
        guard let first = items.first else { throw SSHOrganizeError.invalid }
        let parent = try destination(first.url.deletingLastPathComponent())
        var seen = Set<URL>()
        for item in items {
            guard item.url.sshRelativePath?.isEmpty == false, seen.insert(item.url).inserted,
                  item.url.deletingLastPathComponent().browsingPath == parent.url.browsingPath,
                  item.url.lastPathComponent.utf8.elementsEqual(item.name.utf8)
            else { throw SSHOrganizeError.invalid }
            _ = try SSHEntryStamp(item)
        }
        return SSHSelection(items: items, parent: parent.folder, grant: parent.grant)
    }

    private func checkedName(_ raw: String) throws -> String {
        guard !raw.isEmpty, !raw.contains("/"), raw.utf8.count <= 255,
              SSHLibrary.validRelativePath(raw) else { throw SSHOrganizeError.invalid }
        return raw
    }

    public func createFolder(_ name: String, in target: SSHDestination) throws -> SSHFileChange {
        let folder = target.url.appendingPathComponent(try checkedName(name), isDirectory: true)
        guard let library = library(for: folder), library.grant == target.grant, let path = folder.sshRelativePath
        else { throw SSHLibraryError.readOnly }
        return SSHFileChange(root: library.url, grant: target.grant,
                             plan: SSHPlan(action: .mkdir, destination: path, toFolder: target.folder))
    }

    public func rename(_ selected: SSHSelection, to name: String) throws -> SSHFileChange {
        guard selected.items.count == 1, let item = selected.items.first else { throw SSHOrganizeError.invalid }
        let target = SSHDestination(url: item.url.deletingLastPathComponent(), folder: selected.parent, grant: selected.grant)
        return try relocate(selected, to: target, move: true, newName: checkedName(name))[0]
    }

    public func transfer(_ selected: SSHSelection, to target: SSHDestination, move: Bool) throws -> [SSHFileChange] {
        try relocate(selected, to: target, move: move, newName: nil)
    }

    private func relocate(_ selected: SSHSelection, to target: SSHDestination, move: Bool, newName: String?) throws -> [SSHFileChange] {
        guard let library = library(for: target.url), selected.libraryID == library.id, target.grant == selected.grant,
              library.grant == target.grant else { throw SSHOrganizeError.differentVolume }
        return try selected.items.map { item in
            let dest = target.url.appendingPathComponent(newName ?? item.name, isDirectory: item.isDirectory)
            guard let path = dest.sshRelativePath, let original = item.url.sshRelativePath,
                  !move || !path.utf8.elementsEqual(original.utf8) else { throw SSHOrganizeError.collision }
            if item.isDirectory && path.hasPrefix(original + "/") { throw SSHOrganizeError.descendant }
            return SSHFileChange(root: library.url, grant: target.grant, plan:
                SSHPlan(action: move ? .move : .copy, source: original, destination: path, fromFolder: selected.parent,
                        toFolder: target.folder, expected: try SSHEntryStamp(item)))
        }
    }

    public func trash(_ selected: SSHSelection) throws -> [SSHFileChange] {
        try selected.items.map { item in
            guard let library = library(for: item.url), library.grant == selected.grant else { throw SSHLibraryError.readOnly }
            return SSHFileChange(root: library.url, grant: selected.grant, plan:
                SSHPlan(action: .trash, source: item.url.sshRelativePath, fromFolder: selected.parent,
                        expected: try SSHEntryStamp(item)))
        }
    }
}

protocol SSHOrganizerChannel: AnyObject {
    func stop()
    func transaction(_ fields: [String: Any]) throws -> SSHLibraryReply
}

extension SSHProcessChannel: SSHOrganizerChannel {
    static var organizerURL: URL? {
        #if SWIFT_PACKAGE
        Bundle.module.url(forResource: "SSHOrganizer", withExtension: "py")
        #else
        Bundle.main.url(forResource: "SSHOrganizer", withExtension: "py")
        #endif
    }

    static func organizer(_ library: SSHLibrary, _ needed: () -> Bool) throws -> SSHOrganizerChannel {
        guard let grant = library.grant else { throw SSHLibraryError.readOnly }
        guard let resource = organizerURL, let program = try? Data(contentsOf: resource) else { throw SSHLibraryError.helper }
        return try SSHProcessChannel(executable: URL(fileURLWithPath: "/usr/bin/ssh"),
            arguments: arguments(host: library.host, script: program), root: library.root,
            authorized: grant.root, needed: needed)
    }
}

/// One serial batch and one short-lived, separately authorized channel. No
/// write command can be sent down a cached browsing or playback connection.
public final class SSHOrganizer {
    private let store: SSHLibraryStore
    private let library: SSHLibrary
    private let grant: SSHWriteGrant
    private var channel: SSHOrganizerChannel?

    public init(in directory: URL, store: SSHLibraryStore = .shared) throws {
        guard let library = store.library(for: directory), let grant = library.grant,
              directory.sshRelativePath != nil else { throw SSHLibraryError.readOnly }
        self.library = library
        self.grant = grant
        self.store = store
    }

    deinit { channel?.stop() }

    private var authorized: Bool { store.library(for: library.url)?.grant == grant }

    private func open(_ needed: () -> Bool) throws -> SSHOrganizerChannel {
        guard authorized else { throw SSHLibraryError.readOnly }
        guard needed() else { throw CancellationError() }
        if let channel { return channel }
        let connection = try store.organizer(library) { self.authorized && needed() }
        channel = connection
        guard authorized else { throw SSHLibraryError.readOnly }
        return connection
    }

    private static func json<T: Encodable>(_ value: T) throws -> Any {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
    }

    private func check(_ reply: SSHLibraryReply, expecting status: String) throws {
        guard reply.header.status == status else {
            throw SSHOrganizeError(rawValue: reply.header.status) ?? SSHLibraryError.protocolFailure
        }
    }

    public func contentsOfTrash(needed: () -> Bool = { true }) throws -> SSHTrashListing {
        struct Page: Decodable { let records: [SSHTrashEntry]; let skipped: Int }
        let client = try open(needed)
        var list = [SSHTrashEntry]()
        var seen = Set<String>()
        var skipped = 0
        var totalBytes = 0
        while true {
            guard authorized, needed() else { throw CancellationError() }
            let reply = try client.transaction(["op": "trashList"])
            if reply.header.status == "complete" { break }
            try check(reply, expecting: "more")
            totalBytes += reply.data.count
            guard totalBytes <= 64 * 1024 * 1024 else { throw SSHOrganizeError.tooMany }
            let page = try JSONDecoder().decode(Page.self, from: reply.data)
            guard (0...96).contains(page.skipped), (1...96).contains(page.skipped + page.records.count),
                  list.count + page.records.count <= 100_000 else { throw SSHOrganizeError.tooMany }
            for record in page.records {
                guard !record.path.isEmpty, SSHLibrary.validRelativePath(record.path), record.stamp.size >= 0,
                      UUID(uuidString: record.token)?.uuidString.lowercased() == record.token,
                      record.parent.dev == grant.root.dev, seen.insert(record.token).inserted else {
                    throw SSHOrganizeError.invalidBin
                }
            }
            list += page.records
            skipped += page.skipped
        }
        return SSHTrashListing(entries: list.sorted { $0.time > $1.time }, skipped: skipped, root: library.url, grant: grant)
    }

    public func apply(_ change: SSHFileChange, needed: () -> Bool = { true },
                      progress: (Int64) -> Void = { _ in }) throws -> SSHChangeResult {
        guard change.root == library.url, change.grant == grant else { throw SSHLibraryError.readOnly }
        let plan = change.plan
        let client = try open(needed)
        let encoded = try Self.json(plan)
        var started = false
        var committing = false
        defer {
            if started && !committing {
                _ = try? client.transaction(["op": "abort", "token": plan.token])
            }
        }
        guard authorized, needed() else { throw CancellationError() }
        var reply = try client.transaction(["op": "begin", "plan": encoded])
        started = reply.header.status == "progress" || reply.header.status == "prepared"
        while reply.header.status == "progress" {
            let count = try JSONDecoder().decode(Int64.self, from: reply.data)
            guard count >= 0 else { throw SSHLibraryError.protocolFailure }
            progress(count)
            guard authorized, needed() else { throw CancellationError() }
            reply = try client.transaction(["op": "advance", "token": plan.token])
        }
        try check(reply, expecting: "prepared")
        let receipt = try JSONDecoder().decode(SSHReceipt.self, from: reply.data)
        guard receipt.token == plan.token, receipt.stamp.ino != 0, receipt.stamp.size >= 0,
              receipt.stamp.directory == (plan.expected?.directory ?? true) else { throw SSHLibraryError.protocolFailure }
        if let target = receipt.destination {
            guard SSHLibrary.validRelativePath(target), !target.isEmpty, let planned = plan.destination,
                  target.utf8.elementsEqual(planned.utf8) ||
                    (plan.action == .copy && target.split(separator: "/").dropLast() == planned.split(separator: "/").dropLast())
            else { throw SSHLibraryError.protocolFailure }
        } else if plan.action != .trash {
            throw SSHLibraryError.protocolFailure
        }
        guard authorized, needed() else { throw CancellationError() }
        committing = true
        do {
            let final = try client.transaction(["op": "commit", "token": plan.token])
            try check(final, expecting: "committed")
            guard try JSONDecoder().decode(SSHReceipt.self, from: final.data) == receipt else {
                throw SSHLibraryError.protocolFailure
            }
        } catch let error as SSHOrganizeError where error != .uncertain {
            throw error
        } catch {
            // The reply, not the commit, may have been lost. Reconnect exactly
            // once to inspect the preannounced inode. Never resubmit a mutation.
            client.stop()
            channel = nil
            do {
                let probe = try open { true }
                let checked = try probe.transaction(["op": "inspect", "plan": encoded, "witness": Self.json(receipt)])
                try check(checked, expecting: "confirmed")
                guard try JSONDecoder().decode(SSHReceipt.self, from: checked.data) == receipt else {
                    throw SSHOrganizeError.uncertain
                }
            } catch { throw SSHOrganizeError.uncertain }
        }
        return SSHChangeResult(change: change, undo: change.inverse(for: receipt))
    }
}
