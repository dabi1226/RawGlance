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
    var onMagnificationChanged: (() -> Void)?
    var onDetailChanged: (() -> Void)?
    private let imageLayer = CALayer()
    private let detailLayer = CALayer()
    private(set) var detailSource: DNGDetail?
    private(set) var detailPixels: CGRect?
    private static let arrivalKey = "RawGlance.removalArrival"
    private static let focusKey = "RawGlance.focusZoom"
    private let videoLayer = AVPlayerLayer()
    private var firstFrame: NSKeyValueObservation?
    private var videoSize: CGSize?
    private var previousBounds = CGRect.zero
    private var contentSize: CGSize? {
        if let videoSize { return videoSize }
        guard let image = displayedImage else { return nil }
        let decoded = CGSize(width: image.width, height: image.height)
        if let sourcePixelSize, sourcePixelSize.width > 0, sourcePixelSize.height > 0 {
            // A 5400×3600 frame reduced to 2048×1365 isn't quite 3:2. Keep
            // source geometry through rounding, but respect a genuinely
            // different crop in a RAW or embedded preview.
            let factor = max(decoded.width, decoded.height) / max(sourcePixelSize.width, sourcePixelSize.height)
            if abs(decoded.width - sourcePixelSize.width * factor) <= 1,
               abs(decoded.height - sourcePixelSize.height * factor) <= 1 { return sourcePixelSize }
        }
        return decoded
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
    private(set) var sourcePixelSize: CGSize?
    private(set) var zoom: CGFloat = 1
    private(set) var pan = CGPoint.zero
    private var mouseStart: CGPoint?
    private var lastMouse: CGPoint?
    private var didDrag = false
    private var doubleClick = false
    weak var pager: PhotoPager?
    private enum ScrollAction: Equatable { case pan, fit(paging: Bool, inverted: Bool) }
    private var scrollAction: ScrollAction?
    private var acceptsPanMomentum = false
    private var panStart: CGPoint?
    private var overscroll = CGPoint.zero
    private var overscale: CGFloat = 1
    private var bouncedX = false, bouncedY = false
    private let rebound = GestureAnimation()
    private struct Pinch {
        let zoom: CGFloat
        let center: CGPoint
        var anchor: CGPoint
        var contentPoint: CGPoint
        var amount: CGFloat = 0
    }
    private var pinch: Pinch?
    var isMagnifying: Bool { pinch != nil }
    /// URL of the photo on screen, so a drag carries the file rather than a bitmap.
    var displayedURL: URL?
    var exportPromise: ((URL) -> NSPasteboardWriting?)?
    var draggableFileURL: URL? { displayedURL?.isFileURL == true ? displayedURL : nil }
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

    func display(_ image: CGImage?, name: String? = nil, resetTransform: Bool = true, url: URL? = nil,
                 sourcePixelSize: CGSize? = nil, detail: DNGDetail? = nil) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if image == nil || displayedURL != url { imageLayer.removeAnimation(forKey: Self.arrivalKey) }
        let center = resetTransform || displayedImage == nil ? nil : normalizedCenter
        if resetTransform { resetZoomState() }
        detachVideo()
        displayedImage = image
        self.sourcePixelSize = sourcePixelSize
        displayedURL = image == nil ? nil : url ?? displayedURL
        setDetailSource(image == nil ? nil : detail)
        imageLayer.contents = image
        positionImage(keeping: center)
        CATransaction.commit()
        if let name { setAccessibilityLabel(name) }
        onZoomChanged?()
    }

    func displayVideo(player: AVPlayer, size: CGSize, url: URL) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        imageLayer.removeAnimation(forKey: Self.arrivalKey)
        let changed = displayedURL != url
        let center = changed ? nil : normalizedCenter
        if changed { resetZoomState() }
        sourcePixelSize = nil
        setDetailSource(nil)
        displayedImage = nil
        // Keep the same file's poster under the layer until AVFoundation has
        // an actual video frame. A ready AVPlayerItem alone is too early.
        if changed { imageLayer.contents = nil }
        videoSize = size; displayedURL = url
        videoLayer.player = player; videoLayer.isHidden = false
        if imageLayer.contents != nil {
            firstFrame = videoLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self, weak player] layer, _ in
                guard layer.isReadyForDisplay else { return }
                DispatchQueue.main.async {
                    guard let self, let player, self.videoLayer.player === player,
                          self.videoLayer.isReadyForDisplay else { return }
                    self.firstFrame = nil
                    withoutLayerActions { self.imageLayer.contents = nil }
                }
            }
        }
        positionImage(keeping: center)
    }

    func detachVideo() {
        guard videoSize != nil else { return }
        firstFrame = nil
        videoLayer.isHidden = true
        videoLayer.player = nil
        videoSize = nil
    }

    /// Never keep the deleted photograph under a new title, even for a frame.
    /// Animate the incoming pixels only, leaving fit and pan geometry untouched.
    func revealAfterRemoval() {
        guard displayedImage != nil, window?.isVisible == true,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 0.985
        scale.toValue = 1
        scale.duration = 0.22
        let opacity = CABasicAnimation(keyPath: "opacity")
        opacity.fromValue = 0.5
        opacity.toValue = 1
        opacity.duration = 0.15
        let group = CAAnimationGroup()
        group.animations = [scale, opacity]
        group.duration = scale.duration
        group.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.74, 0.28, 1)
        imageLayer.add(group, forKey: Self.arrivalKey)
    }

    var arrivalScaleForTesting: CGFloat? {
        guard imageLayer.animation(forKey: Self.arrivalKey) != nil else { return nil }
        return imageLayer.presentation()?.transform.m11
    }

    override func layout() {
        super.layout()
        let changed = bounds.size != previousBounds.size
        if changed { stopFocusAnimation() }
        updateTransform(keeping: changed ? normalizedCenter : nil)
        if changed { onResize?() }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        onResize?()
    }

    private var normalizedCenter: CGPoint {
        let size = imageLayer.frame.size
        guard size.width > 0, size.height > 0 else { return CGPoint(x: 0.5, y: 0.5) }
        return CGPoint(x: 0.5 - pan.x / size.width, y: 0.5 - pan.y / size.height)
    }

    private func resetZoomState() {
        pinch = nil
        stopFocusAnimation()
        rebound.stop()
        overscroll = .zero
        overscale = 1
        zoom = 1
        pan = .zero
    }

    private var fitSize: CGSize {
        guard let content = contentSize, content.width > 0, content.height > 0 else { return .zero }
        let fit = min(bounds.width / content.width, bounds.height / content.height)
        return CGSize(width: content.width * fit, height: content.height * fit)
    }

    /// 1 original image pixel per display backing pixel. This is a geometric
    /// scale, not a promise that a limited decode contains every source pixel.
    var pixelZoom: CGFloat? {
        guard let sourcePixelSize, displayedImage != nil else { return nil }
        let size = fitSize
        let pixels = max(size.width, size.height) * (window?.backingScaleFactor ?? 2)
        guard pixels > 0 else { return nil }
        return max(sourcePixelSize.width, sourcePixelSize.height) / pixels
    }

    var maximumZoom: CGFloat {
        guard let pixelZoom, detailSource != nil || MediaLimits.previewSide(for: sourcePixelSize) > MediaLimits.previewSide
        else { return 8 }
        return min(128, max(8, pixelZoom))
    }

    // The bitmap uses a top-left origin. This layer uses the window's bottom-left origin.
    var visibleDetailPixels: CGRect? {
        guard let size = detailSource?.size, zoom > 1, let pixelZoom, zoom >= pixelZoom * 0.45,
              !imageFrame.isEmpty, !isMagnifying else { return nil }
        let rect = bounds.intersection(imageFrame)
        guard !rect.isEmpty else { return nil }
        let x = size.width / imageFrame.width, y = size.height / imageFrame.height
        return CGRect(x: (rect.minX - imageFrame.minX) * x, y: (imageFrame.maxY - rect.maxY) * y,
                      width: rect.width * x, height: rect.height * y)
    }

    private func setDetailSource(_ source: DNGDetail?) {
        guard source !== detailSource else { return }
        detailSource = nil
        showDetail(nil)
        onDetailChanged?()
        detailSource = source
    }

    func showDetail(_ patch: DNGDetail.Patch?) {
        withoutLayerActions {
            detailPixels = patch?.pixels
            detailLayer.contents = patch?.image
            if patch != nil {
                if detailLayer.superlayer == nil { imageLayer.addSublayer(detailLayer) }
                positionDetail()
            } else { detailLayer.removeFromSuperlayer() }
        }
    }

    private func positionDetail() {
        guard let rect = detailPixels, let size = detailSource?.size else { return }
        let x = imageLayer.bounds.width / size.width, y = imageLayer.bounds.height / size.height
        detailLayer.contentsScale = imageLayer.contentsScale
        detailLayer.frame = CGRect(x: rect.minX * x, y: (size.height - rect.maxY) * y,
                                   width: rect.width * x, height: rect.height * y)
    }

    private func positionImage(keeping center: CGPoint? = nil) {
        imageLayer.contentsScale = window?.backingScaleFactor ?? 2
        let fit = fitSize
        guard fit.width > 0, fit.height > 0 else {
            imageLayer.frame = bounds; previousBounds = bounds; return
        }
        previousBounds = bounds
        let size = CGSize(width: fit.width * zoom * overscale, height: fit.height * zoom * overscale)
        if let center {
            pan = CGPoint(x: (0.5 - center.x) * size.width, y: (0.5 - center.y) * size.height)
        }
        let limitX = max(0, (size.width - bounds.width) / 2)
        let limitY = max(0, (size.height - bounds.height) / 2)
        pan.x = min(limitX, max(-limitX, pan.x))
        pan.y = min(limitY, max(-limitY, pan.y))
        var frame = CGRect(x: bounds.midX - size.width / 2 + pan.x + overscroll.x,
            y: bounds.midY - size.height / 2 + pan.y + overscroll.y, width: size.width, height: size.height)
        let scale = imageLayer.contentsScale
        // A 10,000 x 1 image still needs one physical scanline at fit.
        if frame.width * scale < 1 { frame.size.width = 1 / scale; frame.origin.x = bounds.midX - 0.5 / scale }
        if frame.height * scale < 1 { frame.size.height = 1 / scale; frame.origin.y = bounds.midY - 0.5 / scale }
        imageLayer.contentsGravity = detailSource != nil || min(size.width, size.height) * scale <= 1 ? .resize : .resizeAspect
        if let image = displayedImage, abs(size.width * scale - (detailSource?.size.width ?? CGFloat(image.width))) < 0.001,
           abs(size.height * scale - (detailSource?.size.height ?? CGFloat(image.height))) < 0.001 {
            // A half-pixel origin softens a perfectly focused edge at 1:1.
            frame.origin.x = (frame.minX * scale).rounded() / scale
            frame.origin.y = (frame.minY * scale).rounded() / scale
        }
        imageLayer.frame = frame
        videoLayer.frame = imageLayer.frame
        if detailSource != nil {
            positionDetail()
            onDetailChanged?()
        }
        if center != nil, let anchor = pinch?.anchor {
            let point = contentPoint(at: anchor)
            pinch?.contentPoint = point
        }
    }

    private func updateTransform(keeping center: CGPoint? = nil) {
        withoutLayerActions { positionImage(keeping: center) }
    }

    func setZoom(_ value: CGFloat, anchor: CGPoint? = nil) {
        guard contentSize != nil, value.isFinite else { return }
        pinch = nil
        stopFocusAnimation()
        cancelScrolling()
        imageLayer.removeAnimation(forKey: Self.arrivalKey)
        let newZoom = min(maximumZoom, max(1, value))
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

    private func contentPoint(at anchor: CGPoint) -> CGPoint {
        let frame = imageFrame
        guard !frame.isEmpty else { return CGPoint(x: 0.5, y: 0.5) }
        return CGPoint(x: (anchor.x - frame.minX) / frame.width, y: (anchor.y - frame.minY) / frame.height)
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
        if travelled > 12, zoom == 1, let url = displayedURL,
           let writer: NSPasteboardWriting = url.isFileURL ? url as NSURL : exportPromise?(url) {
            isDraggingFile = true
            let item = NSDraggingItem(pasteboardWriter: writer)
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
        cancelPress()
        if shouldExit { onExit?() }
    }

    func cancelPress() {
        mouseStart = nil
        lastMouse = nil
        didDrag = false
        doubleClick = false
    }

    override func scrollWheel(with event: NSEvent) {
        handleScroll(dx: event.scrollingDeltaX, dy: event.scrollingDeltaY,
            precise: event.hasPreciseScrollingDeltas, phase: event.phase, momentum: event.momentumPhase,
            timestamp: event.timestamp, inverted: event.isDirectionInvertedFromDevice,
            anchor: convert(event.locationInWindow, from: nil))
    }

    func cancelScrolling() {
        scrollAction = nil
        acceptsPanMomentum = false
        panStart = nil
        rebound.stop()
        if overscroll != .zero || overscale != 1 {
            overscroll = .zero
            overscale = 1
            updateTransform()
        }
        pager?.cancel()
    }

    func cancelGestures() {
        if let pinch {
            self.pinch = nil
            zoom = pinch.zoom
            cancelScrolling()
            updateTransform(keeping: pinch.center)
            onZoomChanged?()
        } else {
            let center = panStart
            cancelScrolling()
            if let center { updateTransform(keeping: center) }
        }
    }

    private func settleEdge() {
        let displacement = overscroll, scale = overscale
        guard displacement != .zero || scale != 1 else { return }
        let center = scale == 1 ? nil : normalizedCenter
        rebound.run(in: self, duration: 0.21) { [weak self] t in
            guard let self else { return }
            self.overscroll = CGPoint(x: displacement.x * (1 - t), y: displacement.y * (1 - t))
            self.overscale = 1 + (scale - 1) * (1 - t)
            self.updateTransform(keeping: center)
        }
    }

    /// Keep legal pan separate from spring displacement. Inertia may hit each
    /// edge once. It must not stretch it again on every dissipating delta.
    private func panBy(dx: CGFloat, dy: CGFloat, momentum: Bool) {
        guard zoom > 1 else { return }
        var hitEdge = false
        func axis(_ point: CGFloat, _ over: CGFloat, _ delta: CGFloat, _ limit: CGFloat,
                  bounced: inout Bool) -> (CGFloat, CGFloat) {
            let next = point + delta
            let clamped = max(-limit, min(limit, next))
            if momentum {
                guard !bounced, next != clamped else { return (clamped, over) }
                bounced = true
                hitEdge = true
                return (clamped, SwipeMotion.rubberBand(next - clamped, limit: 24))
            }
            if over * delta < 0 {
                // Undo the visible stretch before moving the picture inwards.
                let remainder = over + delta
                if remainder * over >= 0 { return (point, remainder) }
                let p = point + remainder
                let c = max(-limit, min(limit, p))
                return (c, SwipeMotion.rubberBand(p - c, limit: 64))
            }
            let room = max(0, 64 - abs(over))
            let resistance = room / 64
            let extra = room > 0 ? SwipeMotion.rubberBand((next - clamped) * resistance, limit: room) : 0
            return (clamped, over + extra)
        }
        let x = axis(pan.x, overscroll.x, dx, max(0, (imageFrame.width - bounds.width) / 2), bounced: &bouncedX)
        let y = axis(pan.y, overscroll.y, dy, max(0, (imageFrame.height - bounds.height) / 2), bounced: &bouncedY)
        pan = CGPoint(x: x.0, y: y.0)
        overscroll = CGPoint(x: x.1, y: y.1)
        updateTransform()
        if hitEdge { settleEdge() }
    }

    func handleScroll(dx: CGFloat, dy: CGFloat, precise: Bool, phase: NSEvent.Phase,
                      momentum: NSEvent.Phase, timestamp: TimeInterval, inverted: Bool, anchor: CGPoint,
                      allowsPaging: Bool = true) {
        guard dx.isFinite, dy.isFinite, !isMagnifying, mouseStart == nil else { return }
        if phase.isEmpty && momentum.isEmpty {
            // Wheel-up zooms in even when macOS natural scrolling is enabled.
            let physicalY = inverted ? -dy : dy
            if dy != 0 { setZoom(zoom * exp(min(1, max(-1, physicalY * 0.08))), anchor: anchor) }
            return
        }
        if !momentum.isEmpty {
            guard acceptsPanMomentum, scrollAction == nil, zoom > 1 else { return }
            if !momentum.contains(.cancelled) { panBy(dx: dx, dy: -dy, momentum: true) }
            if momentum.isTerminal { acceptsPanMomentum = false }
            return
        }
        if phase.contains(.began) {
            interruptFocusAnimation()
            if zoom > 1 {
                rebound.stop()
                panStart = normalizedCenter
                bouncedX = false
                bouncedY = false
            }
            acceptsPanMomentum = false
            scrollAction = zoom > 1 ? .pan : .fit(paging: allowsPaging, inverted: inverted)
        }
        let unit: CGFloat = precise ? 1 : 10
        let action = scrollAction
        if phase.isTerminal {
            scrollAction = nil
            acceptsPanMomentum = action == .pan && !phase.contains(.cancelled)
        }
        switch action {
        case .pan:
            if phase.contains(.cancelled) { cancelGestures(); return }
            panBy(dx: dx * unit, dy: -dy * unit, momentum: false)
            if phase.isTerminal {
                panStart = nil
                bouncedX = overscroll.x != 0
                bouncedY = overscroll.y != 0
                settleEdge()
            }
        case let .fit(paging, inverted):
            pager?.scroll(dx: dx * unit, dy: dy * unit, phase: phase, time: timestamp,
                          paging: paging, inverted: inverted)
        case nil: break
        }
    }

    override func magnify(with event: NSEvent) {
        magnify(phase: event.phase, delta: event.magnification, at: event.locationInWindow)
    }

    func magnify(phase: NSEvent.Phase, delta: CGFloat, at windowPoint: NSPoint) {
        guard contentSize != nil, mouseStart == nil else { return }
        if phase.contains(.began) || phase.isEmpty {
            interruptFocusAnimation()
            cancelScrolling()
            imageLayer.removeAnimation(forKey: Self.arrivalKey)
            let anchor = convert(windowPoint, from: nil)
            pinch = Pinch(zoom: zoom, center: normalizedCenter, anchor: anchor, contentPoint: contentPoint(at: anchor))
        }
        if phase.contains(.cancelled) { cancelGestures(); return }
        guard var gesture = pinch, delta.isFinite else { return }
        gesture.amount += delta
        let desired = gesture.zoom * (1 + gesture.amount)
        let atFit = zoom == 1
        zoom = max(1, min(maximumZoom, desired))
        overscale = 1 + SwipeMotion.rubberBand(desired / zoom - 1, limit: 0.09)
        let size = fitSize
        pan = CGPoint(x: gesture.anchor.x - bounds.midX + (0.5 - gesture.contentPoint.x) * size.width * zoom * overscale,
                      y: gesture.anchor.y - bounds.midY + (0.5 - gesture.contentPoint.y) * size.height * zoom * overscale)
        pinch = gesture
        updateTransform()
        if phase.isTerminal || phase.isEmpty {
            pinch = nil
            settleEdge()
            onZoomChanged?()
        } else {
            if phase.contains(.began) || atFit != (zoom == 1) { onZoomChanged?() }
            onMagnificationChanged?()
        }
    }

    override func smartMagnify(with event: NSEvent) {
        guard !isMagnifying, mouseStart == nil, contentSize != nil else { return }
        let original = pixelZoom ?? 0
        let target = original > 1.05 ? min(maximumZoom, original) : 2
        let value: CGFloat = zoom > 1 ? 1 : target
        interruptFocusAnimation()
        let from = imageFrame
        setZoom(value, anchor: convert(event.locationInWindow, from: nil))
        guard window?.isVisible == true, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let layer = videoSize == nil ? imageLayer : videoLayer
        let pos = CABasicAnimation(keyPath: "position")
        pos.fromValue = CGPoint(x: from.midX, y: from.midY)
        pos.toValue = layer.position
        let size = CABasicAnimation(keyPath: "bounds")
        size.fromValue = CGRect(origin: .zero, size: from.size)
        size.toValue = layer.bounds
        let group = CAAnimationGroup()
        group.animations = [pos, size]
        group.duration = 0.20
        group.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.74, 0.28, 1)
        layer.add(group, forKey: Self.focusKey)
    }

    private func stopFocusAnimation() {
        imageLayer.removeAnimation(forKey: Self.focusKey)
        videoLayer.removeAnimation(forKey: Self.focusKey)
    }

    private func interruptFocusAnimation() {
        let layer = videoSize == nil ? imageLayer : videoLayer
        guard layer.animation(forKey: Self.focusKey) != nil else { return }
        let frame = layer.presentation()?.frame ?? imageFrame
        stopFocusAnimation()
        guard fitSize.width > 0, !frame.isEmpty else { return }
        zoom = max(1, min(maximumZoom, frame.width / fitSize.width))
        pan = CGPoint(x: frame.midX - bounds.midX, y: frame.midY - bounds.midY)
        updateTransform()
    }

    override func swipe(with event: NSEvent) {
        guard zoom == 1, abs(event.deltaX) > abs(event.deltaY), !isMagnifying, mouseStart == nil,
              scrollAction == nil, pager?.isTracking != true else { return }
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
        if displayedURL?.isSSHLibrary == true { return .copy }
        guard draggableFileURL != nil else { return [] }
        return context == .withinApplication ? [.copy, .move] : .copy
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
