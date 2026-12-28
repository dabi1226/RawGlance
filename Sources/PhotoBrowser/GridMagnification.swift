import AppKit
import PhotoBrowserCore

/// Compare the size in the user's hand to the actual tile sizes. The jump
/// from five columns to three is much larger than the one from nine to seven.
struct GridMagnification {
    let initial: GridZoom
    private(set) var target: GridZoom
    private(set) var amount: CGFloat = 0
    private let scales: [CGFloat]
    private let inwardGain: CGFloat

    init(_ tier: GridZoom, width: CGFloat) {
        initial = tier
        target = tier
        let size = tier.photoArea(in: width)
        scales = GridZoom.allCases.map { $0.photoArea(in: width) / size }
        // The inward range is finite. Preserve a deliberate full pinch
        // from three to nine without making the denser tiers twitchy.
        inwardGain = max(0.56, (1 - scales[0]) / 0.90)
    }

    mutating func add(_ delta: CGFloat) {
        guard (amount + delta).isFinite else { return }
        amount += delta
        track(size: scale)
    }

    mutating func track(size value: CGFloat) {
        var tier = target.rawValue
        // Move two thirds of the way to a neighbour to select it. Reversing
        // uses the same rule from that neighbour, leaving a quiet middle band.
        func boundary(to next: Int) -> CGFloat {
            scales[tier] + (scales[next] - scales[tier]) * (2 / 3)
        }
        while tier < GridZoom.three.rawValue, value >= boundary(to: tier + 1) { tier += 1 }
        while tier > GridZoom.nine.rawValue, value <= boundary(to: tier - 1) { tier -= 1 }
        target = GridZoom(rawValue: tier) ?? initial
    }

    var scale: CGFloat {
        let value = 1 + amount * (amount < 0 ? inwardGain : BrowseMagnification.gain)
        // A nine-column thumbnail is less than a third the size of a
        // three-column one. Keep the initial fine control, then let a
        // sustained spread cover the larger steps without a second grip.
        if amount > 0.45, initial == .nine || initial == .seven {
            let extra = amount - 0.45
            let requested = value + 0.8 * extra * extra
            let largest = scales[GridZoom.three.rawValue]
            let cushion = largest * 0.1
            let knee = largest - cushion
            guard requested > knee else { return requested }
            return largest - cushion / (1 + (requested - knee) / cushion)
        }
        let limit = min(scales[GridZoom.three.rawValue], max(scales[GridZoom.nine.rawValue], value))
        return limit + SwipeMotion.rubberBand(value - limit, limit: limit * 0.075)
    }
}

/// A presentation-only transform: the clip's bounds, layout attributes, hit
/// testing, scroll history and thumbnail demand all stay at the source tier.
@MainActor
final class GridPinchFeedback {
    private let settle = GestureAnimation()
    private weak var content: CALayer?
    private var original = CATransform3DIdentity
    private var pivot = CGPoint.zero
    private var protectedArea: (cell: CGRect, viewport: CGRect)?
    private var focusCenter: CGPoint?
    private var pickup: CGFloat = 1
    private var pickupRemaining: CGFloat = 0
    var makePreview: (() -> GridPinchPreview?)?
    private(set) var preview: GridPinchPreview?
    private var originalOpacity: Float = 1
    private var preparation: CADisplayLink?
    /// The hover point can centre live rows without becoming a selection.
    /// Only a selected file can travel independently on release.
    enum Anchor: Equatable {
        case top
        case pointer
        case selection(Int)
    }
    private(set) var anchor = Anchor.top
    var anchorIndex: Int? {
        if case let .selection(index) = anchor { return index }
        return nil
    }
    private(set) var scale: CGFloat = 1
    private(set) var gesture: GridMagnification?
    var isSettling: Bool { settle.isRunning }

    func begin(in collection: NSCollectionView, tier: GridZoom, focus: Anchor, anchor: CGPoint,
               focusFrame: CGRect?, viewport: CGRect) {
        guard let layer = collection.layer else { return }
        if content !== layer || !settle.isRunning {
            clear()
            original = layer.sublayerTransform
            originalOpacity = layer.opacity
        }
        if scale == 1 {
            // A sublayer transform is relative to the parent layer's anchor.
            let x = layer.bounds.minX + layer.bounds.width * layer.anchorPoint.x
            let y = layer.bounds.minY + layer.bounds.height * layer.anchorPoint.y
            pivot = CGPoint(x: anchor.x - x, y: anchor.y - y)
            protectedArea = focusFrame.map { ($0.offsetBy(dx: -x, dy: -y), viewport.offsetBy(dx: -x, dy: -y)) }
        }
        settle.stop()
        discardPictures()
        content = layer
        pickup = scale
        pickupRemaining = remaining
        self.anchor = focus
        gesture = GridMagnification(tier, width: viewport.width)
    }

