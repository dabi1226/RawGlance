import Foundation
import Darwin

struct SSHFileRequest: Sendable {
    let path: String
    let size: Int64
    let ns: Int64
    let inode: UInt64

    init(relative: String, version: MediaVersion, exporting: Bool = false) throws {
        guard !relative.isEmpty, SSHLibrary.validRelativePath(relative),
              version.size >= 0, exporting || version.size > 0,
              exporting || version.size <= MediaLimits.photoBytes ||
                MediaKind.isNativelyPlayable(videoExtension: (relative as NSString).pathExtension),
              let ns = Int64(exactly: (version.modified * 1e9).rounded()) else {
            throw SSHLibraryError.unavailable
        }
        self.path = relative
        self.size = version.size
        self.ns = ns
        self.inode = version.fileID
    }
}

struct SSHLibraryReply {
    struct Header: Decodable {
        let id: Int
        let status: String
        let size: Int64?
        let ns: Int64?
        var count: Int? = nil
        var folder: SSHFolderID? = nil
        let ranges: [[Int]]?
        let offset: Int?
    }

    let header: Header
    let data: Data
    static let maxLength = ThumbnailDecoder.maximumBufferedSourceBytes + 128 * 1024

    func validate(for request: SSHFileRequest) throws {
        switch header.status {
        case "changed": throw SSHLibraryError.changed
        case "unavailable", "unsupported": throw SSHLibraryError.unavailable
        case "ok": break
        default: throw SSHLibraryError.protocolFailure
        }
        guard header.size == request.size, let stamp = header.ns else { throw SSHLibraryError.changed }
        let (delta, overflow) = stamp.subtractingReportingOverflow(request.ns)
        guard !overflow, (-999...999).contains(delta) else { throw SSHLibraryError.changed }
        guard data.count > 0 || request.size == 0, data.count <= Self.maxLength else { throw SSHLibraryError.protocolFailure }
    }
}

protocol SSHLibraryChannel: AnyObject {
    func stop()
    func preview(_ file: SSHFileRequest, edge: Int, needed: () -> Bool) throws -> SSHLibraryReply
    func list(_ path: String, limit: Int, sample: Bool, needed: () -> Bool, page: (Data) throws -> Void) throws -> SSHListingInfo
    func read(_ file: SSHFileRequest, start: Int, length: Int, needed: () -> Bool) throws -> Data
}

/// One connection, up to three tagged requests. The reader always drains
/// abandoned frames, so a recycled cell can never receive its predecessor's JPEG.
final class SSHProcessChannel: SSHLibraryChannel, @unchecked Sendable {
    private final class Pending {
        let done = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var replies = [Result<SSHLibraryReply, Error>]()
        private var received = 0
        let streaming: Bool
        init(streaming: Bool) { self.streaming = streaming }

        func complete(_ value: Result<SSHLibraryReply, Error>) {
            lock.withLock { replies.append(value) }
            done.signal()
        }

        func append(_ packet: SSHLibraryReply) throws {
            // Only the channel reader calls append. Bound the *entire*
            // directory, even if the peer never sends an end marker.
            received += packet.data.count
            guard streaming, packet.data.count >= 36, packet.data.count <= 132 * 1024,
                  received <= 64 * 1024 * 1024 else { throw SSHLibraryError.protocolFailure }
            complete(.success(packet))
        }

        func next() throws -> SSHLibraryReply {
            try lock.withLock { try replies.removeFirst().get() }
        }
    }

    private let task = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let writes = DispatchQueue(label: "RawGlance.ssh.requests", qos: .userInitiated)
    private let lock = NSLock()
    private var pending = [Int: Pending]()
    private var closed = false
    private var sequence = 0
    private let requestTimeout: TimeInterval
    private let slots = DispatchSemaphore(value: 3)

    static var helperURL: URL? {
        #if SWIFT_PACKAGE
        Bundle.module.url(forResource: "SSHLibraryHelper", withExtension: "py")
        #else
        Bundle.main.url(forResource: "SSHLibraryHelper", withExtension: "py")
        #endif
    }

    static func arguments(host: String, script: Data) throws -> [String] {
        guard SSHLibrary.validHost(host), !script.isEmpty, script.count < 64 * 1024 else {
            throw SSHLibraryError.host
        }
        // Only the bundled program enters the remote command. All paths,
        // including the root, travel as framed JSON on stdin.
        let program = "exec python3 -I -B -u -c 'import base64;exec(base64.b64decode(\"" +
            script.base64EncodedString() + "\"))'"
        let options = ["BatchMode=yes", "StrictHostKeyChecking=yes", "UpdateHostKeys=no",
                       "ConnectTimeout=4", "ConnectionAttempts=1", "ServerAliveInterval=5",
                       "ServerAliveCountMax=2", "ForwardAgent=no", "ForwardX11=no",
                       "ClearAllForwardings=yes", "PermitLocalCommand=no", "Compression=no",
                       "ControlMaster=no", "ControlPath=none", "RequestTTY=no"]
        return ["-T"] + options.flatMap { ["-o", $0] } + ["--", host, program]
    }

