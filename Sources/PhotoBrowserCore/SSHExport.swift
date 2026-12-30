import Darwin
import Foundation

extension SSHLibraryStore {
    /// The destination stays private until the complete, version-checked
    /// original can be published exclusively. No SMB fallback or upload.
    @discardableResult
    public func export(_ item: MediaItem, to destination: URL, chooseUniqueName: Bool = false,
                       needed: () -> Bool = { true }, progress: (Int64) -> Void = { _ in }) throws -> URL {
        guard needed() else { throw CancellationError() }
        let name = destination.lastPathComponent
        guard !item.isDirectory, item.fileID != 0, let relative = item.url.sshRelativePath,
              item.url.lastPathComponent.utf8.elementsEqual(item.name.utf8),
              destination.isFileURL, destination.path.hasPrefix("/"), !destination.path.contains("\0"),
              !name.isEmpty, !name.contains("/"), !name.hasPrefix("."), name != ".."
        else { throw SSHOrganizeError.invalid }
        let parent = destination.deletingLastPathComponent()
        let dir = open(parent.path, O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_RDONLY)
        guard dir >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { close(dir) }
        var fs = statfs()
        var originalDir = stat()
        guard fstatfs(dir, &fs) == 0, fs.f_flags & UInt32(MNT_LOCAL) != 0,
              fstat(dir, &originalDir) == 0 else { throw SSHOrganizeError.localOnly }

        let request = try SSHFileRequest(relative: relative, version: item.version, exporting: true)
        let connection = try connection(for: item.url)
        let temp = ".rawglance-export-" + UUID().uuidString
        let fd = openat(dir, temp, O_EXCL | O_CREAT | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        var output = stat()
        var published = false
        func sameTemporary() -> Bool {
            var st = stat()
            return fstatat(dir, temp, &st, AT_SYMLINK_NOFOLLOW) == 0 &&
                st.st_dev == output.st_dev && st.st_ino == output.st_ino && st.st_nlink == 1
        }
        defer {
            if !published && sameTemporary() { unlinkat(dir, temp, 0) }
            close(fd)
        }
        guard fstat(fd, &output) == 0 else { throw POSIXError(.EIO) }
        try connection.perform(needed: needed) { channel in
            var start = 0
            repeat {
                guard needed() else { throw CancellationError() }
                let count = min(2 * 1024 * 1024, Int(request.size) - start)
                let bytes = try channel.read(request, start: start, length: count, needed: needed)
                guard bytes.count == count else { throw SSHLibraryError.protocolFailure }
                try bytes.withUnsafeBytes { data in
                    var written = 0
                    while written < count {
                        guard needed(), let base = data.baseAddress else { throw CancellationError() }
                        let n = write(fd, base.advanced(by: written), count - written)
                        if n < 0 && errno == EINTR { continue }
                        guard n > 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
                        written += n
                    }
                }
                start += count
                progress(Int64(start))
            } while start < request.size
        }
        var final = stat()
        guard fstat(fd, &final) == 0, final.st_size == item.size else { throw POSIXError(.EIO) }
        let seconds = floor(item.modifiedInterval)
        let date = timespec(tv_sec: Int(seconds), tv_nsec: Int((item.modifiedInterval - seconds) * 1e9))
        guard futimens(fd, [date, date]) == 0, fsync(fd) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        let stem = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        for number in 1...(chooseUniqueName ? 10000 : 1) {
            guard needed(), !connection.isStopped else { throw CancellationError() }
            var live = stat()
            guard lstat(parent.path, &live) == 0, live.st_ino == originalDir.st_ino,
                  live.st_dev == originalDir.st_dev, sameTemporary() else { throw SSHLibraryError.changed }
            let target = number == 1 ? name : stem + " \(number)" + (ext.isEmpty ? "" : "." + ext)
            if renameatx_np(dir, temp, dir, target, UInt32(RENAME_EXCL)) == 0 {
                published = true
                return parent.appendingPathComponent(target, isDirectory: false)
            }
            if errno != EEXIST { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        }
        throw SSHOrganizeError.collision
    }
}
