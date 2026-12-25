import Foundation

public enum PhotoLibrary {
    /// Call on a worker queue: directory enumeration/metadata can block on SMB.
    public static func enumerate(_ folder: URL) throws -> [URL] {
        let entries = try FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        )
        return try entries.filter { url in
            guard ["jpg", "jpeg"].contains(url.pathExtension.lowercased()) else { return false }
            return try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
        }.sorted {
            let result = $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent)
            return result == .orderedSame ? $0.lastPathComponent < $1.lastPathComponent : result == .orderedAscending
        }
    }

    public static func neighbors(index: Int, count: Int, direction: Int, ahead: Int, behind: Int) -> [Int] {
        guard count > 0, (0..<count).contains(index) else { return [] }
        let step = direction < 0 ? -1 : 1
        var result = [index]
        for distance in 1...max(1, max(ahead, behind)) {
            if distance <= ahead, (0..<count).contains(index + step * distance) {
                result.append(index + step * distance)
            }
            if distance <= behind, (0..<count).contains(index - step * distance) {
                result.append(index - step * distance)
            }
        }
        return result
    }
}
