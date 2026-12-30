import CoreGraphics
import Foundation
import ImageIO
import Darwin

/// A bounded window into a tiled, uncropped, upright LinearRaw DNG 1.7.
/// Keep its color profile, black levels and calibration for ImageIO. Individual
/// JPEG XL sensor tiles are *not* display RGB. Unsupported layouts use the
/// embedded rendered preview. All offset changes are confined to temporary Data.
public final class DNGDetail {
    public struct Patch {
        public let image: CGImage
        /// Top-left origin in the original sensor raster, including the clipped edge tiles.
        public let pixels: CGRect
        public let bytesRead: Int
    }

    public let size: CGSize
    private let header: Data
    private let primary: Plane
    private let overview: Plane?
    private let sourceLength: Int
    private let subIFD: Int
    var retainedBytes: Int { header.count + primary.tiles.count * MemoryLayout<Range<Int>>.stride }

    private struct Table {
        let start: Int
        let fields: [Int: Int]

        init?(_ head: Data, at offset: Int) {
            guard offset >= 8, offset < head.count - 6 else { return nil }
            let count = head.u16(offset)
            guard (1...256).contains(count), offset + count * 12 + 6 <= head.count else { return nil }
            var result: [Int: Int] = [:]
            for i in 0..<count {
                let field = offset + 2 + i * 12
                let tag = head.u16(field)
                guard result[tag] == nil else { return nil }
                result[tag] = field
            }
            start = offset
            fields = result
        }

        func payload(_ tag: Int, _ type: Int, _ count: Int, in head: Data) -> Int? {
            guard let field = fields[tag], head.u16(field + 2) == type, head.u32(field + 4) == count,
                  (1...16_384).contains(count) else { return nil }
            let length = count * (type == 3 ? 2 : type == 5 ? 8 : 4)
            let offset = length <= 4 ? field + 8 : head.u32(field + 8)
            return offset >= 8 && offset + length <= head.count ? offset : nil
        }

        func scalar(_ tag: Int, in head: Data) -> Int? {
            if let p = payload(tag, 4, 1, in: head) { return head.u32(p) }
            if let p = payload(tag, 3, 1, in: head) { return head.u16(p) }
            return nil
        }
    }

    private struct Plane {
        let table: Table
        let w, h, tw, th, columns: Int
        let tiles: [Range<Int>]
        let offsets, lengths: Int
        let crop: Int?

        init?(_ head: Data, _ table: Table, length: Int) {
            guard table.scalar(259, in: head) == 52546, table.scalar(262, in: head) == 34892,
                  table.scalar(277, in: head) == 3, (table.scalar(284, in: head) ?? 1) == 1,
                  (table.scalar(274, in: head) ?? 1) == 1,
                  let bits = table.payload(258, 3, 3, in: head),
                  (0..<3).allSatisfy({ head.u16(bits + 2 * $0) == 16 }),
                  let wPos = table.payload(256, 4, 1, in: head),
                  let hPos = table.payload(257, 4, 1, in: head),
                  let tw = table.scalar(322, in: head), let th = table.scalar(323, in: head),
                  (16...2048).contains(tw), (16...2048).contains(th),
                  table.fields[50829] == nil, table.fields[273] == nil, table.fields[330] == nil
            else { return nil }
            let w = head.u32(wPos), h = head.u32(hPos)
            guard MediaLimits.accepts(width: w, height: h) else { return nil }
            let columns = (w + tw - 1) / tw
            let count = columns * ((h + th - 1) / th)
            guard count > 1, let offsets = table.payload(324, 4, count, in: head),
                  let lengths = table.payload(325, 4, count, in: head) else { return nil }
            func pair(_ tag: Int, _ x: Int, _ y: Int) -> Int? {
                guard let p = table.payload(tag, 5, 2, in: head),
                      head.u32(p) == x, head.u32(p + 4) == 1,
                      head.u32(p + 8) == y, head.u32(p + 12) == 1 else { return nil }
                return p
            }
            let crop = pair(50720, w, h)
            if table.fields[50720] != nil && crop == nil { return nil }
            if table.fields[50719] != nil && pair(50719, 0, 0) == nil { return nil }
            if table.fields[50718] != nil && pair(50718, 1, 1) == nil { return nil }
            var tiles = [Range<Int>]()
            for i in 0..<count {
                let start = head.u32(offsets + 4 * i), bytes = head.u32(lengths + 4 * i)
                guard start >= (tiles.last?.upperBound ?? 8), bytes > 0,
                      bytes <= 16 * 1024 * 1024, start + bytes <= length else { return nil }
                tiles.append(start..<(start + bytes))
            }
            self.table = table
            self.w = w; self.h = h; self.tw = tw; self.th = th; self.columns = columns
            self.offsets = offsets; self.lengths = lengths
            self.tiles = tiles
            self.crop = crop
        }
    }

