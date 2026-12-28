import AppKit
import QuartzCore

/// The window chooses a recipient once. A trailing change or momentum event
/// must never start a new gesture just because a view was replaced underneath.
struct BrowserGestures {
    enum Region { case system, grid, list, canvas, timeline, ignored }

    private var scrolling: Region?
    private var inertia: Region?
    private var pinching: Region?

    mutating func cancel() {
        if scrolling != nil { scrolling = .ignored }
        if pinching != nil { pinching = .ignored }
        inertia = .ignored
    }

    mutating func scroll(phase: NSEvent.Phase, momentum: NSEvent.Phase, over region: Region) -> Region {
        if !momentum.isEmpty {
            let owner = inertia ?? .system
            if momentum.isTerminal { inertia = .ignored }
            return owner
        }
        if phase.isEmpty { return region } // physical wheel, including high resolution wheels
        if phase.contains(.mayBegin) {
            inertia = .ignored
            return region == .canvas || region == .timeline ? .ignored : .system
        }
        if phase.contains(.began) {
            inertia = .ignored
            scrolling = pinching == nil || pinching == .ignored ? region : .ignored
        }
        let owner = scrolling ?? (region == .system ? .system : .ignored)
        if phase.isTerminal {
            inertia = phase.contains(.cancelled) ? .ignored : owner
            scrolling = nil
        }
        return owner
    }

    mutating func magnify(phase: NSEvent.Phase, over region: Region) -> Region {
        if phase.isEmpty { return region }
        if phase.contains(.began) {
            inertia = .ignored
            pinching = region
            if scrolling != nil { scrolling = .ignored }
        }
        let owner = pinching ?? (region == .system ? .system : .ignored)
        if phase.isTerminal { pinching = nil }
        return owner
    }
}

extension NSEvent.Phase {
    var isTerminal: Bool { contains(.ended) || contains(.cancelled) }
}

/// The same spread should enlarge a thumbnail at the same rate when it
/// starts to open. This does not affect inspection zoom on the canvas.
enum BrowseMagnification {
    static let gain: CGFloat = 0.75
    static let directionSlop: CGFloat = 0.025
}

/// Track intent, not a device model. Preserve small deliberate movements while
/// rejecting the horizontal component of diagonal and vertical scrolling.
struct SwipeMotion {
    enum Axis { case pending, horizontal, vertical }
    private(set) var axis = Axis.pending
    private(set) var distance: CGFloat = 0
    private(set) var vertical: CGFloat = 0
    private var lastMove: TimeInterval?
    private var firstSample: TimeInterval?
    private var velocity: CGFloat = 0

    mutating func move(dx: CGFloat, dy: CGFloat, time: TimeInterval) {
        guard dx.isFinite, dy.isFinite else { return }
        if firstSample == nil { firstSample = time }
        distance += dx
        vertical += dy
        if axis == .pending {
            let x = abs(distance), y = abs(vertical)
            if x >= 3, x >= 1.35 * y { axis = .horizontal }
            else if y >= 3 && (y >= 1.2 * x || max(x, y) >= 12) { axis = .vertical }
        }
        guard dx != 0 else { return }
        let dt = time - (lastMove ?? firstSample ?? time)
        if dt > 0, dt <= 0.1 {
            let speed = min(5000, max(-5000, dx / CGFloat(max(1 / 240, dt))))
            // A real reversal must win over an older, faster stroke.
            velocity = speed * velocity <= 0 ? speed : velocity * 0.35 + speed * 0.65
        } else {
            velocity = 0
        }
        lastMove = time
    }

    func step(onReleaseAt time: TimeInterval, width: CGFloat) -> Int? {
        guard axis == .horizontal, let lastMove else { return nil }
        let travel = abs(distance)
        let sign: CGFloat = distance < 0 ? -1 : 1
        let age = max(0, time - lastMove)
        var speed = sign * velocity * max(0, 1 - CGFloat(age) / 0.14)
        // A short flick may arrive coalesced into a single movement. A long
        // hold or an isolated tiny horizontal delta is never a flick.
        if firstSample == lastMove, age > 0, age < 0.065, travel >= 24 {
            speed = travel / max(0.012, age)
        }
        let threshold = min(180, max(76, width * 0.22))
        guard speed > -220, travel >= threshold ||
                (travel >= 18 && speed >= 520 && travel + speed * 0.16 >= threshold)
        else { return nil }
        return sign < 0 ? 1 : -1
    }

