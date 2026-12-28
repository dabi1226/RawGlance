import AppKit
import PhotoBrowserCore

/// Move the actual canvas, including a playing AVPlayerLayer or Live Photo surface.
/// One borrowed neighbour normally suffices. A second slot lets the outgoing
/// edge finish leaving the screen when the user flicks again immediately.
final class PhotoPager: AppearanceAwareView {
    struct Page {
        let item: MediaItem
        let image: CGImage?
    }

    var page: ((Int) -> Page?)?
    var turn: ((Int) -> Void)?
    var pullDown: ((CGPoint, NSEvent.Phase) -> Void)?
    private var motion: SwipeMotion?
    private var pulling = false
    private var pickup: CGFloat = 0
    private var direction = 0
    private var committing = false
    private let settle = GestureAnimation()
    private var neighbor = PageLayer()
    private var trailing = PageLayer()
    private var centerInset: CGFloat = 0
    private(set) var offset: CGFloat = 0
    private var pitch: CGFloat { bounds.width + 12 }
    var isTracking: Bool { motion?.axis == .horizontal }
    var coversCenter: Bool { abs(offset) > pitch / 2 }
    var neighborForTesting: (MediaItem?, CALayer) { (neighbor.item, neighbor.layer) }
    var trailingForTesting: MediaItem? { trailing.item }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        fillColor = Theme.canvas
        layer?.masksToBounds = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func setFrameSize(_ newSize: NSSize) {
        if newSize != frame.size { cancel() }
        super.setFrameSize(newSize)
    }

    func cancel() {
        guard !committing else { return }
        motion = nil
        if pulling {
            pulling = false
            pullDown?(.zero, .cancelled)
        }
        settle.stop()
        if offset != 0 || direction != 0 { withoutLayerActions { reset() } }
    }

    private func reset() {
        direction = 0
        neighbor.remove()
        trailing.remove()
        translate(0)
    }

    private func inset(for image: CGImage?) -> CGFloat {
        guard let image else { return 0 }
        let rect = BrowserTransitionSource.imageRect(for: image, in: bounds, fill: false)
        return max(0, rect.minX)
    }

    /// Slide the leading pixels of a portrait into view as soon as a landscape.
    /// Near the centre use points 1:1. Further out, discount the letterbox.
    /// Each page uses its own curve on both sides of a selection change.
    private func translation(_ x: CGFloat, inset: CGFloat) -> CGFloat {
        let fraction = min(1, max(0, (abs(x) / pitch - 0.45) / 0.55))
        return x - (x < 0 ? -1 : 1) * fraction * inset
    }

    private func translate(_ x: CGFloat) {
        offset = x
        let center = translation(x, inset: centerInset)
        layer?.sublayerTransform = CATransform3DMakeTranslation(center, 0, 0)
        guard direction != 0 else { return }
        let next = x + CGFloat(direction) * pitch
        neighbor.move(to: translation(next, inset: neighbor.inset), relativeTo: center)
        if trailing.item != nil {
            let far = next + CGFloat(direction) * pitch
            if abs(far) >= pitch { trailing.remove() }
            else { trailing.move(to: translation(far, inset: trailing.inset), relativeTo: center) }
        }
    }

    private func install(_ page: Page?, direction: Int) {
        self.direction = direction
        guard let page else { neighbor.remove(); return }
        neighbor.install(page, in: self, inset: inset(for: page.image))
    }

    /// Only a previously scheduled request may upgrade the temporary page.
    func upgrade(_ item: MediaItem, image: CGImage) {
        guard item == neighbor.item else { return }
        withoutLayerActions {
            neighbor.install(Page(item: item, image: image), in: self, inset: inset(for: image))
            translate(offset)
        }
    }

