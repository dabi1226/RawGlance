import CoreGraphics
import Foundation

/// Classic, contiguous, uncompressed, unsigned RGB TIFF only. For this layout
/// the entire raster need not be mapped just to learn its size. Other layouts,
/// tiled files and colour models are left to the system decoder.
enum StripTIFF {
    private struct Table {
        let file: PreviewFile
        let little: Bool
        let data: Data
        let fields: [Int: Int]

        init?(_ file: PreviewFile) throws {
            let header = try file.bytes(at: 0, count: 8)
            let little = header.starts(with: [73, 73, 42, 0])
            guard little || header.starts(with: [77, 77, 0, 42]) else { return nil }
            let offset = header.read32(4, little)
            guard offset >= 8 else { return nil }
            let count = try file.bytes(at: offset, count: 2).read16(0, little)
            guard (1...512).contains(count) else { return nil }
            let bytes = try file.bytes(at: offset + 2, count: count * 12)
            var fields = [Int: Int]()
            for p in stride(from: 0, to: bytes.count, by: 12) {
                let tag = bytes.read16(p, little)
                guard fields[tag] == nil else { return nil }
                fields[tag] = p
            }
            self.file = file
            self.little = little
            self.fields = fields
            data = bytes
        }

        func values(_ tag: Int, _ count: Int) throws -> [Int]? {
            guard let p = fields[tag], data.read32(p + 4, little) == count, count > 0,
                  count <= MediaLimits.photoSide else { return nil }
            let type = data.read16(p + 2, little)
            guard type == 3 || type == 4 else { return nil }
            let unit = type == 3 ? 2 : 4
            let length = count * unit
            let bytes = length <= 4 ? data.subdata(in: (p+8)..<(p+8+length))
                : try file.bytes(at: data.read32(p+8, little), count: length)
            return (0..<count).map { unit == 2 ? bytes.read16($0 * 2, little) : bytes.read32($0 * 4, little) }
        }

        func scalar(_ tag: Int, default fallback: Int = 0) throws -> Int {
            guard fields[tag] != nil else { return fallback }
            return try values(tag, 1)?.first ?? 0
        }

        func colorSpace() throws -> CGColorSpace? {
            if let p = fields[34675] {
                let length = data.read32(p+4, little)
                guard data.read16(p+2, little) == 7, (128...2_097_152).contains(length) else { return nil }
                let icc = try file.bytes(at: data.read32(p+8, little), count: length)
                guard let space = CGColorSpace(iccData: icc as CFData), space.model == .rgb else { return nil }
                return space
            }
            guard fields[301] == nil, fields[318] == nil, fields[319] == nil else { return nil }
            return CGColorSpace(name: CGColorSpace.sRGB)
        }
    }