    func update(_ delta: CGFloat, host: NSView) {
        guard var gesture else { return }
        gesture.add(delta)
        self.gesture = gesture
        withoutLayerActions {
            // Catch a returning wall without reversing direction under the
            // fingers. Carry a same-direction pickup, eat into it on reversal.
            let offset = pickup - 1
            let relative = gesture.scale - 1
            let span = relative * offset >= 0 ? 1 + abs(offset) : max(0.12, abs(offset))
            let carry = offset * max(0, 1 - abs(relative) / span)
            apply(gesture.scale + carry)
            // If a second pinch caught a moving tile, finish its old movement
            // with the new fingers. Never leave it suspended over another row.
            let residual = pickupRemaining * max(0, 1 - abs(gesture.amount) / 0.15)
            if residual < self.remaining { placeCells(residual) }
            if delta != 0 { previewDensity(gesture, in: host) }
        }
    }

    private func previewDensity(_ value: GridMagnification, in host: NSView) {
        let inward = value.initial != .nine && value.amount < -0.04
        let outward = value.initial != .three && value.amount > 0.08
        if preview == nil, inward || outward,
           let plane = makePreview?(), let parent = host.layer {
            preview = plane
            plane.layer.isHidden = true
            parent.addSublayer(plane.layer)
            if !plane.isReady {
                let link = host.displayLink(target: self, selector: #selector(prepareRows(_:)))
                preparation = link
                link.add(to: .main, forMode: .common)
            }
        }
        guard let preview else { return }
        // On the last step back, the new arrangement can already be very
        // close to 1×. Keep its slots until lift so this step can dissolve too.
        let show = (preview.hasReflowed || value.target != value.initial || scale < 0.96 || scale > 1.09) && remaining == 0
        preview.layer.isHidden = !show
        content?.opacity = show ? 0 : originalOpacity
        if show { preview.place(scale: scale, target: value.target, focus: focusCenter) }
    }

    /// Submit cached textures a few at a time. Switching layouts on
    /// finger-up can reuse them without a batch upload of several rows.
    @objc private func prepareRows(_ link: CADisplayLink) {
        guard link === preparation else { return }
        if let preview, !preview.isReady, gesture != nil {
            let count = min(3, max(1, Int((link.targetTimestamp - link.timestamp) * 180)))
            withoutLayerActions { preview.prepareRows(count) }
        } else {
            link.invalidate()
            preparation = nil
        }
    }

    private func apply(_ value: CGFloat) {
        scale = value
        var x = pivot.x * (1 - value), y = pivot.y * (1 - value)
        if let (cell, viewport) = protectedArea {
            // Keep a visible selection within the usable viewport while the
            // fingers are down. Never pull an already clipped edge into view
            // at gesture start, or change the actual scroll origin to do it.
            func constrain(_ proposed: CGFloat, _ low: CGFloat, _ high: CGFloat,
                           _ leading: CGFloat, _ trailing: CGFloat) -> CGFloat {
                let minimum = min(leading, low) - low * value
                let maximum = max(trailing, high) - high * value
                return min(max(proposed, minimum), max(minimum, maximum))
            }
            x = constrain(x, cell.minX, cell.maxX, viewport.minX, viewport.maxX)
            y = constrain(y, cell.minY, cell.maxY, viewport.minY, viewport.maxY)
            focusCenter = CGPoint(x: cell.midX * value + x - viewport.minX,
                y: viewport.maxY - (cell.minY + cell.width / 2) * value - y)
        }
        let transform = CATransform3DScale(CATransform3DMakeTranslation(x, y, 0), value, value, 1)
        content?.sublayerTransform = CATransform3DConcat(transform, original)
    }

    func rebound(in host: NSView) {
        var returning = gesture
        gesture = nil
        let from = scale
        let amount = remaining
        settle.run(in: host, duration: 0.23, curve: .settle) { [weak self, weak host] t in
            guard let self, let host else { return }
            if t == 1 { self.clear() }
            else {
                withoutLayerActions {
                    self.apply(from + (1 - from) * t)
                    returning?.track(size: self.scale)
                    if let returning { self.previewDensity(returning, in: host) }
                    self.placeCells(amount * (1 - t))
                }
            }
        }
    }

    /// Only the *new* visible items animate. A snapshot fade here used to
    /// briefly show both grids and restore the old scale before the first frame.
    /// The priority tile inherits the actual crop position from finger-up.
    private struct Tile {
        let layer: CALayer
        let start: CGAffineTransform
        let anchor: Bool
        let visibilityAtLift: Float
        let depth: CGFloat
        let opacity: Float
    }
    private var tiles: [Tile] = []
    private var fadingPictures: [CALayer] = []
    private var unclipped: [NSView] = []
    private var remaining: CGFloat = 0

    func land(in collection: NSCollectionView, host: NSView, index: Int?, from frame: CGRect?,
              oldArea: CGFloat, preview: GridPinchPreview?, inPlace: Bool) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, host.window?.isVisible == true,
              let root = collection.layer else { return }
        content = root
        original = root.sublayerTransform
        originalOpacity = root.opacity
        for case let cell as MediaGridItem in collection.visibleItems() {
            guard let layer = cell.view.layer, !cell.view.isHidden,
                  CATransform3DIsIdentity(layer.sublayerTransform) else { continue }
            let photo = cell.photoBounds
            guard photo.width > 0 else { continue }
            guard let row = collection.indexPath(for: cell)?.item else { continue }
            let anchor = frame != nil && row == index
            let shown = inPlace ? nil : (anchor ? frame : preview?.displayedFrame(at: row))
            let source = shown.map { cell.view.convert($0, from: host) } ?? photo
            if shown != nil && cell.view.clipsToBounds {
                // Only tiles with a known start frame can travel outside
                // their final box. Their own image masks continue to clip.
                unclipped.append(cell.view)
                cell.view.clipsToBounds = false
            }
            let ratio = shown != nil ? source.width / photo.width : min(1, max(0.78, oldArea / photo.width))
            let ox = layer.bounds.minX + layer.bounds.width * layer.anchorPoint.x
            let oy = layer.bounds.minY + layer.bounds.height * layer.anchorPoint.y
            let start = CGAffineTransform(a: ratio, b: 0, c: 0, d: ratio,
                tx: source.midX - ox - (photo.midX - ox) * ratio,
                ty: source.midY - oy - (photo.midY - oy) * ratio)
            // A new column may still be fading in when the fingers lift.
            // Continue from the window's current opacity on the real cell.
            let visibility: Float
            if inPlace {
                // Never dim the entire wall. Dissolve only the picture that
                // occupied this screen slot, clipped to the new cell's bounds.
                visibility = 1
                if let preview {
                    let destination = cell.view.convert(photo, to: host)
                    if let old = preview.takePicture(near: destination, replacing: row),
                       cell.dissolvePicture(old) { fadingPictures.append(old) }
                }
            } else {
                visibility = anchor ? 1 : preview?.visibility(at: row) ?? (shown == nil ? 0.56 : 1)
            }
            tiles.append(Tile(layer: layer, start: start, anchor: anchor, visibilityAtLift: visibility,
                              depth: layer.zPosition, opacity: layer.opacity))
        }
        placeCells(1)
        settle.run(in: host, duration: inPlace ? GridAnimation.pinchDissolve : 0.28, curve: .settle) { [weak self] t in
            guard let self else { return }
            if t == 1 { self.clear() }
            else { withoutLayerActions { self.placeCells(1 - t) } }
        }
    }

