import CoreGraphics
import Darwin
import Foundation
import ImageIO

/// Run unusually expensive ImageIO work in a short-lived copy of the signed
/// executable, before NSApplication is created. The child gets one already-open
/// read-only descriptor; there is no path lookup, temporary bitmap or disk IPC.
public enum ImageDecodeWorker {
    private static let marker = "--rawglance-image-worker-v1"
    private static var executable: URL?
    static var isAvailable: Bool { executable != nil }
    private static let smallMemory = ProcessInfo.processInfo.physicalMemory <= 8 * 1024 * 1024 * 1024
    private static let wall = DispatchSemaphore(value: smallMemory ? 1 : 2)
    private static let detail = DispatchSemaphore(value: 1)
    private static let maxHeader = 128 * 1024
    private static let maxOutput = 100 * 1024 * 1024
    static let isolationPixels = 64_000_000

    // A helper process doesn't inherit the user's intent from the GCD queue.
    // Scope it to the synchronous decode, including any nested RAW fallback.
    // Never elevate prefetch, EXIF or a concurrent window's background work.
    @TaskLocal static var priority: QualityOfService = .utility

    static func request<T>(visible: Bool, _ decode: () throws -> T) -> Result<T, Error> {
        $priority.withValue(visible ? .userInitiated : .utility) { Result(catching: decode) }
    }

    private struct Header: Codable {
        let width, height, stride, originalWidth, originalHeight, bytesRead: Int
        let reduced: Bool
        let metadata: PhotoMetadata?
    }

    /// Called once at process startup, before any work queues are started.
    public static func prepare() {
        let args = CommandLine.arguments
        if args.dropFirst().first == marker {
            guard args.count == 6, let edge = Int(args[2]), (1...MediaLimits.stripSide).contains(edge) else { _exit(1) }
            guard let format = PreviewFile.Format(rawValue: args[5]) else { _exit(1) }
            run(edge: edge, network: args[3] == "remote", thumbnail: args[4] == "tile", format: format)
        }
        executable = Bundle.main.executableURL
    }

    static func needsIsolation(_ properties: [CFString: Any], type: String?) -> Bool {
        guard let size = MediaLimits.dimensions(properties) else { return false }
        return type == "public.tiff" || size.width * size.height > isolationPixels
    }

    static func read(file: PreviewFile, edge: Int, network: Bool, thumbnail: Bool)
        throws -> (preview: DecodedPreview, bytesRead: Int) {
        guard let executable else { throw CocoaError(.fileReadUnknown) }
        let permit = thumbnail ? wall : detail
        let until = ProcessInfo.processInfo.systemUptime + (thumbnail ? 15 : 30)
        while permit.wait(timeout: .now() + 0.04) == .timedOut {
            try file.check()
            if ProcessInfo.processInfo.systemUptime >= until { throw MediaLimits.Limit.timedOut }
        }
        let admission = BoundedProcess.Admission(acquired: permit)
        defer { withExtendedLifetime(admission) {} }
        try file.check()
        let requested = min(MediaLimits.stripSide, max(1, edge))
        let args = [marker, String(requested), network ? "remote" : "local", thumbnail ? "tile" : "photo",
                    file.format.rawValue]
        let input = FileHandle(fileDescriptor: file.fd, closeOnDealloc: false)
        // A test host's injected XCTest bundle must not be loaded into the child.
        let environment = ProcessInfo.processInfo.environment.filter {
            ["HOME", "TMPDIR", "LANG", "PATH", "USER"].contains($0.key)
        }
        let result = try BoundedProcess.run(executable: executable, arguments: args, environment: environment,
            input: input, priority: priority, timeout: network ? (thumbnail ? 25 : 120) : (thumbnail ? 12 : 30),
            outputLimit: maxOutput, admission: admission, cancelled: { !file.needed() })
        try file.check()
        try validateExit(result.status)
        return try unpack(result.output, maximum: requested)
    }

    private enum ExitStatus: Int32 {
        case ok = 0, photo = 65, automatic, memory, io, readBudget
    }

