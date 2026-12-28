import AppKit
import QuartzCore
import PhotoBrowserCore

/// Only a new gesture at fit (or a new spread on the largest grid) can
/// change views. Preview and commit share the same item and selection.
struct DetailGesture {
    let item: MediaItem
    let index: Int
    let opening: Bool
    let selection: IndexSet
    let point: CGPoint
    let hostSize: CGSize
    var amount: CGFloat = 0
    var active = false
    var pull: DetailPull?
    var travel: CGFloat { opening ? amount : -amount }
    var sizeChange: CGFloat {
        max(0, travel - BrowseMagnification.directionSlop) * BrowseMagnification.gain
    }
    var shouldCommit: Bool {
        if let pull { return pull.shouldCommit }
        // Reciprocal intent: spread to 150%, pinch to two thirds.
        let expansion: CGFloat = 1.5
        return sizeChange >= (opening ? expansion - 1 : 1 - 1 / expansion)
    }

    /// Preserve only what is still visible when another gesture catches a
    /// short release. Never carry the previous stroke's peak or velocity.
    func returning(at fraction: CGFloat) -> DetailGesture? {
        guard !shouldCommit else { return nil }
        var held = self
        if let pull {
            let motion = pull.displacement
            let pickup = CGPoint(x: motion.x * fraction, y: motion.y * fraction)
            guard pickup.y > 0.5 else { return nil }
            held.pull = DetailPull(offset: .zero, height: pull.height, pickup: pickup)
        } else {
            let change = sizeChange * fraction
            guard change > 0.002 else { return nil }
            let amount = change / BrowseMagnification.gain + BrowseMagnification.directionSlop
            held.amount = opening ? amount : -amount
        }
        return held
    }
}

/// Keep the photo in hand. The target tile (which may be *above* the
/// picture) must have no influence on the drag until the fingers lift.
struct DetailPull {
    var offset: CGPoint   // positive y is down, in points
    let height: CGFloat   // usable canvas, excluding the toolbar
    var pickup = CGPoint.zero

    var shouldCommit: Bool { pickup.y + offset.y >= height * 0.20 }

    var displacement: CGPoint {
        let limit = height * 0.30
        let down = max(0, pickup.y + offset.y)
        let y = down <= limit ? down : limit + SwipeMotion.rubberBand(down - limit, limit: height * 0.13)
        return CGPoint(x: max(-y, min(y, pickup.x + offset.x)), y: y)
    }
}

/// Animates only the photograph. The browser stays laid out at its real scroll
/// position. The mask uncrops a square thumbnail independently of the image.
final class DetailTransition: NSView {
    private let curtain = CALayer()
    private let clip = CALayer()
    private let pixels = CALayer()
    private let image: CGImage
    private let gestureBounds: CGRect
    let item: MediaItem
    var itemURL: URL { item.url }
    let opening: Bool
    private var initial: BrowserTransitionSource
    private var destination: BrowserTransitionSource
    private var startingOpacity: Float
    private var done: (() -> Void)?
    private let landing = GestureAnimation()
    private var interactiveSource: BrowserTransitionSource?
    var isInteractive: Bool { interactiveSource != nil && !landing.isRunning }