    private func placeCells(_ amount: CGFloat) {
        remaining = amount
        for picture in fadingPictures { picture.opacity = Float(amount) * 0.48 }
        if amount == 0 { discardPictures() }
        for tile in tiles {
            let s = 1 + (tile.start.a - 1) * amount
            let transform = CGAffineTransform(a: s, b: 0, c: 0, d: s,
                tx: tile.start.tx * amount, ty: tile.start.ty * amount)
            tile.layer.sublayerTransform = CATransform3DMakeAffineTransform(transform)
            if tile.anchor { tile.layer.zPosition = amount == 0 ? tile.depth : 1 }
            else if tile.visibilityAtLift < 1 {
                tile.layer.opacity = tile.opacity * (1 - Float(amount) * (1 - tile.visibilityAtLift))
            }
        }
    }

    func discardPictures() {
        for picture in fadingPictures { picture.removeFromSuperlayer() }
        fadingPictures.removeAll(keepingCapacity: true)
    }

    func clear() {
        settle.stop()
        gesture = nil
        anchor = .top
        scale = 1
        protectedArea = nil
        focusCenter = nil
        makePreview = nil
        preparation?.invalidate()
        preparation = nil
        withoutLayerActions {
            preview?.layer.removeFromSuperlayer()
            preview = nil
            content?.opacity = originalOpacity
            content?.sublayerTransform = original
            placeCells(0)
            for view in unclipped { view.clipsToBounds = true }
            unclipped.removeAll(keepingCapacity: true)
            tiles.removeAll(keepingCapacity: true)
        }
        self.content = nil
    }
}

