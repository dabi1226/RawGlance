import AppKit
import XCTest
@testable import PhotoBrowser
@testable import PhotoBrowserCore

/// No host configuration, actual shares or personal images are used here.
final class SSHLibraryChannelTests: WallTestCase {
    // Foundation shortens /private/var to /var. The helper deliberately
    // rejects a symlink at any level, including that system alias.
    private func physicalPath(_ folder: URL) -> String {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        precondition(realpath(folder.path, &buffer) != nil)
        return String(cString: buffer)
    }

    private func helper(at root: String) throws -> SSHProcessChannel {
        let url = try XCTUnwrap(SSHProcessChannel.helperURL, "The shipping helper must be present in the application")
        return try SSHProcessChannel(executable: URL(fileURLWithPath: "/usr/bin/python3"),
                                     arguments: ["-I", "-B", "-u", url.path], root: root, needed: { true })
    }

    func testSSHUsesOnlyStaticCommandAndRejectsInvalidHostsAndPathComponents() throws {
        for invalid in ["", "-oOption", "bob@-test", "host:9999", "bad name", "a@b@c", "name\nhost",
                        "host;hostname", "host/path", "user:secret@nas"] {
            XCTAssertThrowsError(try SSHProcessChannel.arguments(host: invalid, script: Data([1])))
        }
        let args = try SSHProcessChannel.arguments(host: "user@nas-1.local", script: Data([1]))
        XCTAssertEqual(args.dropLast().suffix(2), ["--", "user@nas-1.local"])
        XCTAssertTrue(args.contains("BatchMode=yes"))
        XCTAssertTrue(args.contains("StrictHostKeyChecking=yes"))
        XCTAssertTrue(args.contains("ClearAllForwardings=yes"))
        for bad in ["/", "relative", "/data/../lost", "/data//other", "/./bad", "/bad\0name"] {
            XCTAssertNil(SSHLibrary.normalizedRoot(bad))
        }
        for bad in ["", ".hidden.jpg", "album/.hidden/file.jpg", "../a.jpg", "album/../photo.jpg", "a//b.jpg", "/absolute.jpg", "a/./b.jpg"] {
            XCTAssertThrowsError(try SSHFileRequest(relative: bad, version: .init(size: 1, modified: 0)))
        }
    }

    func testLibraryRejectsSymlinkRootsAndIntermediateLinks() throws {
        let link = root.appendingPathComponent("alias", isDirectory: true)
        try fm.createSymbolicLink(at: link, withDestinationURL: library)
        XCTAssertThrowsError(try helper(at: physicalPath(root) + "/alias")) {
            XCTAssertEqual($0 as? SSHLibraryError, .unavailable)
        }
        let channel = try helper(at: physicalPath(root))
        defer { channel.stop() }
        let photo = try XCTUnwrap(try MediaEnumerator.scan(library, volume: .local).first(where: \.isPhoto))
        let request = try SSHFileRequest(relative: "alias/" + photo.name, version: photo.version)
        XCTAssertThrowsError(try channel.preview(request, edge: 512, needed: { true })) {
            XCTAssertEqual($0 as? SSHLibraryError, .unavailable)
        }
    }

