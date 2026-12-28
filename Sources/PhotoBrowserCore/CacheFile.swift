import Darwin
import Foundation

/// 缓存只读写自有目录下的普通文件。每一层都从已打开的目录继续，
/// 不通过数据库里的路径递归删除，也不沿符号链接进入其他位置。
struct CacheFile {
    let root: URL
    var folders: [String] = []
    let name: String

    private static let directoryFlags = O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_RDONLY
    private static var failure: POSIXError { POSIXError(.init(rawValue: errno) ?? .EIO) }

    private static func validComponent(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\0")
    }

    static func withDirectory<T>(_ root: URL, folders: [String] = [], create: Bool = false,
                                 _ body: (Int32) throws -> T) throws -> T {
        guard root.isFileURL, root.path != "/" else { throw POSIXError(.EINVAL) }
        let parentURL = root.deletingLastPathComponent()
        var fd = Darwin.open(parentURL.path, directoryFlags)
        if fd < 0, create, errno == ENOENT {
            try FileManager.default.createDirectory(at: parentURL, withIntermediateDirectories: true)
            fd = Darwin.open(parentURL.path, directoryFlags)
        }
        guard fd >= 0 else { throw failure }
        defer { close(fd) }
        for component in [root.lastPathComponent] + folders {
            guard validComponent(component) else { throw POSIXError(.EINVAL) }
            var next = openat(fd, component, directoryFlags)
            if next < 0, create, errno == ENOENT {
                guard mkdirat(fd, component, 0o700) == 0 || errno == EEXIST else { throw failure }
                next = openat(fd, component, directoryFlags)
            }
            guard next >= 0 else { throw failure }
            close(fd)
            fd = next
        }
        return try body(fd)
    }

    /// 每次只取一层。无法解析的名称不具备清理资格。
    static func names(in root: URL, folders: [String] = []) throws -> [String] {
        try withDirectory(root, folders: folders) { fd in
            let copy = dup(fd)
            guard copy >= 0 else { throw failure }
            guard let stream = fdopendir(copy) else {
                let error = failure
                close(copy)
                throw error
            }
            defer { closedir(stream) }
            var result = [String]()
            while true {
                errno = 0
                guard let entry = readdir(stream) else {
                    if errno != 0 { throw failure }
                    return result
                }
                let length = Int(entry.pointee.d_namlen)
                let name = withUnsafeBytes(of: &entry.pointee.d_name) {
                    String(bytes: $0.prefix(length), encoding: .utf8)
                }
                if let name, validComponent(name) { result.append(name) }
            }
        }
    }

    static func isHash(_ name: String) -> Bool {
        (1...16).contains(name.utf8.count) && name.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }

    static func isTemporary(_ name: String) -> Bool {
        name.hasPrefix(".") && name.hasSuffix(".part") && name.utf8.count == 42 &&
            UUID(uuidString: String(name.dropFirst().dropLast(5))) != nil
    }

    private func withParent<T>(create: Bool = false, _ body: (Int32) throws -> T) throws -> T {
        guard Self.validComponent(name) else { throw POSIXError(.EINVAL) }
        return try Self.withDirectory(root, folders: folders, create: create, body)
    }

    func size() throws -> Int64 {
        try withParent { fd in
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw Self.failure }
            guard info.st_mode & S_IFMT == S_IFREG else { throw POSIXError(.EINVAL) }
            return info.st_size
        }
    }

    func read(maxBytes: Int = 256 * 1024 * 1024) throws -> Data {
        try withParent { fd in
            let input = openat(fd, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard input >= 0 else { throw Self.failure }
            let file = FileHandle(fileDescriptor: input, closeOnDealloc: true)
            defer { try? file.close() }
            var info = stat()
            guard fstat(input, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0,
                  info.st_size <= maxBytes,
                  let data = try file.read(upToCount: Int(info.st_size)), data.count == info.st_size else {
                throw POSIXError(.EIO)
            }
            return data
        }
    }

    func write(_ data: Data) throws {
        try withParent(create: true) { fd in
            let temporary = ".\(UUID()).part"
            let output = openat(fd, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard output >= 0 else { throw Self.failure }
            let file = FileHandle(fileDescriptor: output, closeOnDealloc: true)
            do {
                try file.write(contentsOf: data)
                try file.close()
                guard renameat(fd, temporary, fd, name) == 0 else { throw Self.failure }
            } catch {
                try? file.close()
                unlinkat(fd, temporary, 0)
                throw error
            }
        }
    }

    @discardableResult
    func remove(emptyDirectory: Bool = false) throws -> Bool {
        do {
            return try withParent { fd in
                guard unlinkat(fd, name, emptyDirectory ? AT_REMOVEDIR : 0) == 0 else { throw Self.failure }
                return true
            }
        } catch let error as POSIXError where error.code == .ENOENT || (emptyDirectory && error.code == .ENOTEMPTY) {
            return false
        }
    }
}
