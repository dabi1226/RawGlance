import AppKit
import PhotoBrowserCore
import UniformTypeIdentifiers

/// How a file is drawn when its tile has no pixels of its own.
///
/// The wall and list share icons. Media use SF Symbols, documents use the
/// system icon for their type and an extension label.
enum MediaIcon {
    /// SF Symbol for a kind that has one. Always non-empty so a cell can fall back to it.
    static func symbolName(forKind kind: MediaKind) -> String {
        switch kind {
        case .image: return "photo"
        case .raw: return "camera.aperture"
        case .video: return "film"
        case .audio: return "waveform"
        case .other: return "doc"
        }
    }

    static func symbolName(for item: MediaItem) -> String {
        item.isDirectory ? "folder.fill" : symbolName(forKind: item.kind)
    }

    /// The system's icon for a file type, or `nil` for the media kinds that use a symbol.
    ///
    /// Derived from the extension alone: asking `NSWorkspace` for the icon of a *file* would stat
    /// every item on screen, and on a network volume that is a round trip per tile.
    static func documentIcon(forExtension ext: String) -> NSImage? {
        let key = ext.lowercased()
        if let hit = iconCache[key] { return hit }
        let type = key.isEmpty ? UTType.data : (UTType(filenameExtension: key) ?? .data)
        let icon = NSWorkspace.shared.icon(for: type)
        iconCache[key] = icon
        return icon
    }

    static func documentIcon(for item: MediaItem) -> NSImage? {
        guard prefersDocumentIcon(for: item) else { return nil }
        return documentIcon(forExtension: item.url.pathExtension)
    }

    /// True when this file is drawn with the system's icon rather than an SF Symbol: the kinds
    /// with no picture of their own, where the type itself is what the tile has to say.
    static func prefersDocumentIcon(for item: MediaItem) -> Bool {
        !item.isDirectory && (item.kind == .other || item.kind == .audio)
    }

    private static var iconCache: [String: NSImage] = [:]
    private static var symbolCache: [String: NSImage] = [:]

    /// The resting cell and its pinch preview must agree even when the
    /// item has no thumbnail. These lookups never ask for an individual file.
    static func gridIcon(for item: MediaItem) -> (image: NSImage?, tint: NSColor?) {
        if let icon = documentIcon(for: item) { return (icon, nil) }
        let name = symbolName(for: item)
        if symbolCache[name] == nil {
            symbolCache[name] = NSImage(systemSymbolName: name, accessibilityDescription: item.kind.localizedName)
        }
        return (symbolCache[name], item.isDirectory ? Theme.accent : Theme.secondaryText)
    }

    /// Text a tile prints under its icon: the file's own extension, so a wall of documents still
    /// says what each one is. `nil` when the kind shows a picture of itself instead.
    static func badgeText(for item: MediaItem) -> String? {
        guard !item.isDirectory else { return nil }
        // A video the system can open shows its poster and its length; one it cannot shows what it
        // is instead of pretending to be unreadable.
        if item.kind.hasPoster, !(item.kind == .video && !item.isNativelyPlayableVideo) { return nil }
        return badgeText(forKind: item.kind, fileExtension: item.url.pathExtension)
    }

    static func badgeText(forKind kind: MediaKind, fileExtension ext: String) -> String? {
        let upper = ext.uppercased()
        if !upper.isEmpty { return upper }
        return kind == .other ? L("文件") : kind.localizedName
    }
}

/// 缩放图层和系统拖动预览都脱离了原来的 NSImageView，必须把模板图标的颜色画进像素。
@MainActor
enum GridArtwork {
    static func dragPreview(for item: MediaItem, thumbnail: CGImage?, scale: CGFloat) -> NSImage? {
        if let thumbnail {
            let ratio = 96 / CGFloat(max(thumbnail.width, thumbnail.height))
            let size = NSSize(width: CGFloat(thumbnail.width) * ratio, height: CGFloat(thumbnail.height) * ratio)
            let image = NSImage(cgImage: thumbnail, size: size)
            guard item.isDirectory else { return image }
            // 拼贴保留圆角。只渲染手中这张，不借用选区、文件名或拖动源视图。
            guard let cover = bitmap(size: size, scale: scale, draw: { rect in
                NSBezierPath(roundedRect: rect, xRadius: 5, yRadius: 5).addClip()
                image.draw(in: rect)
            }) else { return image }
            return NSImage(cgImage: cover, size: size)
        }
        let icon = MediaIcon.gridIcon(for: item)
        let edge: CGFloat = MediaIcon.prefersDocumentIcon(for: item) ? 72 : 64
        guard let image = icon.image,
              let result = pixels(image, tint: icon.tint, edge: edge * scale) else { return nil }
        let size = NSSize(width: CGFloat(result.width) / scale, height: CGFloat(result.height) / scale)
        return NSImage(cgImage: result, size: size)
    }

    static func pixels(_ image: NSImage, tint: NSColor?, edge: CGFloat) -> CGImage? {
        let size = image.size
        let factor = edge / max(1, size.width, size.height)
        let target = CGSize(width: ceil(size.width * factor), height: ceil(size.height * factor))
        return bitmap(size: target, scale: 1) { rect in
            image.draw(in: rect)
            if let tint {
                tint.setFill()
                rect.fill(using: .sourceIn)
            }
        }
    }

    static func bitmap(size: CGSize, scale: CGFloat, draw: (CGRect) -> Void) -> CGImage? {
        guard let context = CGContext(data: nil, width: Int(ceil(size.width * scale)), height: Int(ceil(size.height * scale)),
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.scaleBy(x: scale, y: scale)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        draw(CGRect(origin: .zero, size: size))
        return context.makeImage()
    }
}
