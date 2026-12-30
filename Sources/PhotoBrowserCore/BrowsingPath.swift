import Foundation
import System

public extension URL {
    /// 展示、缓存和订阅只比较路径。挂载卷和打开面板返回的 NSURL 即使已经是目录，
    /// standardizedFileURL 仍可能通过 _NSFileExists 同步 stat，滚动时会逐格等待 SMB。
    /// 这里不跟随符号链接。文件操作仍在后台用原 URL 核对真实目录、身份和版本。
    var browsingPath: String {
        if isSSHLibrary {
            return absoluteString.hasSuffix("/") ? String(absoluteString.dropLast()) : absoluteString
        }
        return FilePath(path).lexicallyNormalized().string
    }

    /// 导航目标已知是目录，显式给出类型，避免把 NSURL 的隐式探测带给后续每个子项。
    var browsingDirectoryURL: URL {
        if isSSHLibrary { return URL(string: browsingPath + "/") ?? self }
        guard isFileURL else { return self }
        return URL(filePath: browsingPath, directoryHint: .isDirectory)
    }
}

/// Only for invalidating old cache entries. Never substitute another spelling
/// for a pathname being opened, renamed or removed on a case-sensitive share.
func cachePathSpellings(_ path: String) -> [String] {
    var paths = [path]
    for candidate in [path.precomposedStringWithCanonicalMapping, path.decomposedStringWithCanonicalMapping]
    where !paths.contains(where: { $0.utf8.elementsEqual(candidate.utf8) }) {
        paths.append(candidate)
    }
    return paths
}
