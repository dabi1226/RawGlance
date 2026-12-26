import PhotoBrowserCore
import AppKit
import QuartzCore
import AVFoundation

final class ImageCanvas: AppearanceAwareView, NSDraggingSource {
    var onStep: ((Int) -> Void)?
    var onJump: ((Bool) -> Void)?
    var onResize: (() -> Void)?
    var onPlayback: (() -> Void)?
    var onExit: (() -> Void)?
    var onZoomChanged: (() -> Void)?
    private let imageLayer = CALayer()
    private let videoLayer = AVPlayerLayer()
    private var videoSize: CGSize?
    private var previousBounds = CGRect.zero
    private var contentSize: CGSize? {
        videoSize ?? displayedImage.map { CGSize(width: $0.width, height: $0.height) }
    }
    /// 归一化的观察中心（0…1）。窗口尺寸变化时用它保持“看的是同一块画面”，也是大图
    /// 换尺寸后是否真的没跳的断言依据（`RefinementTests` 用它验证中心不动）。
    var observationCenter: CGPoint {
        let frame = imageLayer.frame
        guard frame.width > 0, frame.height > 0 else { return CGPoint(x: 0.5, y: 0.5) }
        return CGPoint(x: (bounds.midX - frame.minX) / frame.width,
                       y: (bounds.midY - frame.minY) / frame.height)
    }
    private(set) var displayedImage: CGImage?
    private(set) var zoom: CGFloat = 1
    private(set) var pan = CGPoint.zero
    private var mouseStart: CGPoint?
    private var lastMouse: CGPoint?
    private var didDrag = false
    private var doubleClick = false
    private var swipeDistance: CGFloat = 0
    private var swipeDidNavigate = false
    private var lastScrollTime: TimeInterval = 0
    /// URL of the photo on screen, so a drag carries the file rather than a bitmap.
    var displayedURL: URL?
    private var isDraggingFile = false
    var imageFrame: CGRect { imageLayer.frame }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        // A semantic colour, re-applied when the system switches appearance: the layer holds a
        // CGColor snapshot, so a one-time assignment would freeze the mode it was set in.
        fillColor = Theme.canvas
        layer?.masksToBounds = true
        imageLayer.contentsGravity = .resizeAspect
        imageLayer.minificationFilter = .trilinear
        imageLayer.magnificationFilter = .linear
        layer?.addSublayer(imageLayer)
        videoLayer.videoGravity = .resizeAspect
        videoLayer.isHidden = true
        layer?.addSublayer(videoLayer)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel(L("照片预览，方向键翻页，滚轮或双指捏合缩放"))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func display(_ image: CGImage?, name: String? = nil, resetTransform: Bool = true, url: URL? = nil) {
        videoLayer.player = nil; videoLayer.isHidden = true; videoSize = nil
        displayedImage = image
        displayedURL = image == nil ? nil : url ?? displayedURL
        if resetTransform { zoom = 1; pan = .zero }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.contents = image
        positionImage()
        CATransaction.commit()
        if let name { setAccessibilityLabel(name) }
        onZoomChanged?()
    }

    func displayVideo(player: AVPlayer, size: CGSize, url: URL) {
        let changed = displayedURL != url
        displayedImage = nil; imageLayer.contents = nil
        videoSize = size; displayedURL = url
        videoLayer.player = player; videoLayer.isHidden = false
        if changed { zoom = 1; pan = .zero }
        updateTransform()
    }

    override func layout() {
        super.layout()
        updateTransform()
        onResize?()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        onResize?()
    }

    private func positionImage() {
        imageLayer.contentsScale = window?.backingScaleFactor ?? 2
        guard let content = contentSize, content.width > 0, content.height > 0 else {
            imageLayer.frame = bounds; previousBounds = bounds; return
        }
        let fit = min(bounds.width / content.width, bounds.height / content.height)
        if previousBounds.size != bounds.size, previousBounds.width > 0, previousBounds.height > 0 {
            let oldFit = min(previousBounds.width / content.width, previousBounds.height / content.height)
            if oldFit > 0 { pan.x *= fit / oldFit; pan.y *= fit / oldFit }
        }
        previousBounds = bounds
        let size = CGSize(width: content.width * fit * zoom, height: content.height * fit * zoom)
        let limitX = max(0, (size.width - bounds.width) / 2)
        let limitY = max(0, (size.height - bounds.height) / 2)
        pan.x = min(limitX, max(-limitX, pan.x))
        pan.y = min(limitY, max(-limitY, pan.y))
        imageLayer.frame = CGRect(x: (bounds.width - size.width) / 2 + pan.x,
            y: (bounds.height - size.height) / 2 + pan.y, width: size.width, height: size.height)
        videoLayer.frame = imageLayer.frame
    }