/// Temporary layout in viewport coordinates. Only one slot per file,
/// including the tiles crossing a row boundary. The collection view and
/// scroll history stay at the original tier until the gesture is committed.
@MainActor
final class GridPinchPreview {
    let layer = CALayer()
    private struct Layout {
        let area: CGFloat
        let caption: CGFloat
        let gap: CGFloat
        let anchorY: CGFloat
        let pointerSlot: CGPoint?
    }
    /// The outer layer follows the fingers. Core Animation can dissolve
    /// the inner layer without leaving a snapshot behind at the old scale.
    private struct Slot {
        let layer = CALayer()
        let content = CALayer()

        init(box: CGRect) {
            layer.bounds = box
            content.frame = box
            layer.addSublayer(content)
        }
    }
    private let index: Int
    private let count: Int
    private var column: Int
    private var atDocumentEdge = false
    private(set) var arrangement: GridZoom
    var matchesDocumentRows: Bool { column == index % arrangement.columns }
    private let layouts: [Layout]
    private let indices: Range<Int>
    private let tier: GridZoom
    private let area: CGFloat
    private let caption: CGFloat
    private var slots: [Slot] = []
    private var labels: [CALayer] = []
    /// Centre of column zero on the row containing the preview reference.
    /// This is independent of the file currently occupying that slot.
    private struct Placement {
        let origin: CGPoint
        let spacing: CGSize
        let columns: Int
        let column: Int
    }
    private var placement: Placement?
    private var consumed = Set<Int>()
    private(set) var hasReflowed = false
    private let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    private var pending: [(index: Int, layer: CALayer, image: CGImage, icon: CALayer)] = []
    private static let entryKey = "pinchColumnEntry"
    var isReady: Bool { pending.isEmpty }

    init(initial: GridZoom, index: Int, scrollIndex: Int, viewport: CGRect, count: Int, captions: Bool,
         pointer: CGPoint?,
         offset: (CGRect, CGFloat) -> CGFloat) {
        self.index = index
        self.count = count
        column = index % initial.columns
        tier = initial
        arrangement = initial
        area = initial.photoArea(in: viewport.width)
        caption = captions ? initial.captionHeight + 4 : 0
        var first = index, last = index + 1
        var stops: [Layout] = []
        for zoom in GridZoom.allCases {
            let n = zoom.columns, gap = zoom.gap
            let side = zoom.photoArea(in: viewport.width)
            let band = captions ? zoom.captionHeight + 4 : 0
            let pitch = side + band + gap
            let rect = CGRect(x: gap + CGFloat(scrollIndex % n) * (side + gap),
                y: gap + CGFloat(scrollIndex / n) * pitch, width: side, height: side + band)
            let top = offset(rect, gap + CGFloat((count + n - 1) / n) * pitch)
            first = min(first, max(0, Int(floor((top - gap) / pitch)) - 1) * n)
            last = max(last, (Int(ceil((top + viewport.height) / pitch)) + 1) * n)
            let focusY = gap + CGFloat(index / n) * pitch + side / 2
            let anchorY = viewport.height - (focusY - top)
            // A hover is a place on screen. At each tier use the nearest
            // real slot to that place instead of pulling the document there.
            let slot = pointer.map { point in
                let first = gap + side / 2
                let col = max(0, min(CGFloat(n - 1), ((point.x - first) / (side + gap)).rounded()))
                let row = ((point.y - anchorY) / pitch).rounded()
                return CGPoint(x: first + col * (side + gap), y: anchorY + row * pitch)
            }
            stops.append(Layout(area: side, caption: band, gap: gap, anchorY: anchorY, pointerSlot: slot))
        }
        // A pointer in the middle of a scrolled wall may be far from the
        // top item used to restore the document. Cover its neighbourhood too.
        if scrollIndex != index, let densest = stops.first {
            let n = GridZoom.nine.columns
            let pitch = densest.area + densest.gap + densest.caption
            let y = max(0, min(viewport.height, stops[initial.rawValue].anchorY))
            first = min(first, max(0, index - (Int(ceil((viewport.height - y) / pitch)) + 1) * n))
            last = max(last, index + (Int(ceil(y / pitch)) + 1) * n)
        }
        indices = first..<min(count, last)
        layouts = stops
        layer.frame = viewport
        layer.masksToBounds = true
        layer.zPosition = 2
    }

