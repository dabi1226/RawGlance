import XCTest
@testable import PhotoBrowser
@testable import PhotoBrowserCore

/// 直接用标签构造夹具，避免要求测试机安装 ExifTool 或访问照片库。
final class InspectorDisclosureTests: XCTestCase {
    private func photo(model: String = "A7 IV") -> ExifMetadata {
        ExifMetadata(executable: "exiftool", version: nil, tags: [
            ExifTag(group: "File", name: "FileName", raw: "sample.arw"),
            ExifTag(group: "EXIF", name: "Model", raw: model),
            ExifTag(group: "EXIF", name: "LensModel", raw: "FE 35mm"),
            ExifTag(group: "EXIF", name: "FocalLength", raw: "35"),
            ExifTag(group: "EXIF", name: "FNumber", raw: "2.8"),
            ExifTag(group: "EXIF", name: "ExposureTime", raw: "1/500"),
            ExifTag(group: "EXIF", name: "ISO", raw: "400"),
            ExifTag(group: "EXIF", name: "DateTimeOriginal", raw: "2026:03:18 20:01:02+08:00"),
            ExifTag(group: "Composite", name: "ImageSize", raw: "6000 4000"),
            ExifTag(group: "EXIF", name: "SerialNumber", raw: "private-id"),
            ExifTag(group: "EXIF", name: "GPSLatitude", raw: "31.25"),
            ExifTag(group: "MakerNotes", name: "FocusMode", raw: "AF-C"),
            ExifTag(group: "MakerNotes", name: "PrivateTag", raw: "camera-only"),
            ExifTag(group: "XMP", name: "PrivateTag", raw: "unknown-xmp")
        ], invocation: "")
    }

    func testFirstScreenShowsPhotographicSummaryAndClosedGroups() {
        var panel = InspectorDisclosure()
        panel.present(photo(), query: "")
        let groups = panel.rows.compactMap { row -> String? in
            guard case .group(let title, let expanded) = row else { return nil }
            XCTAssertFalse(expanded)
            return title
        }
        XCTAssertEqual(groups.first, "拍摄参数")
        XCTAssertTrue(groups.contains("相机与镜头"))
        XCTAssertTrue(groups.contains("对焦与闪光"))
        XCTAssertEqual(Array(groups.suffix(2)), ["厂商信息", "其他"])
        XCTAssertEqual(panel.copyText, """
        35 mm · f/2.8 · 1/500 s · ISO 400
        相机\tA7 IV
        镜头\tFE 35mm
        拍摄时间\t2026-03-18 20:01:02
        尺寸\t6000×4000
        """)
        let all = MetadataPresenter.plainText(for: photo())
        XCTAssertTrue(all.contains("EXIF:SerialNumber\tprivate-id"))
        XCTAssertTrue(all.contains("MakerNotes:PrivateTag\tcamera-only"))
        XCTAssertTrue(all.contains("XMP:PrivateTag\tunknown-xmp"))
    }

    func testSearchTemporarilyShowsOnlyMatchesAndRestoresDisclosureAcrossPhotos() {
        var panel = InspectorDisclosure()
        panel.present(photo(), query: "")
        panel.toggle("对焦与闪光")
        XCTAssertTrue(panel.copyText.contains("AF-C"))
        panel.filter("  gpslatitude ")
        XCTAssertEqual(panel.copyText, "纬度\t31.250000")
        panel.filter("镜头型号")
        XCTAssertEqual(panel.copyText, "镜头型号\tFE 35mm")
        panel.filter("MakerNotes:PrivateTag")
        XCTAssertEqual(panel.copyText, "PrivateTag\tcamera-only")
        panel.filter("unknown-xmp")
        XCTAssertEqual(panel.copyText, "PrivateTag\tunknown-xmp")
        panel.filter("no-such-field")
        XCTAssertTrue(panel.copyText.isEmpty)

        panel.clear()
        XCTAssertTrue(panel.rows.isEmpty)
        panel.present(photo(model: "A7R V"), query: "")
        XCTAssertEqual(panel.expanded, ["对焦与闪光"])
        XCTAssertTrue(panel.copyText.contains("A7R V"))
        XCTAssertFalse(panel.copyText.contains("A7 IV"))
        XCTAssertTrue(panel.copyText.contains("AF-C"))
        XCTAssertFalse(panel.copyText.contains("private-id"))
        XCTAssertFalse(panel.copyText.contains("31.250000"))
        panel.toggle("对焦与闪光")
        XCTAssertFalse(panel.copyText.contains("AF-C"))
    }

    func testComputedDuplicatesRemainSearchableWithoutRepeatingDisplayRows() {
        let metadata = ExifMetadata(executable: "exiftool", version: nil, tags: [
            ExifTag(group: "EXIF", name: "FNumber", raw: "2.8"),
            ExifTag(group: "Composite", name: "Aperture", raw: "2.8")
        ], invocation: "")
        var panel = InspectorDisclosure()
        panel.present(metadata, query: "")
        panel.toggle("拍摄参数")
        XCTAssertEqual(panel.copyText.components(separatedBy: "光圈\tf/2.8").count, 2)
        panel.filter("Composite:Aperture")
        XCTAssertEqual(panel.copyText, "光圈\tf/2.8")
        XCTAssertTrue(MetadataPresenter.plainText(for: metadata).contains("EXIF:FNumber"))
        XCTAssertTrue(MetadataPresenter.plainText(for: metadata).contains("Composite:Aperture"))
    }

    func testWarningStaysVisibleButDoesNotLeakIntoFilteredCopy() {
        let metadata = ExifMetadata(executable: "exiftool", version: nil, tags: [
            ExifTag(group: "ExifTool", name: "Warning", raw: "partial file"),
            ExifTag(group: "EXIF", name: "ISO", raw: "800"),
            ExifTag(group: "File", name: "FileModifyDate", raw: "2026:12:21 17:00:00")
        ], invocation: "")
        XCTAssertTrue(MetadataPresenter.overview(for: metadata).rows.isEmpty,
                      "文件修改时间不能充当拍摄日期")
        var panel = InspectorDisclosure()
        panel.present(metadata, query: "ISO")
        guard case .row(let warning)? = panel.rows.first else { return XCTFail("警告应始终可见") }
        XCTAssertTrue(warning.isNotice)
        XCTAssertEqual(panel.copyText, "感光度\tISO 800")
    }
}