    static func decode(_ file: PreviewFile, edge: Int, network: Bool, thumbnail: Bool) throws -> DecodedPreview? {
        guard let table = try Table(file), table.fields[50706] == nil, table.fields[324] == nil,
              table.fields[338] == nil, try table.scalar(259, default: 1) == 1,
              try table.scalar(262) == 2, try table.scalar(277) == 3,
              try table.scalar(284, default: 1) == 1, try table.scalar(266, default: 1) == 1,
              try table.scalar(317, default: 1) == 1, try table.scalar(254) == 0,
              let depths = try table.values(258, 3), depths == [8,8,8] || depths == [16,16,16] else { return nil }
        if table.fields[339] != nil, try table.values(339, 3) != [1,1,1] { return nil }
        let width = try table.scalar(256), height = try table.scalar(257)
        guard MediaLimits.accepts(width: width, height: height) else { throw MediaLimits.Limit.photo }
        let orientation = try table.scalar(274, default: 1)
        let strip = min(height, try table.scalar(278, default: height))
        guard (1...8).contains(orientation), strip > 0 else { return nil }
        let count = (height + strip - 1) / strip
        let bits = depths[0], pitch = width * 3 * (bits / 8)
        guard let offsets = try table.values(273, count), let lengths = try table.values(279, count),
              let first = offsets.first, first >= 8, pitch * height <= file.length - first else { return nil }
        for i in 0..<count {
            guard offsets[i] == first + i * strip * pitch,
                  lengths[i] == min(strip, height - i * strip) * pitch else { return nil }
        }
        guard let space = try table.colorSpace(), let display = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let source = CGSize(width: width, height: height)
        let edge = max(1, min(edge, PreviewDecoder.maximumEdge(for: source)))
        let scale = min(1, Double(edge) / Double(max(width, height)))
        let byteBudget = (thumbnail ? 6 : 64) * 1024 * 1024
        let sampled = network && pitch * height > byteBudget
        let rows = max(1, Int((Double(height) * scale).rounded()))
        let sampleLimit = min(height, thumbnail ? 128 : 768, byteBudget / pitch)
        let outH = sampled ? min(rows, sampleLimit) : rows
        let outW = max(1, Int((Double(width) * (outH < rows ? Double(outH) / Double(height) : scale)).rounded()))
        // On an extremely wide TIFF even *one output row* can span hundreds
        // of MiB of source pixels. Stage enough rows to bound every band, then
        // combine them. Give a one-pixel-high network thumbnail more than one
        // scanline too, within the same transfer and request limits.
        let bandLimit = max(1, 8 * 1024 * 1024 / pitch)
        let minimumBands = (height + bandLimit - 1) / bandLimit
        let stagedRows = sampled ? min(sampleLimit, max(outH, min(64, outH * 4)))
                                 : max(outH, minimumBands)
        func context(_ h: Int) -> CGContext? {
            CGContext(data: nil, width: outW, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                space: display, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        }
        guard MediaLimits.accepts(width: outW, height: stagedRows, pixels: MediaLimits.previewPixels),
              let bitmap = context(stagedRows)
        else { throw MediaLimits.Limit.memory }
        let format: CGBitmapInfo = bits == 8 ? [] : (table.little ? .byteOrder16Little : .byteOrder16Big)
        bitmap.interpolationQuality = .high
        // Local reads are sequential, one short band at a time. On SMB choose
        // evenly spaced scanlines for the overview, never an unbounded full read.
        let band = sampled ? 1 : max(1, bandLimit * stagedRows / height)
        for y in stride(from: 0, to: stagedRows, by: band) {
            try autoreleasepool {
                let end = min(stagedRows, y + band)
                let startRow = sampled ? (2 * y + 1) * height / (2 * stagedRows) : y * height / stagedRows
                let rowCount = sampled ? 1 : end * height / stagedRows - startRow
                let data = try file.bytes(at: first + pitch * startRow, count: pitch * rowCount)
                guard let provider = CGDataProvider(data: data as CFData),
                      let part = CGImage(width: width, height: rowCount, bitsPerComponent: bits, bitsPerPixel: bits * 3,
                          bytesPerRow: pitch, space: space, bitmapInfo: format, provider: provider, decode: nil,
                          shouldInterpolate: true, intent: .defaultIntent) else { throw CocoaError(.fileReadCorruptFile) }
                bitmap.draw(part, in: CGRect(x: 0, y: stagedRows - end, width: outW, height: end - y))
            }
        }
        guard var pixels = bitmap.makeImage() else { throw MediaLimits.Limit.memory }
        if stagedRows != outH {
            guard let scaled = context(outH) else { throw MediaLimits.Limit.memory }
            scaled.interpolationQuality = .high
            scaled.draw(pixels, in: CGRect(x: 0, y: 0, width: outW, height: outH))
            guard let combined = scaled.makeImage() else { throw MediaLimits.Limit.memory }
            pixels = combined
        }
        guard let oriented = RawPreviewExtractor.orient(pixels, exifOrientation: orientation) else { return nil }
        let size = orientation >= 5 ? CGSize(width: height, height: width) : source
        return DecodedPreview(image: oriented, isQuick: sampled, sourcePixelSize: size)
    }
}

private extension Data {
    func read16(_ pos: Int, _ little: Bool) -> Int {
        let value = withUnsafeBytes { $0.loadUnaligned(fromByteOffset: pos, as: UInt16.self) }
        return Int(little ? value.littleEndian : value.bigEndian)
    }
    func read32(_ pos: Int, _ little: Bool) -> Int {
        let value = withUnsafeBytes { $0.loadUnaligned(fromByteOffset: pos, as: UInt32.self) }
        return Int(little ? value.littleEndian : value.bigEndian)
    }
}
