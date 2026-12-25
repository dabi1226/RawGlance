import AppKit
import PhotoBrowserCore

/// Only visible cells are drawn/decoded, even for directories containing many thousands of files.
final class FilmstripView: NSScrollView {
    /// Height the shell reserves for the strip, including its own padding.
    static let preferredHeight: CGFloat = 118
    /// The strip draws 92×66-point cells — 184×132 device pixels on a 2× display — so a file's own
    /// thumbnail is already the right size here, and it comes out of the header instead of the
    /// whole file. Without this, a camera JPEG in the strip costs a 13 MB read and a raw file 32 MB,
    /// which is what made switching photos at the bottom of the single-photo view so slow.
    let thumbnails: ThumbnailPipeline = {
        let pipeline = ThumbnailPipeline(
            maxPixelSize: ThumbnailTier.small.pixels,
            memoryBudget: max(64 * 1024 * 1024, ThumbnailMemoryStore.shared.budget / 8), diskCache: .shared,
            boundedDecode: { url, edge in
                if MediaKind(extension: url.pathExtension) == .video {
                    let poster = try VideoPosterStore.shared.poster(for: url, maxPixelSize: edge)
                    return ThumbnailResult(image: poster.image, source: .full, bytesRead: 0,
                        sourceDimensions: (Int(poster.info.pixelSize.width), Int(poster.info.pixelSize.height)))
                }
                return try ThumbnailDecoder.decode(url: url, maxPixelSize: edge, satisfies: edge)
            },
            quickDecode: { url, edge in
                guard MediaKind(extension: url.pathExtension) != .video else { return nil }
                return try ThumbnailDecoder.decodeQuickly(url: url, maxPixelSize: edge, minimumEdge: 96)
            },
            upgradesThumbnails: true
        )
        pipeline.cancellableBoundedDecode = { url, edge, knownSize, shouldContinue in
            if MediaKind(extension: url.pathExtension) == .video {
                let poster = try VideoPosterStore.shared.poster(for: url, maxPixelSize: edge)
                return ThumbnailResult(image: poster.image, source: .full, bytesRead: 0,
                    sourceDimensions: (Int(poster.info.pixelSize.width), Int(poster.info.pixelSize.height)))
            }
            return try ThumbnailDecoder.decode(url: url, maxPixelSize: edge,
                                               readBudget: ThumbnailDecoder.networkReadBudget,
                                               satisfies: edge, knownFileSize: knownSize,
                                               shouldContinue: shouldContinue)
        }
        pipeline.cancellableQuickDecode = { url, edge, knownSize, shouldContinue in
            guard MediaKind(extension: url.pathExtension) != .video else { return nil }
            return try ThumbnailDecoder.decodeQuickly(url: url, maxPixelSize: edge,
                                                      readBudget: ThumbnailDecoder.networkReadBudget,
                                                      minimumEdge: 96, knownFileSize: knownSize,
                                                      shouldContinue: shouldContinue)
        }
        return pipeline
    }()
    private let strip = ThumbnailDocumentView()
    var onSelect: ((Int) -> Void)?
    /// Right-click on a thumbnail, which selects the cell but never activates it.
    ///
    /// It is deliberately not `onSelect`: that one opens a folder when the cell holds one, so a
    /// right-click on a directory tile would navigate away instead of offering the menu for it —
    /// and the menu would then be built for a listing that no longer exists.
    var onRightClick: ((Int) -> Void)?
    /// Right-click on a thumbnail. `nil` means the click landed between cells.
    var onContextMenu: ((Int?, NSEvent) -> Void)?
    /// How a built menu is put in front of the user. Production pops it up; a test replaces this
    /// so the menu can be inspected without a modal run loop.
    var presentContextMenu: (NSMenu, NSEvent, NSView) -> Void = { menu, event, view in
        NSMenu.popUpContextMenu(menu, with: event, for: view)
    }
    private var refreshWork: DispatchWorkItem?
    private var selectionScheduled = false
    private var canLoad = false
    private(set) var selectedIndex: Int?
    var itemCount: Int { strip.files.count }
    var visibleIndices: [Int] { strip.indices(in: contentView.bounds) }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        drawsBackground = true
        backgroundColor = Theme.canvas
        hasHorizontalScroller = true
        hasVerticalScroller = false
        autohidesScrollers = true
        horizontalScrollElasticity = .allowed
        verticalScrollElasticity = .none
        documentView = strip
        strip.thumbnails = thumbnails
        strip.onSelect = { [weak self] in self?.onSelect?($0) }
        strip.onRightClick = { [weak self] in self?.onRightClick?($0) }
        strip.onContextMenu = { [weak self] index, event in self?.onContextMenu?(index, event) }
        contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled),
            name: NSView.boundsDidChangeNotification, object: contentView)
        thumbnails.onReady = { [weak self] index in
            guard let self else { return }
            self.strip.setNeedsDisplay(self.strip.cellFrame(at: index))
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    deinit { NotificationCenter.default.removeObserver(self) }

    /// A selection change never invalidates thumbnails or resets the scroll position.
    /// The owner invalidates only when the directory listing changes or is refreshed.
    func reset(files: [URL], invalidateCache: Bool = false, items: [MediaItem]? = nil) {
        guard invalidateCache || strip.files != files else { return }
        let sameDirectory = strip.files.first?.deletingLastPathComponent() == files.first?.deletingLastPathComponent()
        let previousOffset = contentView.bounds.origin
        refreshWork?.cancel()
        refreshWork = nil
        selectedIndex = nil
        strip.selectedIndex = nil
        strip.files = files
        strip.items = items ?? []
        strip.hoveredIndex = nil
        if let items { thumbnails.reset(items: items) }
        else { thumbnails.reset(files: files) }
        resizeDocument()
        scrollTo(x: sameDirectory ? previousOffset.x : 0)
        strip.needsDisplay = true
        scheduleVisibleThumbnails()
    }

    func setSelection(_ index: Int) {
        guard strip.files.indices.contains(index), selectedIndex != index else { return }
        let previous = selectedIndex
        selectedIndex = index
        strip.selectedIndex = index
        if let previous { strip.setNeedsDisplay(strip.cellFrame(at: previous)) }
        strip.setNeedsDisplay(strip.cellFrame(at: index))
        guard !selectionScheduled else { return }
        selectionScheduled = true
        // Resolve the latest selection after a burst of key events, with only enough
        // scrolling to reveal a clipped item. Visible selections stay where they are.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.selectionScheduled = false
            self.revealSelection()
            self.scheduleVisibleThumbnails()
        }
    }

    private func revealSelection() {
        guard let index = selectedIndex, strip.files.indices.contains(index) else { return }
        let cell = strip.cellFrame(at: index)
        let visible = contentView.bounds
        guard visible.width > 0 else { return }
        // 翻页时提前留出约两格前瞻视野，让当前照片平滑处于舒适阅读区，同时不破坏窄窗口下的边界约束。
        let lead = min(ThumbnailDocumentView.cellWidth * 1.8,
                       max(8, (visible.width - cell.width) / 2))
        if cell.minX < visible.minX + lead {
            scrollTo(x: cell.minX - lead)
        } else if cell.maxX > visible.maxX - lead {
            scrollTo(x: cell.maxX - visible.width + lead)
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        // 只跟随缩窄前仍可见的选择；用户已手动滚开的旧选择不应把视口拉回去。
        let keepSelectionVisible = newSize.width < frame.width && selectedCellFrame.map {
            $0.intersects(contentView.bounds)
        } == true
        super.setFrameSize(newSize)
        if keepSelectionVisible {
            tile()
            resizeDocument()
            revealSelection()
        }
    }

    func setLoadingAllowed(_ allowed: Bool) {
        guard canLoad != allowed else { return }
        canLoad = allowed
        if !allowed {
            refreshWork?.cancel()
            refreshWork = nil
            thumbnails.setPaused(true)
        } else { scheduleVisibleThumbnails() }
    }

    private var selectedCellFrame: NSRect? {
        selectedIndex.map { strip.cellFrame(at: $0) }
    }
    var selectedFrameForTesting: NSRect? { selectedCellFrame }

    override func layout() {
        super.layout()
        resizeDocument()
        scheduleVisibleThumbnails()
    }

    private func resizeDocument() {
        let size = NSSize(width: max(contentView.bounds.width, CGFloat(strip.files.count) * ThumbnailDocumentView.cellWidth + 16),
                          height: max(100, contentView.bounds.height))
        if strip.frame.size != size { strip.setFrameSize(size) }
    }

    @objc private func scrolled() { scheduleVisibleThumbnails() }

    private func scheduleVisibleThumbnails() {
        guard canLoad, !isHidden, bounds.height > 0, refreshWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.refreshWork = nil
            guard self.canLoad, !self.isHidden else { return }
            let visible = self.visibleIndices
            let margin = self.strip.indices(in: self.contentView.bounds.insetBy(dx: -216, dy: 0))
            self.thumbnails.request(indices: visible + margin)
            self.thumbnails.setPaused(false)
        }
        refreshWork = work
        // Coalesce layout and scroll notifications without pausing already-running work.
        DispatchQueue.main.async(execute: work)
    }

    private func scrollTo(x: CGFloat) {
        let limit = max(0, strip.bounds.width - contentView.bounds.width)
        contentView.scroll(to: NSPoint(x: min(limit, max(0, x)), y: 0))
        reflectScrolledClipView(contentView)
    }

    override func scrollWheel(with event: NSEvent) {
        let delta = abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) ? event.scrollingDeltaX : event.scrollingDeltaY
        scrollTo(x: contentView.bounds.minX - delta * (event.hasPreciseScrollingDeltas ? 1 : 24))
    }
}

