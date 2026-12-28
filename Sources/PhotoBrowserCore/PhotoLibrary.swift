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

    public static func neighbors(index: Int, count: Int, direction: Int, ahead: Int, behind: Int,
                                 displayable: IndexSet? = nil) -> [Int] {
        guard count > 0, (0..<count).contains(index) else { return [] }
        let eligible = displayable ?? IndexSet(integersIn: 0..<count)
        func next(_ current: Int, forward: Bool) -> Int? {
            let neighbor = forward ? eligible.integerGreaterThan(current) : eligible.integerLessThan(current)
            guard let neighbor, neighbor < count else { return nil }
            return neighbor
        }
        var previous = index, following = index
        var result = [index]
        for distance in 0..<max(0, ahead, behind) {
            let initial = result.count
            if distance < ahead, let row = next(following, forward: direction >= 0) {
                following = row
                result.append(row)
            }
            if distance < behind, let row = next(previous, forward: direction < 0) {
                previous = row
                result.append(row)
            }
            if initial == result.count { break }
        }
        return result
    }
}