    init(host: NSView, item: MediaItem, from: BrowserTransitionSource, to: BrowserTransitionSource,
         opening: Bool, opacity: Float?, completion: @escaping () -> Void) {
        self.item = item
        self.opening = opening
        initial = from
        destination = to
        image = from.image
        gestureBounds = host.window.map { host.bounds.intersection(host.convert($0.contentLayoutRect, from: nil)) }
            ?? host.bounds
        startingOpacity = opacity ?? (opening ? 0 : 1)
        done = completion
        super.init(frame: host.bounds)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.addSublayer(curtain)
        layer?.addSublayer(clip)
        clip.masksToBounds = true
        clip.cornerCurve = .continuous
        clip.addSublayer(pixels)
        pixels.contents = image
        pixels.contentsGravity = .resizeAspectFill
        pixels.minificationFilter = .trilinear
        host.addSubview(self, positioned: .above, relativeTo: nil)
        curtain.frame = bounds
        effectiveAppearance.performAsCurrentDrawingAppearance {
            curtain.backgroundColor = Theme.canvas.cgColor
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private func place(_ endpoint: BrowserTransitionSource) {
        clip.frame = endpoint.frame
        clip.cornerRadius = endpoint.cornerRadius
        pixels.frame = endpoint.imageFrame.offsetBy(dx: -endpoint.frame.minX, dy: -endpoint.frame.minY)
    }

    /// Capture both the crop and the pixels on reversal. A new command can
    /// arrive before Core Animation has submitted the first frame.
    var current: (source: BrowserTransitionSource, opacity: Float) {
        if let interactiveSource { return (interactiveSource, curtain.opacity) }
        return presented
    }

    var presented: (source: BrowserTransitionSource, opacity: Float) {
        guard let outer = clip.presentation(), let inner = pixels.presentation(),
              !outer.frame.isEmpty, !inner.frame.isEmpty else { return (initial, startingOpacity) }
        let frame = inner.frame.offsetBy(dx: outer.frame.minX, dy: outer.frame.minY)
        return (BrowserTransitionSource(image: image, frame: outer.frame, imageFrame: frame,
                                        cornerRadius: outer.cornerRadius),
                curtain.presentation()?.opacity ?? startingOpacity)
    }

    /// Interpolate the mask separately from the image. A square thumbnail
    /// uncrops continuously, including when the fingers reverse before lift.
    func scrub(to fraction: CGFloat, holding point: CGPoint? = nil) {
        guard done != nil else { return }
        func mix(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + fraction * (b - a) }
        func rect(_ a: CGRect, _ b: CGRect) -> CGRect {
            CGRect(x: mix(a.minX, b.minX), y: mix(a.minY, b.minY),
                   width: mix(a.width, b.width), height: mix(a.height, b.height))
        }
        var mask = rect(initial.frame, destination.frame)
        var photo = rect(initial.imageFrame, destination.imageFrame)
        if let point {
            // Keep the same pixels under the pointer while the crop opens.
            // Move towards the centre only as needed to keep the photo in view.
            let start = initial.imageFrame
            let dx = point.x - photo.minX - (point.x - start.minX) * photo.width / max(1, start.width)
            let dy = point.y - photo.minY - (point.y - start.minY) * photo.height / max(1, start.height)
            let x = min(gestureBounds.maxX - mask.maxX, max(gestureBounds.minX - mask.minX, dx))
            let y = min(gestureBounds.maxY - mask.maxY, max(gestureBounds.minY - mask.minY, dy))
            mask = mask.offsetBy(dx: x, dy: y)
            photo = photo.offsetBy(dx: x, dy: y)
        }
        render(BrowserTransitionSource(image: image, frame: mask, imageFrame: photo,
            cornerRadius: mix(initial.cornerRadius, destination.cornerRadius)),
            opacity: Float(mix(CGFloat(startingOpacity), opening ? 1 : 0)))
    }

    func pinch(by change: CGFloat, at windowPoint: CGPoint) {
        let point = convert(windowPoint, from: nil)
        let frame = initial.frame
        if opening {
            // Relative to the tile itself. Mapping a raw delta directly to
            // the full trip used to amplify movement on large displays.
            let growth = max(destination.frame.width / max(1, frame.width),
                             destination.frame.height / max(1, frame.height)) - 1
            scrub(to: min(0.97, change / max(1, growth)), holding: point)
        } else {
            let center = CGPoint(x: min(frame.maxX, max(frame.minX, point.x)),
                                 y: min(frame.maxY, max(frame.minY, point.y)))
            shrink(by: min(0.68, change), around: center, translation: .zero, reveal: 1)
        }
    }

    func hold(_ pull: DetailPull, remaining: CGFloat) {
        guard done != nil else { return }
        let movement = pull.displacement
        let down = movement.y * remaining
        let center = CGPoint(x: initial.frame.midX, y: initial.frame.midY)
        shrink(by: down / pull.height, around: center,
               translation: CGPoint(x: movement.x * remaining, y: -down), reveal: 1.55)
    }

    private func shrink(by fraction: CGFloat, around center: CGPoint, translation: CGPoint, reveal: CGFloat) {
        func move(_ rect: CGRect) -> CGRect {
            CGRect(x: rect.minX + (center.x - rect.minX) * fraction + translation.x,
                   y: rect.minY + (center.y - rect.minY) * fraction + translation.y,
                   width: rect.width * (1 - fraction), height: rect.height * (1 - fraction))
        }
        let source = BrowserTransitionSource(image: image, frame: move(initial.frame),
            imageFrame: move(initial.imageFrame), cornerRadius: initial.cornerRadius)
        render(source, opacity: Float(1 - fraction * reveal))
    }

    private func render(_ source: BrowserTransitionSource, opacity: Float) {
        interactiveSource = source
        withoutLayerActions {
            place(source)
            curtain.opacity = opacity
        }
    }

    /// Keep the same visible layer tree through the toolbar swap. AppKit
    /// can flush a transaction while installing the new toolbar and content.
    func continueTo(_ endpoint: BrowserTransitionSource) {
        let held = current
        initial = held.source
        startingOpacity = held.opacity
        destination = endpoint
        // Keep the last finger frame in the model until the next refresh.
        // Installing a final model frame and a CA animation together can
        // expose the destination for one frame during a toolbar swap.
        landing.run(in: self, duration: 0.29, curve: .settle) { [weak self] progress in
            guard let self else { return }
            self.scrub(to: progress)
            if progress == 1 { self.finish() }
        }
    }

    func start() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        place(initial)
        curtain.opacity = startingOpacity
        let duration = opening ? 0.23 : 0.20
        let timing = CAMediaTimingFunction(controlPoints: 0.2, 0.74, 0.28, 1)
        func animate(_ layer: CALayer, _ key: String, _ start: Any, _ end: Any) {
            let animation = CABasicAnimation(keyPath: key)
            animation.fromValue = start
            animation.toValue = end
            animation.duration = duration
            animation.timingFunction = timing
            layer.add(animation, forKey: key)
        }
        let startClip = (clip.position, clip.bounds, clip.cornerRadius)
        let startImage = (pixels.position, pixels.bounds)
        place(destination)
        curtain.opacity = opening ? 1 : 0
        CATransaction.setCompletionBlock { [weak self] in self?.finish() }
        animate(clip, "position", startClip.0, clip.position)
        animate(clip, "bounds", startClip.1, clip.bounds)
        animate(clip, "cornerRadius", startClip.2, clip.cornerRadius)
        animate(pixels, "position", startImage.0, pixels.position)
        animate(pixels, "bounds", startImage.1, pixels.bounds)
        animate(curtain, "opacity", startingOpacity, curtain.opacity)
        CATransaction.commit()
    }

    func finish() {
        guard let done else { return }
        self.done = nil
        landing.stop()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        [clip, pixels, curtain].forEach { $0.removeAllAnimations() }
        removeFromSuperview()
        done()
        CATransaction.commit()
    }
}

/// Fixed-width centered title so paging never moves the adjacent controls.
final class DetailTitleView: NSView {
    let filename = Theme.label("", size: 13, weight: .semibold, color: .labelColor)
    let details = Theme.label("", size: 11)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        let stack = NSStackView(views: [filename, details])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 1
        stack.detachesHiddenViews = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        for field in [filename, details] {
            field.alignment = .center
            field.maximumNumberOfLines = 1
            field.lineBreakMode = .byTruncatingMiddle
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            field.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        details.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        let preferred = widthAnchor.constraint(equalToConstant: 330)
        preferred.priority = .defaultHigh
        NSLayoutConstraint.activate([
            preferred, widthAnchor.constraint(greaterThanOrEqualToConstant: 124),
            widthAnchor.constraint(lessThanOrEqualToConstant: 330),
            heightAnchor.constraint(equalToConstant: 36),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(name: String, timestamp: String?, position: String) {
        let subtitle = [timestamp, position].compactMap { $0 }.joined(separator: "  ·  ")
        if name != filename.stringValue {
            filename.stringValue = name
            filename.toolTip = name
        }
        if details.stringValue != subtitle {
            details.stringValue = subtitle
            details.toolTip = subtitle
        }
    }
}
