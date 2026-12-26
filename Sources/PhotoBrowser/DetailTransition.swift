import AppKit
import QuartzCore

/// Animates only the photograph. The browser stays laid out at its real scroll
/// position. The mask uncrops a square thumbnail independently of the image.
final class DetailTransition: NSView {
    private let curtain = CALayer()
    private let clip = CALayer()
    private let pixels = CALayer()
    private let image: CGImage
    let itemURL: URL
    let opening: Bool
    private let initial: BrowserTransitionSource
    private let destination: BrowserTransitionSource
    private let startingOpacity: Float
    private var done: (() -> Void)?

    init(host: NSView, url: URL, from: BrowserTransitionSource, to: BrowserTransitionSource,
         opening: Bool, opacity: Float?, completion: @escaping () -> Void) {
        itemURL = url
        self.opening = opening
        initial = from
        destination = to
        image = from.image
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
        guard let outer = clip.presentation(), let inner = pixels.presentation(),
              !outer.frame.isEmpty, !inner.frame.isEmpty else { return (initial, startingOpacity) }
        let frame = inner.frame.offsetBy(dx: outer.frame.minX, dy: outer.frame.minY)
        return (BrowserTransitionSource(image: image, frame: outer.frame, imageFrame: frame,
                                        cornerRadius: outer.cornerRadius),
                curtain.presentation()?.opacity ?? startingOpacity)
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
