import Foundation

/// Logical bytes of regular files. Keep only pending directories, never a tree of MediaItems.
public struct FolderSize: Equatable, Sendable {
    public private(set) var files: Int
    public private(set) var folders: Int
    public private(set) var bytes: Int64
    public private(set) var isIncomplete = false

    public init(files: Int = 0, folders: Int = 0, bytes: Int64 = 0) {
        self.files = files
        self.folders = folders
        self.bytes = bytes
    }

    /// Permission failures and entries that disappeared affect only that branch.
    /// On transport errors, stop the entire scan instead of trying every remaining folder.
    static func canSkip(_ code: Int32) -> Bool {
        [EACCES, EPERM, ENOENT, ENOTDIR, ELOOP].contains(code)
    }

    /// The initial counts can include loose files and selected folders in a mixed selection.
    /// Synchronous worker API. Cancellation never waits for an in-flight filesystem call.
    public func measuring(_ roots: [URL], shouldContinue: () -> Bool,
                          progress: (FolderSize) -> Void = { _ in }) throws -> FolderSize {
        var total = self
        var pending = roots
        var nextUpdate = ProcessInfo.processInfo.systemUptime + 0.2
        while let folder = pending.popLast() {
            guard shouldContinue() else { throw CancellationError() }
            do {
                try autoreleasepool {
                    try MediaEnumerator.sizeEntries(in: folder, shouldContinue: {
                        guard shouldContinue() else { return false }
                        // Called at directory and batch boundaries, not once per file on SMB.
                        let now = ProcessInfo.processInfo.systemUptime
                        if now >= nextUpdate {
                            nextUpdate = now + 0.2
                            progress(total)
                        }
                        return shouldContinue()
                    }) { entry in
                        switch entry {
                        case .file(let size):
                            guard size >= 0, size <= Int64.max - total.bytes else { throw POSIXError(.EOVERFLOW) }
                            total.files += 1
                            total.bytes += size
                        case .folder(let name):
                            total.folders += 1
                            pending.append(folder.appendingPathComponent(name, isDirectory: true))
                        case .unreadable:
                            total.isIncomplete = true
                        }
                    }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                total.isIncomplete = true
                let failure = error as NSError
                if failure.domain != NSPOSIXErrorDomain || !Self.canSkip(Int32(clamping: failure.code)) { break }
            }
        }
        guard shouldContinue() else { throw CancellationError() }
        return total
    }
}