    func displayedFrame(at index: Int) -> CGRect? {
        guard !layer.isHidden, indices.contains(index) else { return nil }
        let i = index - indices.lowerBound
        guard slots.indices.contains(i) else { return nil }
        return slots[i].layer.frame.offsetBy(dx: layer.frame.minX, dy: layer.frame.minY)
    }

    fileprivate func visibility(at index: Int) -> Float? {
        guard !layer.isHidden, indices.contains(index) else { return nil }
        let slot = slots[index - indices.lowerBound]
        guard slot.layer.animation(forKey: Self.entryKey) != nil else { return slot.content.opacity }
        return (slot.layer.presentation()?.opacity ?? 0) * slot.content.opacity
    }

    /// Resolve by position rather than file. A provisional and a permanent
    /// row can differ by many files, even with identical column counts.
    fileprivate func takePicture(near frame: CGRect, replacing file: Int) -> CALayer? {
        guard !layer.isHidden, let placement,
              frame.intersects(layer.frame) else { return nil }
        let col = Int(((frame.midX - placement.origin.x) / placement.spacing.width).rounded())
        let row = Int(((placement.origin.y - frame.midY) / placement.spacing.height).rounded())
        guard (0..<arrangement.columns).contains(col) else { return nil }
        let source = index - column + row * arrangement.columns + col
        guard indices.contains(source), source != file, consumed.insert(source).inserted else { return nil }
        let slot = slots[source - indices.lowerBound]
        let oldFrame = slot.layer.frame.offsetBy(dx: layer.frame.minX, dy: layer.frame.minY)
        guard oldFrame.intersects(layer.frame), slot.content.opacity > 0.9,
              abs(frame.midX - oldFrame.midX) < frame.width * 0.3,
              abs(frame.midY - oldFrame.midY) < frame.height * 0.3,
              slot.layer.animation(forKey: Self.entryKey) == nil,
              let picture = slot.content.sublayers?.first, picture.contents != nil,
              picture.borderWidth == 0 else { return nil }
        return picture
    }

    func prepare(wall: MediaGridViewController, session: BrowserSession) {
        let emphasized = wall.collection.emphasizesSelection
        let radius = wall.style.cornerRadius(for: tier, photoArea: area)
        let scale = wall.view.window?.backingScaleFactor ?? 2
        let visible = Set(wall.visibleIndexes)
        let art = PinchArtwork(tier: tier, scale: scale, width: layer.bounds.width)
        wall.view.effectiveAppearance.performAsCurrentDrawingAppearance {
            let line = Theme.separator.cgColor
            let selected = (emphasized ? NSColor.selectedContentBackgroundColor : .unemphasizedSelectedContentBackgroundColor).cgColor
            let text = NSColor.secondaryLabelColor.cgColor
            let box = CGRect(x: 0, y: 0, width: area, height: area)
            slots.reserveCapacity(indices.count)
            for index in indices {
                let slot = Slot(box: box)
                slots.append(slot)
                layer.addSublayer(slot.layer)
                guard let item = session.item(at: index) else { continue }
                let container = slot.content
                let shape = CALayer()
                let focused = session.selection.contains(index)
                let onScreen = visible.contains(index)
                let cell = onScreen ? wall.collection.item(at: IndexPath(item: index, section: 0)) as? MediaGridItem : nil
                let held = cell?.pinchContent(for: item)
                let image = held?.image ?? wall.pinchImage(at: index, item: item)
                let collage = item.isDirectory && image != nil
                shape.frame = box
                if let image {
                    shape.contentsGravity = .resizeAspectFill
                    shape.minificationFilter = .trilinear
                    shape.frame = wall.style == .square || item.isDirectory ? box :
                        BrowserTransitionSource.imageRect(for: image, in: box, fill: false)
                }
                shape.cornerRadius = radius
                shape.masksToBounds = true
                shape.borderColor = focused ? selected : line
                shape.borderWidth = focused ? 3 : (collage ? 1 : 0)
                container.addSublayer(shape)
                if let image, onScreen {
                    shape.contents = image
                } else {
                    // Keep the type visible even for rows whose decoded
                    // pixels will be submitted on a later display refresh.
                    let icon = art.icon(for: item, in: box)
                    container.addSublayer(icon)
                    if let image {
                        pending.append((index, shape, image, icon))
                    } else if let type = MediaIcon.badgeText(for: item) {
                        let label = art.typeLabel(type, below: icon.frame, in: box)
                        container.addSublayer(label)
                        labels.append(label)
                    }
                }
                if collage { art.addFolderShade(to: shape) }
                if item.isNativelyPlayableVideo, let badge = art.duration(for: item, known: held?.duration, in: box) {
                    container.addSublayer(badge)
                    labels.append(badge)
                }
                if image != nil, session.photoCatalog.isLiveComponent(item),
                   let badge = art.liveBadge(in: shape.frame) {
                    container.addSublayer(badge)
                    labels.append(badge)
                }
                if caption > 0 || item.isDirectory {
                    let label = CATextLayer()
                    label.string = item.name
                    let font = NSFont.systemFont(ofSize: tier.captionFont + (item.isDirectory ? 1 : 0),
                        weight: item.isDirectory ? .semibold : (focused ? .medium : .regular))
                    label.font = font as CTFont
                    label.fontSize = font.pointSize
                    if item.isDirectory {
                        label.foregroundColor = (collage ? NSColor.white :
                            (focused && emphasized ? Theme.accent : Theme.primaryText)).cgColor
                    } else {
                        label.foregroundColor = focused && emphasized ? NSColor.alternateSelectedControlTextColor.cgColor : text
                    }
                    label.contentsScale = scale
                    label.truncationMode = .middle
                    label.alignmentMode = .center
                    label.anchorPoint = CGPoint(x: 0.5, y: item.isDirectory ? 0 : 1)
                    label.frame = CGRect(x: box.minX + 2, y: box.minY + (item.isDirectory ? 4 : -caption),
                                         width: max(0, box.width - 4), height: tier.captionHeight)
                    if focused && !item.isDirectory {
                        label.backgroundColor = selected
                        label.cornerRadius = 4
                    }
                    container.addSublayer(label)
                    labels.append(label)
                }
            }
        }
        // At the bottom of a long directory the first prepared row can be
        // several screens away. Upload the neighbours of the focus first.
        pending.sort { abs($0.index - index) > abs($1.index - index) }
    }

