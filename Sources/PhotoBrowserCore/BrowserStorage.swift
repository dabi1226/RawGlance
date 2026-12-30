import Foundation

/// AppKit 的 XCTest 宿主和正式版有相同的 bundle identifier。测试进程不能和
/// 用户共用数据库，尤其是验证禁用缓存、清空和调整容量时。
public enum BrowserStorage {
    public static let isTesting: Bool = {
        let env = ProcessInfo.processInfo.environment
        return env["XCTestConfigurationFilePath"] != nil || env["XCTestBundlePath"] != nil
            || NSClassFromString("XCTestCase") != nil
            || Bundle.main.bundleIdentifier == "io.github.dabi1226.RawGlance.UITests"
    }()

    private static let testDomain: String = {
        let name = "io.github.dabi1226.RawGlance.Tests." + UUID().uuidString
        atexit {
            UserDefaults.standard.removePersistentDomain(forName: BrowserStorage.testDomain)
            try? FileManager.default.removeItem(at: BrowserStorage.cacheDirectory)
        }
        return name
    }()

    public static let defaults: UserDefaults = {
        guard isTesting else { return .standard }
        guard let isolated = UserDefaults(suiteName: testDomain) else {
            preconditionFailure("Cannot create an isolated test preferences domain")
        }
        return isolated
    }()

    static let cacheDirectory: URL = {
        if isTesting {
            return FileManager.default.temporaryDirectory.appendingPathComponent(testDomain, isDirectory: true)
        }
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent(Bundle.main.bundleIdentifier ?? "io.github.dabi1226.RawGlance",
                                           isDirectory: true)
    }()
}
