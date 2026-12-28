import AppKit
import PhotoBrowserCore

/// The wall has no horizontal columns offscreen. Let AppKit track a deliberate
/// horizontal swipe there, keeping ordinary and diagonal scrolls native.
@MainActor
final class FolderHistorySwipe {
    typealias Handler = (CGFloat, NSEvent.Phase, Bool, UnsafeMutablePointer<ObjCBool>) -> Void
    typealias Tracker = (NSEvent, CGFloat, CGFloat, @escaping Handler) -> Void

    var track: Tracker = { event, minimum, maximum, handler in
        event.trackSwipeEvent(options: [.clampGestureAmount], dampenAmountThresholdMin: minimum,
                              max: maximum, usingHandler: handler)
    }
    private var motion: SwipeMotion?
    private var generation = 0
    private var ownsSequence = false
    private var cancelled = false
    private var direction = 0
    private var card: HistoryCard?
    private(set) var isTracking = false
    private(set) var destination: URL?
    var cardForTesting: NSView? { card }

    func cancel() {
        generation &+= 1
        motion = nil
        isTracking = false
        direction = 0
        destination = nil
        card?.removeFromSuperview()
        card = nil
    }

    func scroll(_ event: NSEvent, in grid: MediaGridViewController, enabled: @autoclosure () -> Bool,
                back: URL?, forward: URL?, navigate: @escaping (Int, URL) -> Void) -> Bool {
        if !event.momentumPhase.isEmpty { return ownsSequence }
        let phase = event.phase
        if phase.contains(.began) {
            cancel()
            ownsSequence = false
            guard enabled(), !grid.collection.isTrackingGesture, grid.pinch.gesture == nil,
                  event.modifierFlags.intersection([.control, .shift, .command, .option]).isEmpty else { return false }
            motion = SwipeMotion()
        }
        guard !phase.isEmpty else { return false }
        if ownsSequence { return true }
        if phase.isTerminal { motion = nil; return false }
        guard var movement = motion, phase.contains(.began) || phase.contains(.changed) else { return false }
        movement.move(dx: event.scrollingDeltaX, dy: event.scrollingDeltaY, time: event.timestamp)
        switch movement.axis {
        case .vertical:
            motion = nil
            return false
        case .pending:
            motion = movement
            return false
        case .horizontal:
            break
        }
        motion = nil
        ownsSequence = true
        isTracking = true
        cancelled = false
        grid.pinch.clear()
        grid.fileTransition.finish()
        let token = generation
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        track(event, forward == nil ? 0 : -1, back == nil ? 0 : 1) { [weak self, weak grid] value, state, complete, stop in
            guard let self, let grid, self.generation == token else { stop.pointee = true; return }
            if state.contains(.cancelled) || state.contains(.mayBegin) { self.cancelled = true }
            let direction = value > 0 ? -1 : 1
            let folder = direction < 0 ? back : forward
            if complete {
                let shouldOpen = !self.cancelled && abs(value) >= 0.999
                self.cancel()
                if shouldOpen, let folder { navigate(direction, folder) }
                return
            }
            // AppKit reports a successful physical release as .ended. Its
            // subsequent animation can take another 700 ms. Leave this tracking
            // callback before replacing the folder, without waiting for the tail.
            // If a cancellation, new input or a final callback wins, do nothing.
            if state.contains(.ended), !self.cancelled, abs(value) >= 0.001, let folder {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.generation == token, !self.cancelled else { return }
                    self.cancel()
                    navigate(direction, folder)
                }
            }
            if abs(value) < 0.001 {
                self.card?.isHidden = true
                return
            }
            if self.direction != direction {
                self.card?.removeFromSuperview()
                self.destination = folder
                self.direction = direction
                let card = HistoryCard(folder: folder, back: direction < 0)
                grid.view.addSubview(card, positioned: .above, relativeTo: nil)
                self.card = card
            }
            self.card?.show(amount: abs(value), reduced: reduced)
        }
        return true
    }
}

/// A folder name and up to three already resident thumbnails distinguish
/// similarly named shoots. Missing or evicted snapshots never trigger a read.
private final class HistoryCard: AppearanceAwareView {
    private let back: Bool
    private let hasTarget: Bool

    init(folder: URL?, back: Bool) {
        self.back = back
        hasTarget = folder != nil
        let images = folder.map(Self.samples) ?? []
        let height: CGFloat = folder == nil ? 46 : (images.isEmpty ? 72 : 143)
        let width: CGFloat = folder == nil ? 46 : 256
        super.init(frame: CGRect(x: 0, y: 0, width: width, height: height))
        fillColor = .windowBackgroundColor
        borderColor = .separatorColor
        layer?.cornerRadius = folder == nil ? 23 : 18
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1
        layer?.shadowRadius = 9
        layer?.shadowOffset = CGSize(width: 0, height: -3)
        layer?.shadowOpacity = 0.18
        let arrow = NSImageView(frame: CGRect(x: 11, y: height - (folder == nil ? 35 : 48), width: 24, height: 24))
        arrow.image = NSImage(systemSymbolName: back ? "arrow.left" : "arrow.right",
                              accessibilityDescription: back ? L("返回") : L("前进"))?
            .withSymbolConfiguration(.init(pointSize: 17, weight: .medium))
        arrow.contentTintColor = folder == nil ? .tertiaryLabelColor : .controlAccentColor
        addSubview(arrow)
        guard let folder else { return }
        let title = Theme.label(folder.lastPathComponent, size: 14, weight: .semibold, color: .labelColor)
        title.frame = CGRect(x: 47, y: height - 35, width: 196, height: 20)
        let parent = Theme.label(folder.deletingLastPathComponent().path, size: 11)
        parent.frame = CGRect(x: 47, y: height - 53, width: 196, height: 16)
        addSubview(title)
        addSubview(parent)
        for (index, image) in images.enumerated() {
            let tile = CALayer()
            let w = (232 - CGFloat(images.count - 1) * 5) / CGFloat(images.count)
            tile.frame = CGRect(x: 12 + CGFloat(index) * (w + 5), y: 12, width: w, height: 66)
            tile.contentsGravity = .resizeAspectFill
            tile.contents = image
            tile.cornerRadius = 7
            tile.masksToBounds = true
            layer?.addSublayer(tile)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private static func samples(_ folder: URL) -> [CGImage] {
        guard let snapshot = DirectoryIndexCache.shared.memorySnapshot(for: folder) else { return [] }
        var result: [CGImage] = []
        for item in snapshot.items.prefix(48) where item.isDisplayable {
            if let image = ThumbnailMemoryStore.shared.preview(url: item.url, version: item.version, edge: 1)?.image {
                result.append(image)
                if result.count == 3 { break }
            }
        }
        return result
    }

    func show(amount: CGFloat, reduced: Bool) {
        guard let host = superview else { return }
        let progress = min(1, amount / (hasTarget ? 1 : 0.14))
        let travel = hasTarget ? min(104, host.bounds.width * 0.14) : 20
        let inset = reduced ? 18 : 6 + travel * progress
        let target = back ? inset : host.bounds.width - bounds.width - inset
        withoutLayerActions {
            isHidden = false
            alphaValue = min(hasTarget ? 1 : 0.82, progress * 6)
            setFrameOrigin(CGPoint(x: target, y: round(host.bounds.midY - bounds.height / 2)))
        }
    }
}