    init?(head: Data, length: Int, sensor: CGSize) {
        guard head.count >= 16, head.starts(with: [0x49, 0x49, 42, 0]),
              let root = Table(head, at: head.u32(4)), root.scalar(274, in: head) == 1,
              let version = root.fields[50706], head.u16(version+2) == 1, head.u32(version+4) == 4,
              head[version+8] == 1, head[version+9] >= 7,
              let sub = root.fields[330], (2...8).contains(head.u32(sub+4)),
              let children = root.payload(330, 4, head.u32(sub+4), in: head),
              let strip = root.scalar(273, in: head), let stripBytes = root.scalar(279, in: head),
              strip >= 8, strip + stripBytes <= head.count, root.scalar(259, in: head) == 7,
              let width = root.scalar(256, in: head), let height = root.scalar(257, in: head),
              MediaLimits.accepts(width: width, height: height, pixels: 4_000_000)
        else { return nil }
        var raw: Plane?, small: Plane?
        for i in 0..<head.u32(sub+4) {
            guard let t = Table(head, at: head.u32(children + 4 * i)),
                  t.payload(254, 4, 1, in: head) != nil, let plane = Plane(head, t, length: length) else { continue }
            if t.scalar(254, in: head) == 0 {
                guard raw == nil, sensor.width == CGFloat(plane.w), sensor.height == CGFloat(plane.h) else { return nil }
                raw = plane
            } else if t.scalar(254, in: head) == 1, plane.w * plane.h <= 4_000_000,
                      abs(CGFloat(plane.w) * sensor.height / sensor.width - CGFloat(plane.h)) <= 1,
                      let last = plane.tiles.last, last.upperBound <= head.count, max(plane.w, plane.h) > 1024,
                      plane.w > (small?.w ?? 0) {
                small = plane
            }
        }
        guard let raw else { return nil }
        // An XMP packet at EOF would make the small in-memory container invalid.
        // Omit it, never seek to it or change a byte in the user's file.
        var data = head
        if let field = root.fields[700] {
            let end = root.start + 2 + root.fields.count * 12 + 4
            data.replaceSubrange(field..<(end-12), with: head[(field+12)..<end])
            data.put16(root.fields.count-1, at: root.start)
        }
        let subIFD = sub - ((root.fields[700] ?? Int.max) < sub ? 12 : 0)
        data.put32(1, at: subIFD+4)
        self.subIFD = subIFD
        self.header = data
        self.primary = raw
        self.overview = small
        self.sourceLength = length
        self.size = sensor
    }