    func scroll(dx: CGFloat, dy: CGFloat, phase: NSEvent.Phase, time: TimeInterval,
                paging: Bool, inverted: Bool) {
        if phase.contains(.began) {
            if isTracking || pulling { cancel() }
            motion = SwipeMotion()
        }
        guard var current = motion, bounds.width > 0 else { return }
        let undecided = current.axis == .pending
        if !phase.contains(.cancelled) { current.move(dx: dx, dy: dy, time: time) }
        if current.axis == .vertical {
            // AppKit already applies natural scrolling to page movement.
            // Pulling a photo down is a physical gesture in either setting.
            let sign: CGFloat = inverted ? 1 : -1
            let offset = CGPoint(x: current.distance * sign, y: current.vertical * sign)
            if undecided, !phase.isTerminal, offset.y >= abs(offset.x) * 1.2 {
                settle.stop()
                if self.offset != 0 || direction != 0 { withoutLayerActions { reset() } }
                pulling = true
            }
            motion = phase.isTerminal ? nil : current
            if pulling {
                if phase.isTerminal { pulling = false }
                pullDown?(offset, undecided ? .began : phase)
            }
            return
        }
        if !paging {
            motion = !phase.isTerminal && current.axis == .pending ? current : nil
            return
        }
        if current.axis == .horizontal {
            if !isTracking {
                settle.stop()
                pickup = offset
                centerInset = inset(for: page?(0)?.image)
            }
            withoutLayerActions {
                let travel = current.distance
                // Catch an unfinished turn in either direction. Count only
                // this finger stroke when deciding whether to turn again.
                let remaining = travel * pickup < 0 ? max(0, 1 - abs(travel) / (pitch * 0.32)) : 1
                let x = travel + pickup * remaining * remaining
                let sign = x < 0 ? 1 : -1
                if sign != direction { install(page?(sign), direction: sign) }
                let limit = max(pitch, abs(pickup))
                let shown = neighbor.item == nil ? SwipeMotion.rubberBand(x, limit: min(96, pitch * 0.12))
                                                 : min(limit, max(-limit, x))
                translate(shown)
            }
        }
        motion = phase.isTerminal ? nil : current
        guard phase.isTerminal, current.axis == .horizontal else { return }
        if !phase.contains(.cancelled), let step = current.step(onReleaseAt: time, width: pitch),
           let destination = page?(step), let origin = page?(0),
           (step != direction || destination.item == neighbor.item) {
            // Rebase in the same transaction as the selection. The outgoing
            // page now sits beside the real canvas at its previous location.
            withoutLayerActions {
                committing = true
                turn?(step)
                committing = false
                guard page?(0)?.item == destination.item else { reset(); return }
                trailing.remove()
                if step != direction { swap(&neighbor, &trailing) }
                centerInset = inset(for: destination.image)
                install(origin, direction: -step)
                translate(offset + CGFloat(step) * pitch)
            }
        }
        let start = offset
        settle.run(in: self, duration: min(0.26, 0.14 + 0.12 * abs(start) / pitch)) { [weak self] progress in
            guard let self else { return }
            withoutLayerActions {
                if progress == 1 { self.reset() }
                else { self.translate(start * (1 - progress)) }
            }
        }
    }

    @MainActor
    private final class PageLayer {
        let layer = CALayer()
        private let name = CATextLayer()
        private(set) var item: MediaItem?
        private(set) var inset: CGFloat = 0

        init() {
            layer.contentsGravity = .resizeAspect
            layer.minificationFilter = .trilinear
            layer.masksToBounds = true
            name.font = NSFont.systemFont(ofSize: 14, weight: .medium)
            name.fontSize = 14
            name.alignmentMode = .center
            name.truncationMode = .middle
            layer.addSublayer(name)
        }

        func install(_ page: Page, in host: NSView, inset: CGFloat) {
            self.inset = inset
            item = page.item
            layer.contents = page.image
            layer.frame = host.bounds
            name.isHidden = page.image != nil
            if page.image == nil {
                name.string = page.item.name
                name.contentsScale = host.window?.backingScaleFactor ?? 2
                name.frame = CGRect(x: 18, y: host.bounds.midY - 10, width: max(0, host.bounds.width - 36), height: 20)
                host.effectiveAppearance.performAsCurrentDrawingAppearance {
                    name.foregroundColor = NSColor.secondaryLabelColor.cgColor
                }
            }
            if layer.superlayer == nil { host.layer?.addSublayer(layer) }
        }

        func move(to x: CGFloat, relativeTo center: CGFloat) {
            guard item != nil else { return }
            layer.position.x = x - center + layer.bounds.midX
            if !name.isHidden {
                // A cold NAS page should identify itself before half its
                // width is visible, even if there is no image to draw yet.
                name.position.x = layer.bounds.midX - x / 2
            }
        }

        func remove() {
            layer.removeFromSuperlayer()
            item = nil
            layer.contents = nil
            name.string = nil
        }
    }
}
