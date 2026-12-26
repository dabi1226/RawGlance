import XCTest
@testable import PhotoBrowserCore

final class LocalizationTests: XCTestCase {
    func testAppBundlesMatchingLanguagesAndSafeFormatArguments() throws {
        func table(_ language: String) throws -> [String: String] {
            let root = try XCTUnwrap(Bundle.main.resourceURL)
            let url = root.appendingPathComponent("\(language).lproj/Localizable.strings")
            let data = try Data(contentsOf: url)
            return try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: String])
        }
        let source = try table("zh-Hans")
        XCTAssertEqual(source["筛选文件名"], "筛选文件名")
        for language in ["en", "es", "ja", "ko"] {
            let translations = try table(language)
            XCTAssertEqual(Set(translations.keys), Set(source.keys), language)
            XCTAssertNotEqual(translations["筛选文件名"], source["筛选文件名"])
            for (key, value) in translations {
                XCTAssertFalse(value.isEmpty, "\(language) \(key)")
                XCTAssertEqual(value.components(separatedBy: "%@").count,
                               key.components(separatedBy: "%@").count, "\(language) \(key)")
                XCTAssertFalse(value.replacingOccurrences(of: "%@", with: "").contains("%"), "\(language) \(key)")
            }
        }
        XCTAssertTrue(L("文件名含「%@」…", "100%_%@.jpg").contains("100%_%@.jpg"))
    }
}