    func prepareRows(_ count: Int) {
        for _ in 0..<count {
            guard let row = pending.popLast() else { break }
            if !reduceMotion, !layer.isHidden, let content = row.layer.superlayer,
               content.superlayer?.frame.intersects(layer.bounds) == true,
               content.animation(forKey: kCATransition) == nil {
                content.add(contentFade, forKey: kCATransition)
            }
            row.layer.contents = row.image
            row.icon.removeFromSuperlayer()
        }
    }

    private lazy var contentFade: CATransition = {
        let fade = CATransition()
        fade.type = .fade
        fade.duration = GridAnimation.pinchDissolve
        fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        return fade
    }()

    private func position(of file: Int) -> (row: Int, column: Int) {
        let n = arrangement.columns
        let relative = file - index + column
        let slot = (relative % n + n) % n
        return ((relative - slot) / n, slot)
    }

    /// A hovered file can wrap from the left edge all the way to the
    /// right in a partial last row. Match the occupied screen slots, not
    /// the path of that file. Only a real selection has its own anchor.
    private func exchangeSlots(from old: Placement, to next: Placement, selected: Bool) {
        let shift: Int, rowShift: Int
        if selected {
            shift = old.column - next.column
            rowShift = 0
        } else {
            let dy = (old.origin.y - next.origin.y) / ((old.spacing.height + next.spacing.height) / 2)
            shift = (old.columns - next.columns) / 2
            rowShift = Int(dy.rounded())
        }
        var sources = [Int?](repeating: nil, count: slots.count)
        var used = [Bool](repeating: false, count: slots.count)
        for (i, file) in indices.enumerated() {
            let place = position(of: file)
            let previous = place.column + shift
            guard (0..<old.columns).contains(previous) else { continue }
            let previousFile = index - old.column + (place.row + rowShift) * old.columns + previous
            guard indices.contains(previousFile) else { continue }
            let source = previousFile - indices.lowerBound
            sources[i] = source
            used[source] = true
        }
        // Unmatched files and slots are equal in number. Move the existing
        // sublayers once per crossing, including any pending icon or caption.
        let before = slots
        let artwork = before.map { $0.content.sublayers }
        var spare = before.indices.filter { !used[$0] }.makeIterator()
        for i in before.indices where sources[i] != i { before[i].content.sublayers = nil }
        let enter = CABasicAnimation(keyPath: "opacity")
        enter.fromValue = 0
        enter.toValue = 1
        enter.duration = contentFade.duration
        enter.timingFunction = contentFade.timingFunction
        for i in before.indices where sources[i] != i {
            guard let source = sources[i] ?? spare.next() else { continue }
            let slot = before[source]
            slots[i] = slot
            slot.layer.removeAnimation(forKey: Self.entryKey)
            slot.content.sublayers = artwork[i]
            if sources[i] == nil {
                slot.content.removeAnimation(forKey: kCATransition)
                slot.layer.add(enter, forKey: Self.entryKey)
            } else if slot.layer.frame.intersects(layer.bounds) {
                slot.content.add(contentFade, forKey: kCATransition)
            } else {
                slot.content.removeAnimation(forKey: kCATransition)
            }
        }
    }