    private func updateTransform() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        positionImage()
        CATransaction.commit()
    }

    func setZoom(_ value: CGFloat, anchor: CGPoint? = nil) {
        guard contentSize != nil, value.isFinite else { return }
        let newZoom = min(8, max(1, value))
        let point = anchor ?? CGPoint(x: bounds.midX, y: bounds.midY)
        let factor = newZoom / zoom
        pan = CGPoint(x: (point.x - bounds.midX) * (1 - factor) + pan.x * factor,
                      y: (point.y - bounds.midY) * (1 - factor) + pan.y * factor)
        zoom = newZoom
        if zoom == 1 { pan = .zero }
        updateTransform()
        onZoomChanged?()
    }

    func moveImage(dx: CGFloat, dy: CGFloat) {
        guard zoom > 1 else { return }
        pan.x += dx
        pan.y += dy
        updateTransform()
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        mouseStart = convert(event.locationInWindow, from: nil)
        lastMouse = mouseStart
        didDrag = false
        doubleClick = event.clickCount == 2
    }

    /// A drag either pans the zoomed image or, at fit, hands the file to whatever accepts a
    /// drop — Finder, another app, or the 「照片」window, which imports it.
    override func mouseDragged(with event: NSEvent) {
        guard let start = mouseStart, let previous = lastMouse, !isDraggingFile else { return }
        let point = convert(event.locationInWindow, from: nil)
        let travelled = hypot(point.x - start.x, point.y - start.y)
        if travelled > 12, zoom == 1, let url = displayedURL {
            isDraggingFile = true
            let item = NSDraggingItem(pasteboardWriter: url as NSURL)
            let side: CGFloat = 72
            item.setDraggingFrame(NSRect(x: point.x - side / 2, y: point.y - side / 2, width: side, height: side),
                contents: displayedImage.map { NSImage(cgImage: $0, size: NSSize(width: side, height: side)) })
            beginDraggingSession(with: [item], event: event, source: self)
            mouseStart = nil
            lastMouse = nil
            didDrag = false
            return
        }
        if travelled > 4 { didDrag = true }
        if didDrag { moveImage(dx: point.x - previous.x, dy: point.y - previous.y) }
        lastMouse = point
    }

    override func mouseUp(with event: NSEvent) {
        // Only accept a complete click that began on this canvas. The mouse-up
        // from the double-click that opened the detail must never close it again.
        let shouldExit = doubleClick && mouseStart != nil && !didDrag && !isDraggingFile
        mouseStart = nil
        lastMouse = nil
        didDrag = false
        doubleClick = false
        if shouldExit { onExit?() }
    }

    override func scrollWheel(with event: NSEvent) {
        handleScroll(dx: event.scrollingDeltaX, dy: event.scrollingDeltaY,
            precise: event.hasPreciseScrollingDeltas, phase: event.phase, momentum: event.momentumPhase,
            timestamp: event.timestamp, inverted: event.isDirectionInvertedFromDevice,
            anchor: convert(event.locationInWindow, from: nil))
    }

    func handleScroll(dx: CGFloat, dy: CGFloat, precise: Bool, phase: NSEvent.Phase,
                      momentum: NSEvent.Phase, timestamp: TimeInterval, inverted: Bool, anchor: CGPoint) {
        guard contentSize != nil else { return }
        let gestureScroll = precise && (!phase.isEmpty || !momentum.isEmpty)
        if !gestureScroll {
            // Wheel-up zooms in even when macOS natural scrolling is enabled.
            let physicalY = inverted ? -dy : dy
            setZoom(zoom * exp(min(1, max(-1, physicalY * 0.08))), anchor: anchor)
            return
        }
        if zoom > 1 {
            moveImage(dx: dx, dy: -dy)
            return
        }
        // Fit mode: one horizontal two-finger gesture, one page. Ignore inertial tails.
        guard momentum.isEmpty else { return }
        if phase.contains(.began) || timestamp - lastScrollTime > 0.3 {
            swipeDistance = 0
            swipeDidNavigate = false
        }
        lastScrollTime = timestamp
        if !swipeDidNavigate, abs(dx) > abs(dy) {
            swipeDistance += dx
            if abs(swipeDistance) >= 60 {
                swipeDidNavigate = true
                onStep?(swipeDistance < 0 ? 1 : -1)
            }
        }
    }

    override func magnify(with event: NSEvent) {
        setZoom(zoom * max(0.1, 1 + event.magnification), anchor: convert(event.locationInWindow, from: nil))
    }

    override func smartMagnify(with event: NSEvent) {
        setZoom(zoom > 1 ? 1 : 2, anchor: convert(event.locationInWindow, from: nil))
    }

    override func swipe(with event: NSEvent) {
        guard zoom == 1, event.deltaX != 0 else { return }
        onStep?(event.deltaX > 0 ? -1 : 1)
    }

    /// Built by the owner so the canvas does not need to know what the actions are.
    var menuProvider: (() -> NSMenu?)?

    override func rightMouseDown(with event: NSEvent) {
        guard let menu = menuProvider?() else { return }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    // MARK: - Dragging source

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        // Outside the app a drag copies (or imports into 「照片」); inside it may also move.
        context == .withinApplication ? [.copy, .move] : .copy
    }

    func ignoreModifierKeys(for session: NSDraggingSession) -> Bool { false }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        isDraggingFile = false
    }

    override func keyDown(with event: NSEvent) {
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else {
            super.keyDown(with: event); return
        }
        switch event.keyCode {
        case 123: onStep?(-1)
        case 124: onStep?(1)
        case 115: onJump?(false)
        case 119: onJump?(true)
        case 53: if !event.isARepeat { onExit?() }
        case 49: if !event.isARepeat { onPlayback?() }
        default: super.keyDown(with: event)
        }
    }
}
