import Foundation

/// ImageIO can report "complete" and return black/gray padding for a file
/// still being copied. Reject demonstrably incomplete containers, never dark
/// subject matter. This is a length check, not a general format validator.
enum ImageIntegrity {
    static func complete(_ data: Data) -> Bool {
        guard !data.isEmpty else { return false }
        if ThumbnailDecoder.isJPEG(data) {
            let end = data.withUnsafeBytes(lastJPEGEnd)
            return validJPEGEnd(end, length: data.count, header: data)
        }
        return consistent(data, length: data.count) { offset, count in
            let i = data.startIndex + offset
            return data.subdata(in: i..<(i + count))
        }
    }

    /// Returns the position just after EOI. Most files match on the first
    /// iteration. Camera files can contain padding or a motion clip after EOI.
    static func lastJPEGEnd(_ bytes: UnsafeRawBufferPointer) -> Int? {
        guard bytes.count >= 2 else { return nil }
        var end = bytes.count
        while end >= 2 {
            if bytes[end - 1] == 0xd9 && bytes[end - 2] == 0xff { return end }
            end -= 1
        }
        return nil
    }

    static func validJPEGEnd(_ end: Int?, length: Int, header: Data) -> Bool {
        guard let end else { return false }
        if end == length { return true }
        // The EOI of an EXIF thumbnail cannot establish a primary JPEG scan.
        let scan = ThumbnailDecoder.jpegHeaderLength(header)
        guard scan + 4 <= header.count, scan + 4 < end,
              header[header.startIndex + scan] == 0xff, header[header.startIndex + scan + 1] == 0xda
        else { return false }
        return true
    }

    static func consistent(_ head: Data, length: Int, read: (Int, Int) throws -> Data) rethrows -> Bool {
        if head.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) {
            guard length >= 20 else { return false }
            return try read(length - 12, 12).elementsEqual(MediaLimits.pngEnd)
        }
        if head.starts(with: [66, 77]) {
            guard head.count >= 14 else { return false }
            return head.withUnsafeBytes { raw in
                let size = UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 2, as: UInt32.self))
                let start = UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 10, as: UInt32.self))
                return size <= length && start < length
            }
        }
        guard head.dropFirst(4).starts(with: "ftyp".utf8) else { return true }

        // ISO BMFF (HEIC, AVIF). Only walk outer boxes and their declared
        // extents. A zero size runs through EOF. Do not load media payloads.
        var start = 0, probes = 0
        for _ in 0..<256 {
            let left = length - start
            guard left >= 8 else { return false }
            let count = min(left, 16)
            let header: Data
            if start + count <= head.count {
                let i = head.startIndex + start
                header = head[i..<(i+count)]
            } else {
                guard probes < 12 else { return true }
                probes += 1
                header = try read(start, count)
            }
            guard header.count == count else { return false }
            let span = header.withUnsafeBytes { raw -> Int? in
                let basic = UInt32(bigEndian: raw.loadUnaligned(as: UInt32.self))
                if basic == 0 { return left }
                if basic == 1 {
                    guard left >= 16 else { return nil }
                    let wide = UInt64(bigEndian: raw.loadUnaligned(fromByteOffset: 8, as: UInt64.self))
                    return wide >= 16 && wide <= UInt64(left) ? Int(wide) : nil
                }
                return basic >= 8 && basic <= left ? Int(basic) : nil
            }
            guard let span else { return false }
            start += span
            if start == length { return true }
        }
        return true
    }
}