    /// Rewrap around the photograph in hand at *every* step. The provisional
    /// row can start before or after a real row boundary, but each file owns
    /// exactly one slot. The document order and scroll origin never change.
    func place(scale: CGFloat, target: GridZoom, focus: CGPoint?) {
        let size = area * scale
        let upper = layouts.firstIndex { $0.area >= size } ?? layouts.count - 1
        let a = layouts[upper]
        let b = layouts[max(0, upper - 1)]
        let t = max(0, min(1, (a.area - size) / max(1, a.area - b.area)))
        func mix(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + t * (b - a) }
        let pitch = size + mix(a.gap, b.gap)
        let rowHeight = pitch + mix(a.caption, b.caption)
        let transform = CATransform3DMakeScale(scale, scale, 1)
        let pointer = layouts[target.rawValue].pointerSlot
        let n = target.columns
        if arrangement != target {
            arrangement = target
            column = index % n
            atDocumentEdge = false
            if let point = pointer ?? focus, target != tier {
                // Freeze the slot at the crossing. Small movements around a
                // threshold must not move an entire row back and forth.
                let slot = min(n - 1, max(0, Int(point.x / layer.bounds.width * CGFloat(n))))
                let rowsBelow = (count - 1 - index + min(slot, column)) / n
                // Leave the true partial last row intact when it is in
                // reach, and never centre by inventing files before zero.
                atDocumentEdge = index < slot || point.y + size / 2 >= CGFloat(rowsBelow) * rowHeight
                if !atDocumentEdge { column = slot }
            }
            hasReflowed = true
        }
        let centred = layer.bounds.midX + CGFloat(column - n / 2) * pitch
        var x = focus?.x ?? centred
        if atDocumentEdge, focus != nil {
            x = max(size / 2, min(layer.bounds.width - size / 2, centred))
        }
        var y = focus?.y ?? mix(a.pointerSlot?.y ?? a.anchorY, b.pointerSlot?.y ?? b.anchorY)
        if scale < 1, focus != nil || pointer != nil {
            // Respect the top and bottom of the actual file list, even for
            // an off-centre focus or a partially clipped first row.
            let first = (index - column + n - 1) / n
            let last = (count - 1 - index + column) / n
            let low = layer.bounds.height - CGFloat(first) * rowHeight - size / 2 - mix(a.gap, b.gap)
            let high = CGFloat(last) * rowHeight + size / 2 + mix(a.caption, b.caption) + mix(a.gap, b.gap)
            y = max(low, min(high, y))
        }
        let width = layer.bounds.width
        let origin = CGPoint(x: layer.frame.minX + x - CGFloat(column) * pitch, y: layer.frame.minY + y)
        let next = Placement(origin: origin, spacing: CGSize(width: pitch, height: rowHeight), columns: n, column: column)
        if let placement, placement.columns != n, !reduceMotion {
            exchangeSlots(from: placement, to: next, selected: focus != nil)
        }
        placement = next
        let softenEdges = !reduceMotion && n > 3 && size > layouts[target.rawValue].area
        for (file, slot) in zip(indices, slots) {
            let place = position(of: file)
            let cx = x + CGFloat(place.column - column) * pitch
            slot.layer.position = CGPoint(x: cx, y: y - CGFloat(place.row) * rowHeight)
            slot.layer.transform = transform
            // Columns leaving at the sides have no successor to dissolve
            // into. Fade the clipped sliver with the fingers, in either
            // direction. Never dim the photograph being held.
            var opacity: Float = 1
            if softenEdges, place.column == 0 || place.column == n - 1, focus == nil || file != index {
                let visible = 0.5 + min(cx, width - cx) / size
                let t = Float(max(0, min(1, (visible - 0.15) / 0.5)))
                opacity = t * t * (3 - 2 * t)
            }
            if slot.content.opacity != opacity { slot.content.opacity = opacity }
        }
        // Do not enlarge filenames into the row below when a user spreads
        // across multiple tiers. No re-typesetting on each input event.
        let labelScale = 1 / max(1, scale)
        let text = CATransform3DMakeScale(labelScale, labelScale, 1)
        for label in labels { label.transform = text }
    }
}