    private func render(_ data: Data, width: Int, height: Int, edge: Int) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetType(src) as String? == "com.adobe.raw-image",
              let dimensions = MediaLimits.dimensions(CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]),
              dimensions.width == width, dimensions.height == height else { return nil }
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                       kCGImageSourceCreateThumbnailWithTransform: true,
                       kCGImageSourceThumbnailMaxPixelSize: edge,
                       kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        guard let image = CGImageSourceCreateThumbnailAtIndex(src, 0, options),
              max(image.width, image.height) >= min(edge, max(width, height)) - 1 else { return nil }
        return try? PreviewDecoder.resize(image: image, maxPixelSize: edge).image
    }

    func overviewImage(edge: Int) -> CGImage? {
        guard let plane = overview, let type = plane.table.fields[254] else { return nil }
        var data = header
        data.put32(plane.table.start, at: subIFD+8)
        data.put32(0, at: type+8)
        return render(data, width: plane.w, height: plane.h, edge: min(edge, max(plane.w, plane.h)))
    }

    /// Choose a bounded tile-aligned rectangle around the observation point. The final
    /// tile in each row/column can extend past the image and must be cropped exactly.
    public func region(around visible: CGRect) -> CGRect? {
        guard [visible.minX, visible.minY, visible.width, visible.height].allSatisfy(\.isFinite) else { return nil }
        let area = visible.intersection(CGRect(origin: .zero, size: size))
        guard !area.isNull, area.width > 0, area.height > 0 else { return nil }
        let p = primary
        let rows = p.tiles.count / p.columns
        let budget = ProcessInfo.processInfo.physicalMemory <= 8 * 1024 * 1024 * 1024 ? 4_000_000 : 8_000_000
        let maxTiles = min(96, budget / (p.tw * p.th))
        guard maxTiles >= 2 else { return nil }
        let aspect = min(16, max(1.0/16, area.width / area.height))
        let across = min(p.columns, maxTiles, max(1, Int(sqrt(CGFloat(maxTiles) * aspect * CGFloat(p.th) / CGFloat(p.tw)))))
        let down = min(rows, maxTiles / across)
        func interval(_ center: CGFloat, _ pitch: Int, _ span: Int, _ count: Int, _ limit: Int) -> Range<Int> {
            let first = min(count-span, max(0, Int((center / CGFloat(pitch) - CGFloat(span)/2).rounded())))
            return (first*pitch)..<min(limit, (first+span)*pitch)
        }
        let x = interval(area.midX, p.tw, across, p.columns, p.w)
        let y = interval(area.midY, p.th, down, rows, p.h)
        return CGRect(x: x.lowerBound, y: y.lowerBound, width: x.count, height: y.count)
    }

    public func read(_ item: MediaItem, around visible: CGRect, shouldContinue: () -> Bool) throws -> Patch? {
        guard let region = region(around: visible), shouldContinue() else { return nil }
        if item.url.isSSHLibrary {
            guard item.size == sourceLength else { return nil }
            return try readPatch(region, matches: shouldContinue) { start, end in
                try SSHLibraryStore.shared.read(item, range: start..<end, needed: shouldContinue)
            }
        }
        guard item.url.isFileURL else { return nil }
        let fd = open(item.url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        _ = fcntl(fd, F_RDAHEAD, 0)
        func matches() -> Bool {
            var st = stat()
            guard shouldContinue(), fstat(fd, &st) == 0, st.st_size == sourceLength,
                  st.st_mode & S_IFMT == S_IFREG else { return false }
            return item.version.matches(MediaVersion(size: st.st_size,
                modified: Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec)/1e9, fileID: st.st_ino))
        }
        guard matches() else { return nil }
        let patch = try readPatch(region, matches: matches) { start, end in
            try ThumbnailDecoder.readChunked(fd: fd, offset: start, limit: end - start,
                                             chunkSize: 128 * 1024, shouldContinue: shouldContinue)
        }
        guard patch != nil, item.version.matches(ThumbnailCache.stamp(of: item.url)) else { return nil }
        return patch
    }

    private func readPatch(_ region: CGRect, matches: () -> Bool,
                           rowBytes: (Int, Int) throws -> Data) throws -> Patch? {
        let p = primary, x = Int(region.minX)/p.tw, y = Int(region.minY)/p.th
        let cols = (Int(region.width) + p.tw - 1) / p.tw
        let rows = (Int(region.height) + p.th - 1) / p.th
        guard cols * rows > 1, cols * rows <= p.tiles.count,
              let width = p.table.fields[256], let height = p.table.fields[257],
              let offsets = p.table.fields[324], let lengths = p.table.fields[325] else { return nil }
        var output = header
        output.put32(p.table.start, at: subIFD+8)
        output.put32(Int(region.width), at: width+8)
        output.put32(Int(region.height), at: height+8)
        if let crop = p.crop {
            output.put32(Int(region.width), at: crop)
            output.put32(Int(region.height), at: crop+8)
        }
        output.put32(cols*rows, at: offsets+4)
        output.put32(cols*rows, at: lengths+4)
        var bytesRead = 0
        for j in 0..<rows {
            let first = (j+y)*p.columns + x
            guard first >= 0, first+cols <= p.tiles.count else { return nil }
            let start = p.tiles[first].lowerBound, end = p.tiles[first+cols-1].upperBound
            guard end - start <= 16 * 1024 * 1024 - bytesRead else { return nil }
            let row = try rowBytes(start, end)
            guard row.count == end - start, matches() else { return nil }
            for i in 0..<cols {
                let source = p.tiles[first+i], index = j*cols + i
                if output.count % 2 != 0 { output.append(0) }
                output.put32(output.count, at: p.offsets+index*4)
                output.put32(source.count, at: p.lengths+index*4)
                output.append(row[(source.lowerBound-start)..<(source.upperBound-start)])
            }
            bytesRead += row.count
        }
        guard matches(), let image = render(output, width: Int(region.width), height: Int(region.height),
                                          edge: Int(max(region.width, region.height))),
              image.width == Int(region.width), image.height == Int(region.height), matches() else { return nil }
        return Patch(image: image, pixels: region, bytesRead: bytesRead)
    }
}

private extension Data {
    func u16(_ pos: Int) -> Int { withUnsafeBytes { Int(UInt16(littleEndian: $0.loadUnaligned(fromByteOffset: pos, as: UInt16.self))) } }
    func u32(_ pos: Int) -> Int { withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: pos, as: UInt32.self))) } }
    mutating func put16(_ value: Int, at pos: Int) {
        Swift.withUnsafeBytes(of: UInt16(value).littleEndian) { replaceSubrange(pos..<(pos+2), with: $0) }
    }
    mutating func put32(_ value: Int, at pos: Int) {
        Swift.withUnsafeBytes(of: UInt32(value).littleEndian) { replaceSubrange(pos..<(pos+4), with: $0) }
    }
}