    static func rubberBand(_ distance: CGFloat, limit: CGFloat) -> CGFloat {
        let amount = abs(distance) * 0.48
        return (distance < 0 ? -1 : 1) * limit * amount / (limit + amount)
    }
}

/// Interactive movement changes the model immediately, without implicit animations.
/// Only the short settle after release needs a display link. Every sampled state
/// is also a usable start point if a second gesture interrupts the first.
@MainActor
final class GestureAnimation {
    enum Curve { case easeOut, settle }
    private weak var view: NSView?
    private var link: CADisplayLink?
    private var start: CFTimeInterval = 0
    private var duration: CFTimeInterval = 0
    private var curve = Curve.easeOut
    private var render: ((CGFloat) -> Void)?
    var isRunning: Bool { link != nil }

    func stop() {
        link?.invalidate()
        link = nil
        render = nil
    }

    func run(in view: NSView, duration: CFTimeInterval, curve: Curve = .easeOut,
             frame: @escaping (CGFloat) -> Void) {
        stop()
        guard duration > 0, view.window?.isVisible == true,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { frame(1); return }
        self.view = view
        self.duration = duration
        self.curve = curve
        start = CACurrentMediaTime()
        render = frame
        let link = view.displayLink(target: self, selector: #selector(tick(_:)))
        self.link = link
        link.add(to: .main, forMode: .common)
    }

    @objc private func tick(_ sender: CADisplayLink) {
        guard sender === link, let render else { return }
        let t = view?.window?.isVisible == true ? min(1, max(0, (CACurrentMediaTime() - start) / duration)) : 1
        if t == 1 { stop() }
        // A held object starts and ends at rest. The other gesture tails
        // (such as a flick to the next photo) continue at speed immediately.
        let tail = pow(1 - t, 3)
        render(1 - tail * (curve == .settle ? 1 + 3 * t : 1))
    }
}

func withoutLayerActions(_ changes: () -> Void) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    changes()
    CATransaction.commit()
}

/// Edge scrolling for both blank-area selection surfaces. Keep the pointer in
/// window space and recompute its penetration each display frame. The speed is
/// expressed in points per second and remains independent of display refresh.
@MainActor
final class SelectionAutoscroll {
    private weak var document: NSView?
    private var link: CADisplayLink?
    private var pointer = NSPoint.zero
    private var limit: CGFloat = 0
    private var previous: CFTimeInterval = 0
    private var remainder: CGFloat = 0

    func update(view: NSView, pointer: NSPoint, maximumSpeed: CGFloat) {
        document = view
        self.pointer = pointer
        limit = maximumSpeed
        guard speed != 0 else { stop(); return }
        guard link == nil else { return }
        previous = CACurrentMediaTime()
        let link = view.displayLink(target: self, selector: #selector(tick(_:)))
        self.link = link
        link.add(to: .main, forMode: .common)
    }

    func stop() {
        link?.invalidate()
        link = nil
        remainder = 0
        document = nil
    }

    private var speed: CGFloat {
        guard let document, let scroll = document.enclosingScrollView else { return 0 }
        let viewport = BrowserTransitionSource.viewport(of: scroll, in: document)
        let y = document.convert(pointer, from: nil).y
        let edge = min(18, viewport.height / 4)
        let distance = y - max(viewport.minY + edge, min(viewport.maxY - edge, y))
        return min(limit, max(-limit, distance * 30))
    }

    @objc private func tick(_ sender: CADisplayLink) {
        let velocity = speed
        guard link === sender, velocity != 0, let document, let scroll = document.enclosingScrollView,
              document.window?.isVisible == true else { stop(); return }
        let now = CACurrentMediaTime()
        let delta = velocity * min(0.05, now - previous) + remainder
        previous = now
        // A very shallow edge hover can be less than a backing pixel per frame.
        let scale = document.window?.backingScaleFactor ?? 1
        let step = (delta * scale).rounded(.towardZero) / scale
        remainder = delta - step
        guard step != 0 else { return }
        let clip = scroll.contentView
        let next = clip.constrainBoundsRect(clip.bounds.offsetBy(dx: 0, dy: step))
        guard next.minY != clip.bounds.minY else { stop(); return }
        clip.scroll(to: next.origin)
        scroll.reflectScrolledClipView(clip)
    }
}