/// Created once per preview. Reuse a type's image across the visible and
/// prepared rows, without mounting cells or starting metadata requests.
@MainActor
private final class PinchArtwork {
    private let tier: GridZoom
    private let scale: CGFloat
    private let iconEdge: CGFloat
    private var icons: [ObjectIdentifier: CGImage] = [:]
    private var durations: [String: CGImage] = [:]
    private var live: CGImage?

    init(tier: GridZoom, scale: CGFloat, width: CGFloat) {
        self.tier = tier
        self.scale = scale
        let side = GridZoom.three.documentIconSide(photoArea: GridZoom.three.photoArea(in: width))
        iconEdge = min(384, ceil(side * scale))
    }

    func icon(for item: MediaItem, in box: CGRect) -> CALayer {
        let layer = CALayer()
        layer.frame = tier.iconRect(in: box, document: MediaIcon.prefersDocumentIcon(for: item))
        layer.contentsGravity = .resizeAspect
        let icon = MediaIcon.gridIcon(for: item)
        guard let image = icon.image else { return layer }
        let key = ObjectIdentifier(image)
        if icons[key] == nil {
            // For each document type ask for the representation used by
            // NSImageView at this *point* size. Requesting a larger bitmap
            // can synchronously render a new system icon on the first pinch.
            if icon.tint == nil {
                var rect = layer.bounds
                icons[key] = image.cgImage(forProposedRect: &rect, context: nil, hints: nil)
            }
            if icons[key] == nil { icons[key] = pixels(image, tint: icon.tint, edge: iconEdge) }
        }
        layer.contents = icons[key]
        return layer
    }

    func typeLabel(_ text: String, below icon: CGRect, in box: CGRect) -> CATextLayer {
        let label = CATextLayer()
        let font = NSFont.systemFont(ofSize: max(9, tier.captionFont - 1), weight: .semibold)
        label.font = font as CTFont
        label.fontSize = font.pointSize
        label.string = text
        label.foregroundColor = NSColor.tertiaryLabelColor.cgColor
        label.contentsScale = scale
        label.alignmentMode = .center
        label.truncationMode = .middle
        label.anchorPoint = CGPoint(x: 0.5, y: 1)
        let height = ceil(font.ascender - font.descender) + 1
        label.frame = CGRect(x: 6, y: max(0, icon.minY - 6 - height), width: max(0, box.width - 12), height: height)
        return label
    }

    func addFolderShade(to shape: CALayer) {
        let shade = CAGradientLayer()
        shade.colors = [NSColor.black.withAlphaComponent(0.55).cgColor, NSColor.clear.cgColor]
        shade.frame = CGRect(x: 0, y: 0, width: shape.bounds.width, height: min(48, shape.bounds.height * 0.45))
        shape.addSublayer(shade)
    }

    func duration(for item: MediaItem, known: String?, in box: CGRect) -> CALayer? {
        let text = known ?? VideoPosterStore.shared.cachedInfo(for: item.url, stamp: item.version)?.durationText
        guard let text, !text.isEmpty else { return nil }
        let mark = VideoDurationDrawing(text: text, fontSize: max(10, tier.captionFont))
        let size = mark.preferredSize
        if durations[text] == nil {
            durations[text] = bitmap(size: size, scale: scale, draw: mark.draw(in:))
        }
        let layer = CALayer()
        layer.anchorPoint = CGPoint(x: 1, y: 0)
        layer.bounds = CGRect(origin: .zero, size: size)
        layer.position = CGPoint(x: box.maxX - 8, y: box.minY + 10)
        layer.contents = durations[text]
        return layer
    }

    func liveBadge(in photo: CGRect) -> CALayer? {
        let side: CGFloat = 20
        guard let frame = LiveComponentBadge.placement(in: photo, side: side) else { return nil }
        if live == nil, let glyph = LiveComponentBadge.glyph(side: side) {
            live = pixels(glyph, tint: .white, edge: ceil(glyph.size.width * scale))
        }
        let badge = CALayer()
        badge.anchorPoint = CGPoint(x: 0, y: 1)
        badge.frame = frame
        badge.backgroundColor = NSColor.black.withAlphaComponent(0.54).cgColor
        badge.cornerRadius = side / 2
        badge.contentsScale = scale
        badge.contentsGravity = .center
        badge.contents = live
        return badge
    }

    private func pixels(_ image: NSImage, tint: NSColor?, edge: CGFloat) -> CGImage? {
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

    private func bitmap(size: CGSize, scale: CGFloat, draw: (CGRect) -> Void) -> CGImage? {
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