/// The strip's own canvas: the cells are drawn, so the hit test and the click handling live here
/// too. Right-click behaves like a click that also opens the shared menu — the same reading the
/// grid and the wall use, straight from Finder.
private final class ThumbnailDocumentView: NSView {
    static let cellWidth: CGFloat = 108
    var files: [URL] = []
    var items: [MediaItem] = []
    var selectedIndex: Int?
    var hoveredIndex: Int? {
        didSet {
            guard hoveredIndex != oldValue else { return }
            if let oldValue, files.indices.contains(oldValue) { setNeedsDisplay(cellFrame(at: oldValue)) }
            if let hoveredIndex, files.indices.contains(hoveredIndex) {
                setNeedsDisplay(cellFrame(at: hoveredIndex))
                toolTip = files[hoveredIndex].lastPathComponent
            } else {
                toolTip = nil
            }
        }
    }
    weak var thumbnails: ThumbnailPipeline?
    var onSelect: ((Int) -> Void)?
    var onRightClick: ((Int) -> Void)?
    var onContextMenu: ((Int?, NSEvent) -> Void)?
    private var trackingAreaRef: NSTrackingArea?
    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingAreaRef { removeTrackingArea(trackingAreaRef) }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.mouseEnteredAndExited, .mouseMoved, .activeInActiveApp, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseMoved(with event: NSEvent) {
        hoveredIndex = index(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        hoveredIndex = nil
    }

    func cellFrame(at index: Int) -> NSRect {
        NSRect(x: 8 + CGFloat(index) * Self.cellWidth, y: 6, width: 100, height: 92)
    }

    func indices(in rect: NSRect) -> [Int] {
        guard !files.isEmpty else { return [] }
        let first = max(0, Int(floor((rect.minX - 8) / Self.cellWidth)))
        let last = min(files.count - 1, Int(floor((rect.maxX - 8) / Self.cellWidth)))
        return last >= first ? Array(first...last) : []
    }

    /// The cell under a point, or `nil` when the point falls in the gap between cells. The gap
    /// belongs to the strip, so a right-click there must not silently act on a neighbour.
    func index(at point: NSPoint) -> Int? {
        let index = Int(floor((point.x - 8) / Self.cellWidth))
        guard files.indices.contains(index), cellFrame(at: index).contains(point) else { return nil }
        return index
    }

    /// The strip fills itself with semantic colours, so it is redrawn when the appearance
    /// changes rather than keeping the colours of the mode it was drawn in.
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        Theme.canvas.setFill()
        dirtyRect.fill()

        // 顶部细分隔线，把画布与底部胶片带清晰隔开。
        if dirtyRect.minY <= 1 {
            Theme.separator.setFill()
            NSRect(x: dirtyRect.minX, y: 0, width: dirtyRect.width, height: 1).fill()
        }

        for index in indices(in: dirtyRect) {
            let cell = cellFrame(at: index)
            let isSelected = index == selectedIndex
            let isHovered = index == hoveredIndex && !isSelected

            if isSelected {
                NSColor.controlAccentColor.withAlphaComponent(0.12).setFill()
                NSBezierPath(roundedRect: cell, xRadius: 8, yRadius: 8).fill()
            } else if isHovered {
                NSColor.labelColor.withAlphaComponent(0.06).setFill()
                NSBezierPath(roundedRect: cell, xRadius: 8, yRadius: 8).fill()
            }

            let imageBox = NSRect(x: cell.minX + 6, y: cell.minY + 4, width: 88, height: 86)
            let item = items.indices.contains(index) ? items[index] : nil
            let isDirectory = item?.isDirectory == true

            if !isDirectory, let image = thumbnails?.preview(at: index)?.image {
                let scale = min(imageBox.width / CGFloat(image.width), imageBox.height / CGFloat(image.height))
                let size = NSSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
                let rect = NSRect(x: imageBox.midX - size.width / 2, y: imageBox.midY - size.height / 2,
                                  width: size.width, height: size.height)
                NSGraphicsContext.saveGraphicsState()
                let clip = NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6)
                clip.addClip()
                NSImage(cgImage: image, size: size).draw(in: rect, from: .zero, operation: .sourceOver,
                    fraction: 1, respectFlipped: true, hints: nil)
                if MediaKind(extension: files[index].pathExtension) == .video {
                    drawPlayGlyph(over: rect)
                }
                NSGraphicsContext.restoreGraphicsState()

                if isSelected {
                    let ring = NSBezierPath(roundedRect: rect.insetBy(dx: -1.25, dy: -1.25), xRadius: 7, yRadius: 7)
                    ring.lineWidth = 2.5
                    NSColor.controlAccentColor.setStroke()
                    ring.stroke()
                } else if isHovered {
                    let ring = NSBezierPath(roundedRect: rect.insetBy(dx: -0.5, dy: -0.5), xRadius: 6.5, yRadius: 6.5)
                    ring.lineWidth = 1
                    NSColor.secondaryLabelColor.withAlphaComponent(0.45).setStroke()
                    ring.stroke()
                }
            } else if isDirectory {
                drawFolderCell(name: item?.name ?? files[index].lastPathComponent,
                               in: imageBox, selected: isSelected)
            } else {
                let url = files[index]
                let kind = MediaKind(extension: url.pathExtension)
                if kind == .other || kind == .audio,
                   let icon = MediaIcon.documentIcon(forExtension: url.pathExtension) {
                    drawDocumentIcon(icon, in: imageBox)
                } else if thumbnails?.hasFailed(at: index) == true && (kind == .image || kind == .raw) {
                    ("无法读取" as NSString).draw(in: imageBox.insetBy(dx: 12, dy: 24), withAttributes: [
                        .font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor])
                } else {
                    drawSymbol(MediaIcon.symbolName(forKind: kind), in: imageBox)
                }
                if isSelected {
                    let ring = NSBezierPath(roundedRect: cell.insetBy(dx: 1.5, dy: 1.5), xRadius: 7, yRadius: 7)
                    ring.lineWidth = 2.5
                    NSColor.controlAccentColor.setStroke()
                    ring.stroke()
                }
            }
        }
    }

    private func drawFolderCell(name: String, in box: NSRect, selected: Bool) {
        if let symbol = NSImage(systemSymbolName: "folder.fill", accessibilityDescription: name) {
            let config = NSImage.SymbolConfiguration(pointSize: 34, weight: .regular)
                .applying(NSImage.SymbolConfiguration(paletteColors: [Theme.accent]))
            if let tinted = symbol.withSymbolConfiguration(config) {
                let size = tinted.size
                let rect = NSRect(x: box.midX - size.width / 2, y: box.minY + 12,
                                  width: size.width, height: size.height)
                tinted.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            }
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byTruncatingMiddle
        let textRect = NSRect(x: box.minX, y: box.maxY - 22, width: box.width, height: 16)
        (name as NSString).draw(in: textRect, withAttributes: [
            .font: NSFont.systemFont(ofSize: 10.5, weight: selected ? .semibold : .regular),
            .foregroundColor: selected ? Theme.primaryText : NSColor.secondaryLabelColor,
            .paragraphStyle: paragraph
        ])
    }

    /// 没有画面的格子画系统类型图标（PDF、压缩包、脚本…），和缩略图墙、列表是同一套。
    private func drawDocumentIcon(_ icon: NSImage, in box: NSRect) {
        let side = min(46, box.height - 22)
        let rect = NSRect(x: box.midX - side / 2, y: box.midY - side / 2 - 4, width: side, height: side)
        icon.size = rect.size
        icon.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }

    /// 媒体类型画 SF Symbol：和墙上、列表里是同一个符号。
    private func drawSymbol(_ name: String, in box: NSRect) {
        guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return }
        let side = min(38, box.height - 30)
        // 调色板配置是让 SF Symbol 在自绘里带上颜色的那一种做法：普通 draw 不会给模板图上色。
        let config = NSImage.SymbolConfiguration(pointSize: side, weight: .regular)
            .applying(NSImage.SymbolConfiguration(paletteColors: [NSColor.tertiaryLabelColor]))
        guard let image = symbol.withSymbolConfiguration(config) else { return }
        let size = image.size
        let rect = NSRect(x: box.midX - size.width / 2, y: box.midY - size.height / 2 - 4,
                          width: size.width, height: size.height)
        image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }

    /// 视频格子角上的一枚小播放标：画面是真实的一帧，但它点下去会播。
    private func drawPlayGlyph(over rect: NSRect) {
        let box = NSRect(x: rect.minX + 4, y: max(rect.minY + 4, rect.maxY - 20), width: 26, height: 16)
        guard box.maxY <= rect.maxY else { return }
        NSColor.black.withAlphaComponent(0.6).setFill()
        NSBezierPath(roundedRect: box, xRadius: 4, yRadius: 4).fill()
        let triangle = NSBezierPath()
        let center = NSPoint(x: box.midX, y: box.midY)
        triangle.move(to: NSPoint(x: center.x - 3, y: center.y - 4.5))
        triangle.line(to: NSPoint(x: center.x + 4.5, y: center.y))
        triangle.line(to: NSPoint(x: center.x - 3, y: center.y + 4.5))
        triangle.close()
        NSColor.white.setFill()
        triangle.fill()
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let index = Int(floor((point.x - 8) / Self.cellWidth))
        if files.indices.contains(index), cellFrame(at: index).contains(point) { onSelect?(index) }
    }

    override func rightMouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let index = index(at: point)
        // A right-click on a cell selects it first, so the menu in front of the user is the menu
        // for the photo they pointed at. It does not activate it: opening a folder from a menu
        // click would take the wall away from under the menu.
        if let index { onRightClick?(index) }
        onContextMenu?(index, event)
    }

    override func accessibilityRole() -> NSAccessibility.Role? { .list }
    override func accessibilityLabel() -> String? { "照片缩略图，左右滚动，单击跳转" }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityChildren() -> [Any]? {
        indices(in: visibleRect).map { index in
            let element = ThumbnailAccessibilityElement()
            element.setAccessibilityRole(.button)
            element.setAccessibilityLabel("\(index + 1) · \(files[index].lastPathComponent)\(selectedIndex == index ? "，已选择" : "")")
            element.setAccessibilityParent(self)
            if let window { element.setAccessibilityFrame(window.convertToScreen(convert(cellFrame(at: index), to: nil))) }
            element.action = { [weak self] in self?.onSelect?(index) }
            return element
        }
    }
}

private final class ThumbnailAccessibilityElement: NSAccessibilityElement {
    var action: (() -> Void)?
    override func accessibilityPerformPress() -> Bool { action?(); return true }
}