    static func validateExit(_ code: Int32) throws {
        switch ExitStatus(rawValue: code) {
        case .ok: return
        case .photo: throw MediaLimits.Limit.photo
        case .automatic: throw MediaLimits.Limit.automatic
        case .memory: throw MediaLimits.Limit.memory
        case .io: throw POSIXError(.EIO)
        case .readBudget: throw MediaLimits.Limit.readBudget
        case nil: throw CocoaError(.fileReadCorruptFile)
        }
    }

    /// Validate the child response before forming a CGImage. Stride includes
    /// alignment padding but cannot describe a second image or an unbounded tail.
    static func unpack(_ output: Data, maximum: Int) throws -> (preview: DecodedPreview, bytesRead: Int) {
        guard output.count >= 4, output.count <= maxOutput else { throw CocoaError(.fileReadCorruptFile) }
        let length = output.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))) }
        guard (1...maxHeader).contains(length), length + 4 < output.count else { throw CocoaError(.fileReadCorruptFile) }
        let header = try PropertyListDecoder().decode(Header.self, from: output.dropFirst(4).prefix(length))
        let data = output.dropFirst(4 + length)
        guard MediaLimits.accepts(width: header.width, height: header.height, pixels: MediaLimits.previewPixels),
              max(header.width, header.height) <= maximum, header.bytesRead >= 0,
              MediaLimits.accepts(width: header.originalWidth, height: header.originalHeight),
              (header.width * 4 ... header.width * 4 + 256).contains(header.stride),
              header.stride * header.height == data.count, let provider = CGDataProvider(data: data as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let image = CGImage(width: header.width, height: header.height, bitsPerComponent: 8, bitsPerPixel: 32,
                   bytesPerRow: header.stride, space: space,
                   bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
                   provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { throw CocoaError(.fileReadCorruptFile) }
        let source = CGSize(width: header.originalWidth, height: header.originalHeight)
        return (DecodedPreview(image: image, isQuick: header.reduced, metadata: header.metadata,
                               sourcePixelSize: source), header.bytesRead)
    }

    private static func run(edge: Int, network: Bool, thumbnail: Bool, format: PreviewFile.Format) -> Never {
        // ImageIO may allocate much more scratch space than the requested
        // thumbnail. This watchdog lives in the helper and only exits itself.
        let budget: UInt64 = (smallMemory ? 1152 : 2048) * 1024 * 1024
        let watchdog = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
        watchdog.schedule(deadline: .now(), repeating: .milliseconds(30))
        watchdog.setEventHandler {
            if footprint() > budget { _exit(ExitStatus.memory.rawValue) }
            if getppid() == 1 { _exit(1) }
        }
        watchdog.resume()
        defer { watchdog.cancel() }
        do {
            let cap = MediaLimits.readByteLimit(network: network, thumbnail: thumbnail)
            let file = try PreviewFile(taking: dup(STDIN_FILENO), format: format, byteLimit: cap, needed: { true })
            let (frame, read) = try PreviewDecoder.readPrimary(file: file, edge: edge, network: network,
                                                              thumbnail: thumbnail)
            let image = frame.image
            guard let size = frame.sourcePixelSize, let pixels = image.dataProvider?.data else { _exit(1) }
            let header = Header(width: image.width, height: image.height, stride: image.bytesPerRow,
                originalWidth: Int(size.width), originalHeight: Int(size.height),
                bytesRead: read, reduced: frame.isQuick, metadata: frame.metadata)
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            let info = try encoder.encode(header)
            guard info.count <= maxHeader else { _exit(1) }
            let stream = FileHandle.standardOutput
            try withUnsafeBytes(of: UInt32(info.count).littleEndian) { try stream.write(contentsOf: Data($0)) }
            try stream.write(contentsOf: info)
            try stream.write(contentsOf: pixels as Data)
            _exit(0)
        } catch MediaLimits.Limit.photo { _exit(ExitStatus.photo.rawValue) }
        catch MediaLimits.Limit.automatic { _exit(ExitStatus.automatic.rawValue) }
        catch MediaLimits.Limit.readBudget { _exit(ExitStatus.readBudget.rawValue) }
        catch is POSIXError { _exit(ExitStatus.io.rawValue) }
        catch { _exit(1) }
    }

    private static func footprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : 0
    }
}