    func testHelperReportsReplacementAndRebuildsTheSamePortraitDNGIncludingTailExif() throws {
        let jpeg = try Data(contentsOf: writeJPEG(root.appendingPathComponent("embedded.jpg")))
        let frame = 1024
        let tail = max(700_000, frame + jpeg.count + 10)
        var bytes = Data(repeating: 0, count: tail + 64)
        func set<T: FixedWidthInteger>(_ value: T, at offset: Int) {
            withUnsafeBytes(of: value.littleEndian) { bytes.replaceSubrange(offset..<(offset + $0.count), with: $0) }
        }
        func ifd(_ offset: Int, _ tags: [(UInt16, UInt32)]) {
            set(UInt16(tags.count), at: offset)
            for (j, pair) in tags.enumerated() {
                let base = offset + 2 + 12 * j
                set(pair.0, at: base)
                set(UInt16(4), at: base + 2)
                set(UInt32(1), at: base + 4)
                set(pair.1, at: base + 8)
            }
        }
        set(UInt16(0x4949), at: 0)
        set(UInt16(42), at: 2)
        set(UInt32(8), at: 4)
        ifd(8, [(254,0),(256,6000),(257,4000),(274,6),(330,100),(34665,UInt32(tail))])
        set(UInt32(2), at: 8 + 2 + 4 * 12 + 4)
        set(UInt32(120), at: 100)
        set(UInt32(240), at: 104)
        ifd(120, [(254,1),(256,1200),(257,800),(259,7),(273,UInt32(frame)),(279,UInt32(jpeg.count))])
        // A linear sensor plane is not an alternative RGB preview.
        ifd(240, [(254,1),(259,52546),(262,34892)])
        bytes.replaceSubrange(frame..<(frame + jpeg.count), with: jpeg)
        ifd(tail, [(0x9003, UInt32(tail + 28))])
        set(UInt16(2), at: tail + 4)
        set(UInt32(20), at: tail + 6)
        bytes.replaceSubrange((tail + 28)..<(tail + 48), with: Data("2025:08:03 12:34:56\0".utf8))
        let file = library.appendingPathComponent("样片 #1.DNG")
        try bytes.write(to: file)
        let item = try XCTUnwrap(try MediaEnumerator.scan(library, volume: .local).first { $0.name == file.lastPathComponent })
        let channel = try helper(at: physicalPath(library))
        defer { channel.stop() }
        let req = try SSHFileRequest(relative: item.name, version: item.version)
        let packet = try channel.preview(req, edge: 1536, needed: { true })
        let result = try XCTUnwrap(ThumbnailDecoder.sshPreview(packet, item: item, edge: 1536, needed: { true }))
        let regular = try ThumbnailDecoder.decode(url: file, maxPixelSize: 1536, satisfies: 320, network: true)
        XCTAssertEqual(result.image.width, 800)
        XCTAssertEqual(result.image.height, 1200)
        XCTAssertEqual(result.sourceDimensions?.width, 4000)
        XCTAssertEqual(result.sourceDimensions?.height, 6000)
        XCTAssertNotNil(result.metadata?.captureTimestamp)
        XCTAssertEqual(result.metadata, regular.metadata)
        XCTAssertLessThan(result.bytesRead, 512 * 1024)
        let bad = SSHLibraryReply(header: .init(id: 1, status: "ok", size: item.size, ns: req.ns,
                                           ranges: [[Int.max, Int.max]], offset: Int.max), data: packet.data)
        XCTAssertNil(try ThumbnailDecoder.sshPreview(bad, item: item, edge: 1536, needed: { true }))
        try Data([0]).write(to: file, options: .atomic)
        XCTAssertThrowsError(try channel.preview(req, edge: 1536, needed: { true })) {
            XCTAssertEqual($0 as? SSHLibraryError, .changed)
        }
    }

    private func testPeer(_ program: String, timeout: TimeInterval = 3) throws -> SSHProcessChannel {
        // A local, framed peer that can withhold, reorder or truncate replies.
        let prologue = """
        import json,sys,struct
        def get():
            n = struct.unpack('>I',sys.stdin.buffer.read(4))[0]
            return json.loads(sys.stdin.buffer.read(n))
        def put(b):
            sys.stdout.buffer.write(struct.pack('>I',len(b))+b)
        def deliver(r):
            put(json.dumps(dict(id=r['id'],status='ok',ns=r['ns'],size=r['size'])).encode())
            put(r['path'].encode())
        assert get() == {"root":"/photos", "id":0}
        put(b'{"id":0,"status":"ready"}')
        put(b'')
        """
        return try SSHProcessChannel(executable: URL(fileURLWithPath: "/usr/bin/python3"),
                                     arguments: ["-I", "-B", "-u", "-c", prologue + "\n" + program],
                                     root: "/photos", timeout: timeout, needed: { true })
    }