    static func connect(host: String, root: String, needed: () -> Bool) throws -> SSHProcessChannel {
        guard let url = helperURL, let script = try? Data(contentsOf: url) else { throw SSHLibraryError.helper }
        return try SSHProcessChannel(executable: URL(fileURLWithPath: "/usr/bin/ssh"),
                                     arguments: arguments(host: host, script: script),
                                     root: root, needed: needed)
    }

    init(executable: URL, arguments: [String], root: String, timeout: TimeInterval = 12,
         authorized: SSHFolderID? = nil, needed: () -> Bool) throws {
        requestTimeout = timeout
        guard needed() else { throw CancellationError() }
        guard SSHLibrary.normalizedRoot(root) == root else { throw SSHLibraryError.remotePath }
        task.executableURL = executable
        task.arguments = arguments
        task.standardInput = input
        task.standardOutput = output
        task.standardError = FileHandle.nullDevice
        guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
            throw SSHLibraryError.connection
        }
        do { try task.run() } catch { throw SSHLibraryError.connection }
        DispatchQueue.global(qos: .userInitiated).async { [self] in readReplies() }
        do {
            var hello: [String: Any] = ["root": root]
            if let authorized { hello["authorized"] = ["dev": authorized.dev, "ino": authorized.ino] }
            let packet = try exchange(hello, timeout: min(timeout, 7), needed: needed)
            if packet.header.status == "rootChanged" { throw SSHOrganizeError.rootChanged }
            if packet.header.status == "unavailable" { throw SSHLibraryError.unavailable }
            if packet.header.status == "unsupported-runtime" { throw SSHLibraryError.helper }
            guard packet.header.status == "ready", packet.data.isEmpty else { throw SSHLibraryError.protocolFailure }
        } catch {
            stop()
            throw error
        }
    }

    func preview(_ file: SSHFileRequest, edge: Int, needed: () -> Bool) throws -> SSHLibraryReply {
        guard (1...MediaLimits.previewSide).contains(edge) else { throw SSHLibraryError.unavailable }
        let packet = try exchange(["op": "preview", "path": file.path, "size": file.size, "ns": file.ns,
                                   "inode": file.inode, "edge": edge],
                                  timeout: requestTimeout, needed: needed)
        try packet.validate(for: file)
        return packet
    }

    func list(_ path: String, limit: Int, sample: Bool, needed: () -> Bool, page: (Data) throws -> Void) throws -> SSHListingInfo {
        guard SSHLibrary.validRelativePath(path), (0...32).contains(limit) else { throw SSHLibraryError.remotePath }
        return try withoutActuallyEscaping(page) { consume in
            let packet = try exchange(["op": "list", "path": path, "limit": limit, "sample": sample],
                                      timeout: max(requestTimeout, 60), needed: needed, page: consume)
            if packet.header.status == "changed" { throw SSHLibraryError.changed }
            if packet.header.status == "unavailable" { throw SSHLibraryError.unavailable }
            guard packet.header.status == "complete", let count = packet.header.count, count >= 0,
                  count <= 500_000, packet.data.isEmpty else { throw SSHLibraryError.protocolFailure }
            return SSHListingInfo(count: count, folder: packet.header.folder)
        }
    }

    func read(_ file: SSHFileRequest, start: Int, length: Int, needed: () -> Bool) throws -> Data {
        let empty = file.size == 0 && start == 0 && length == 0
        guard empty || (start >= 0 && start < file.size && (1...2*1024*1024).contains(length) &&
              length <= Int(file.size) - start) else { throw SSHLibraryError.protocolFailure }
        let packet = try exchange(["op": "read", "path": file.path, "size": file.size, "ns": file.ns,
                                   "inode": file.inode, "start": start, "length": length],
                                  timeout: requestTimeout, needed: needed)
        try packet.validate(for: file)
        guard packet.header.offset == start, packet.data.count == length else { throw SSHLibraryError.protocolFailure }
        return packet.data
    }

    func transaction(_ fields: [String: Any]) throws -> SSHLibraryReply {
        // Once sent, wait for the actual result even if cancellation arrives.
        try exchange(fields, timeout: 90, needed: { true })
    }

    private func exchange(_ fields: [String: Any], timeout: TimeInterval, needed: () -> Bool,
                          page: ((Data) throws -> Void)? = nil) throws -> SSHLibraryReply {
        // Three in-flight requests per library, including cancelled requests
        // whose final replies are still being drained by the reader.
        let deadline = DispatchTime.now() + timeout
        while slots.wait(timeout: .now() + .milliseconds(25)) == .timedOut {
            guard needed() else { throw CancellationError() }
            guard !lock.withLock({ closed }) else { throw SSHLibraryError.connection }
            guard DispatchTime.now() < deadline else { throw SSHLibraryError.timeout }
        }
        var registered = false
        defer { if !registered { slots.signal() } }
        guard needed() else { throw CancellationError() }
        let slot = Pending(streaming: page != nil)
        let id: Int = try lock.withLock {
            guard !closed else { throw SSHLibraryError.connection }
            // Jobs abandoned during fast scrolling still count until drained.
            guard pending.count < 3 else { throw SSHLibraryError.unavailable }
            let id = sequence
            sequence += 1
            pending[id] = slot
            return id
        }
        registered = true
        var fields = fields
        fields["id"] = id
        guard let json = try? JSONSerialization.data(withJSONObject: fields), json.count <= 32768 else {
            if lock.withLock({ pending.removeValue(forKey: id) }) != nil { slots.signal() }
            throw SSHLibraryError.protocolFailure
        }
        let message = withUnsafeBytes(of: UInt32(json.count).bigEndian) { Data($0) } + json
        writes.async { [self] in
            guard !lock.withLock({ closed }) else { return }
            do { try input.fileHandleForWriting.write(contentsOf: message) }
            catch { stop() }
        }
        // Also expire requests whose clients stopped waiting.
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) { [weak self] in
            self?.finish(.timeout, outstanding: id)
        }
        defer {
            if page != nil, lock.withLock({ pending[id] != nil }) {
                writes.async { [self] in
                    guard let data = try? JSONSerialization.data(withJSONObject: ["op": "cancel", "id": id]) else { return }
                    let frame = withUnsafeBytes(of: UInt32(data.count).bigEndian) { Data($0) } + data
                    try? input.fileHandleForWriting.write(contentsOf: frame)
                }
            }
        }
        while true {
            guard needed() else { throw CancellationError() }
            if slot.done.wait(timeout: .now() + .milliseconds(25)) == .timedOut { continue }
            guard needed() else { throw CancellationError() }
            let packet = try slot.next()
            if packet.header.status != "items" { return packet }
            try page?(packet.data)
        }
    }

    private func readReplies() {
        defer { try? output.fileHandleForReading.close() }
        do {
            while !lock.withLock({ closed }) {
                let header = try JSONDecoder().decode(SSHLibraryReply.Header.self, from: readFrame(limit: 16 * 1024))
                let payload = try readFrame(limit: SSHLibraryReply.maxLength)
                let packet = SSHLibraryReply(header: header, data: payload)
                if header.status == "items" {
                    guard let slot = lock.withLock({ pending[header.id] }) else { throw SSHLibraryError.protocolFailure }
                    try slot.append(packet)
                } else {
                    guard let slot = lock.withLock({ pending.removeValue(forKey: header.id) }) else {
                        throw SSHLibraryError.protocolFailure
                    }
                    slots.signal()
                    slot.complete(.success(packet))
                }
            }
        } catch {
            if !task.isRunning, task.terminationStatus == 127 { finish(.helper) }
            else { finish(error as? SSHLibraryError ?? .protocolFailure) }
        }
    }

    private func readFrame(limit: Int) throws -> Data {
        let count = try readBytes(4).withUnsafeBytes { Int(UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self))) }
        guard count <= limit else { throw SSHLibraryError.protocolFailure }
        return try readBytes(count)
    }

    private func readBytes(_ count: Int) throws -> Data {
        let fd = output.fileHandleForReading.fileDescriptor
        var bytes = Data(count: count)
        try bytes.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            var used = 0
            while used < count {
                guard !lock.withLock({ closed }) else { throw CancellationError() }
                var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let ready = poll(&p, 1, 250)
                if ready == 0 || (ready < 0 && errno == EINTR) { continue }
                guard ready > 0, let address = buffer.baseAddress else { throw SSHLibraryError.connection }
                let n = Darwin.read(fd, address.advanced(by: used), count - used)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw SSHLibraryError.connection }
                used += n
            }
        }
        return bytes
    }

    func stop() { finish(.connection) }

    private func finish(_ reason: SSHLibraryError, outstanding: Int? = nil) {
        let abandoned = lock.withLock { () -> [Pending]? in
            guard !closed, outstanding.map({ pending[$0] != nil }) ?? true else { return nil }
            closed = true
            defer { pending.removeAll() }
            return Array(pending.values)
        }
        guard let abandoned else { return }
        for slot in abandoned { slots.signal(); slot.complete(.failure(reason)) }
        writes.async { [input] in try? input.fileHandleForWriting.close() }
        let process = task
        DispatchQueue.global(qos: .utility).async {
            if process.isRunning { process.terminate() }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) {
                if process.isRunning, process.processIdentifier > 0 { kill(process.processIdentifier, SIGKILL) }
            }
        }
    }
}
