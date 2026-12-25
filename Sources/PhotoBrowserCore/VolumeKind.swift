import Foundation

/// What kind of volume a folder lives on.
///
/// Only used to describe the location in the status bar. It used to decide how long a directory
/// snapshot could stay stale; the snapshot is gone (the design reads every directory live), so
/// this is now purely a label and `refreshDelay` went with the snapshot.
public enum VolumeKind: String, Codable {
    case local
    case network
    case removable
    case unknown

    /// Classified from `URLResourceKey` volume flags.
    ///
    /// SMB, NFS and AFP mounts all report `volumeIsLocal == false`; non-local wins over every other
    /// flag, because that is the case worth naming.
    public static func of(_ url: URL) -> VolumeKind {
        let keys: Set<URLResourceKey> = [.volumeIsLocalKey, .volumeIsInternalKey,
                                         .volumeIsRemovableKey, .volumeIsEjectableKey]
        guard let values = try? url.resourceValues(forKeys: keys) else { return .unknown }
        let isLocal = values.volumeIsLocal
        if isLocal == false { return .network }
        if values.volumeIsRemovable == true || values.volumeIsEjectable == true { return .removable }
        if isLocal == true || values.volumeIsInternal == true { return .local }
        // A filesystem that reports none of the flags: refuse to guess.
        return .unknown
    }
}