    func testCancelledReplyCanArriveAfterTheNextFileWithoutBeingMisdelivered() throws {
        let channel = try testPeer("""
        old = get()
        assert old["op"] == "preview" and old["edge"] == 1536 and old["path"] == "old.jpg"
        new = get()
        assert new["op"] == "preview" and new["path"] == "new.jpg"
        deliver(new)
        deliver(old)
        deliver(get())
        """)
        defer { channel.stop() }
        func request(_ name: String) throws -> SSHFileRequest {
            try SSHFileRequest(relative: name, version: .init(size: Int64(name.utf8.count), modified: 10))
        }
        var waiting = false
        XCTAssertThrowsError(try channel.preview(request("old.jpg"), edge: 1536) {
            defer { waiting = true }
            return !waiting
        }) { XCTAssertTrue($0 is CancellationError) }
        for file in ["new.jpg", "end.jpg"] {
            let frame = try channel.preview(request(file), edge: 1536, needed: { true })
            XCTAssertEqual(frame.data, Data(file.utf8))
        }
    }

    func testOnlyPositivePreviewSizesCanBeSent() throws {
        let channel = try testPeer("""
        r = get()
        assert r['op'] == 'preview' and r['edge'] == 512
        deliver(r)
        """)
        defer { channel.stop() }
        let request = try SSHFileRequest(relative: "one.jpg", version: .init(size: 7, modified: 1))
        for invalid in [-1, 0, MediaLimits.previewSide + 1] {
            XCTAssertThrowsError(try channel.preview(request, edge: invalid, needed: { true })) {
                XCTAssertEqual($0 as? SSHLibraryError, .unavailable)
            }
        }
        XCTAssertEqual(try channel.preview(request, edge: 512, needed: { true }).data, Data("one.jpg".utf8))
    }

    func testOversizedFrameAndPeerStallReleaseTheClient() throws {
        let req = try SSHFileRequest(relative: "test.dng", version: .init(size: 64, modified: 1))
        let oversized = try testPeer("get();sys.stdout.buffer.write(bytes([255,255,255,255]));get()")
        defer { oversized.stop() }
        XCTAssertThrowsError(try oversized.preview(req, edge: 1536, needed: { true })) {
            XCTAssertEqual($0 as? SSHLibraryError, .protocolFailure)
        }
        let stalled = try testPeer("get();get()", timeout: 1)
        defer { stalled.stop() }
        XCTAssertThrowsError(try stalled.preview(req, edge: 1536, needed: { true })) {
            XCTAssertEqual($0 as? SSHLibraryError, .timeout)
        }
        XCTAssertThrowsError(try stalled.preview(req, edge: 1536, needed: { true })) {
            XCTAssertEqual($0 as? SSHLibraryError, .connection)
        }
    }

    func testWireTimestampsDoNotRoundAwayAVersionChange() throws {
        let request = try SSHFileRequest(relative: "one.jpg", version: .init(size: 4, modified: 1_800_000_000))
        func frame(_ ns: Int64) -> SSHLibraryReply {
            SSHLibraryReply(header: .init(id: 1, status: "ok", size: 4, ns: ns,
                                          ranges: nil, offset: nil), data: Data([1, 2, 3, 4]))
        }
        XCTAssertNoThrow(try frame(request.ns + 999).validate(for: request))
        XCTAssertThrowsError(try frame(request.ns - 1000).validate(for: request))
        XCTAssertThrowsError(try frame(Int64.min).validate(for: request))
    }
}

extension SSHLibraryChannelTests {
    func testOldPythonIsReportedAsHelperRequirementBeforeListing() throws {
        let helper = try XCTUnwrap(SSHProcessChannel.helperURL)
        // Exercise the bundled check without requiring an obsolete interpreter.
        let program = """
        import runpy,sys
        scope = runpy.run_path(sys.argv[1])
        sys.version_info = (3, 7, 0)
        scope['main']()
        """
        XCTAssertThrowsError(try SSHProcessChannel(executable: URL(fileURLWithPath: "/usr/bin/python3"),
            arguments: ["-I", "-B", "-u", "-c", program, helper.path], root: physicalPath(library), needed: { true })) {
            XCTAssertEqual($0 as? SSHLibraryError, .helper)
        }
    }
}
