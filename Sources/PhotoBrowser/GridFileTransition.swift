import AppKit
import QuartzCore

/// File changes are already committed when the wall moves. Only the presentation of
/// visible cells changes. The collection, selection and scroll view keep their real geometry.
@MainActor
final class GridFileTransition {
    private static let key = "RawGlance.fileChange"
    static let duration: CFTimeInterval = 0.36
    private static let timing = CAMediaTimingFunction(controlPoints: 0.20, 0.82, 0.25, 1)

    struct Change {
        let removed: Set<URL>
        let inserted: Set<URL>
    }

    struct Snapshot {
        fileprivate var frames: [URL: CGRect] = [:]
        fileprivate var opacity: [URL: Float] = [:]
        fileprivate var fading: [URL: CALayer] = [:]
    }

    private var moving: [CALayer] = []
    private(set) var fading: [URL: CALayer] = [:]
    private var generation = 0
    var isAnimating: Bool { !moving.isEmpty || !fading.isEmpty }

    /// A second deletion can arrive while the preceding row is still sliding.
    /// Read the displacement in the cell's own parent, including flipped collections.
    private func displacement(of cell: MediaGridItem) -> CGPoint {
        guard let layer = cell.view.layer, layer.animation(forKey: Self.key) != nil,
              let current = layer.presentation() else { return .zero }
        return CGPoint(x: current.position.x - layer.position.x, y: current.position.y - layer.position.y)
    }

    /// 补位过程中打开大图，应从屏幕上此刻的照片起步。父视图与过渡容器可能翻转方向不同。
    func presentedSource(_ source: BrowserTransitionSource, of cell: MediaGridItem,
                         in container: NSView) -> BrowserTransitionSource {
        let delta = displacement(of: cell)
        guard delta != .zero, let parent = cell.view.superview else { return source }
        let origin = container.convert(CGPoint.zero, from: parent)
        let current = container.convert(delta, from: parent)
        let dx = current.x - origin.x, dy = current.y - origin.y
        return BrowserTransitionSource(image: source.image, frame: source.frame.offsetBy(dx: dx, dy: dy),
                                       imageFrame: source.imageFrame.offsetBy(dx: dx, dy: dy),
                                       cornerRadius: source.cornerRadius)
    }

    func capture(_ change: Change, collection: NSCollectionView, host: NSView) -> Snapshot {
        var snapshot = Snapshot()
        let scale = host.window?.backingScaleFactor ?? 1
        var pixelsLeft = 4_000_000
        for case let cell as MediaGridItem in collection.visibleItems() {
            guard let url = cell.representedURL, let parent = cell.view.superview,
                  let layer = cell.view.layer, !cell.view.isHidden else { continue }
            let delta = displacement(of: cell)
            let frame = host.convert(cell.view.frame.offsetBy(dx: delta.x, dy: delta.y), from: parent)
            guard frame.intersects(host.bounds), !frame.isEmpty else { continue }
            snapshot.frames[url] = frame
            if layer.animation(forKey: Self.key) != nil { snapshot.opacity[url] = layer.presentation()?.opacity }
            guard change.removed.contains(url) else { continue }
            // Only departing cells need a temporary bitmap, including the filename,
            // crop, badges and selection. Never decode an original for an animation.
            let width = Int(ceil(frame.width * scale)), height = Int(ceil(frame.height * scale))
            guard width * height <= pixelsLeft,
                  let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                    bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { continue }
            pixelsLeft -= width * height
            context.scaleBy(x: scale, y: scale)
            (layer.presentation() ?? layer).render(in: context)
            let ghost = CALayer()
            ghost.frame = frame
            // AppKit can reorder the scroll view's backing layer during layout.
            ghost.zPosition = 2
            ghost.contentsScale = scale
            ghost.contents = context.makeImage()
            snapshot.fading[url] = ghost
        }
        for (url, ghost) in fading where change.inserted.contains(url) {
            snapshot.opacity[url] = ghost.presentation()?.opacity
        }
        return snapshot
    }

    func start(_ snapshot: Snapshot, change: Change, collection: NSCollectionView, host: NSView) {
        guard let hostLayer = host.layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let token = generation
        CATransaction.setCompletionBlock { [weak self] in
            guard let self, self.generation == token else { return }
            self.finish()
        }
        fading = snapshot.fading
        for (url, ghost) in fading {
            hostLayer.addSublayer(ghost)
            ghost.opacity = 0
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = snapshot.opacity[url] ?? 1
            fade.toValue = 0
            fade.duration = 0.17
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
            ghost.add(fade, forKey: Self.key)
        }

        for case let cell as MediaGridItem in collection.visibleItems() {
            guard let url = cell.representedURL, let parent = cell.view.superview,
                  let layer = cell.view.layer, !cell.view.isHidden else { continue }
            var animations = [CAAnimation]()
            if let previous = snapshot.frames[url] {
                let origin = parent.convert(previous, from: host)
                let dx = origin.midX - cell.view.frame.midX
                let dy = origin.midY - cell.view.frame.midY
                if abs(dx) > 0.5 || abs(dy) > 0.5 {
                    let motion = CABasicAnimation(keyPath: "position")
                    motion.fromValue = CGPoint(x: layer.position.x + dx, y: layer.position.y + dy)
                    motion.toValue = layer.position
                    motion.duration = Self.duration
                    motion.timingFunction = Self.timing
                    animations.append(motion)
                    let wrap = abs(dx) > cell.view.frame.width * 1.5 || abs(dy) > cell.view.frame.height * 0.5
                    if wrap {
                        // A wrapped item crosses its neighbors on the way to the row above.
                        let lift = CABasicAnimation(keyPath: "zPosition")
                        lift.fromValue = 1
                        lift.toValue = 1
                        lift.duration = Self.duration
                        animations.append(lift)
                    }
                    // A filename has no opaque background. Don't drag it over another
                    // image, or draw two selected filenames on top of one another.
                    if wrap || (cell.isSelected && !snapshot.fading.isEmpty) {
                        for caption in cell.visibleFileCaptionLayers {
                            let label = CAKeyframeAnimation(keyPath: "opacity")
                            label.values = [0, 0, 1]
                            label.keyTimes = [0, 0.52, 1]
                            label.duration = 0.28
                            caption.add(label, forKey: Self.key)
                            moving.append(caption)
                        }
                    }
                }
            }
            let alpha = snapshot.opacity[url] ?? (snapshot.frames[url] == nil ? 0 : 1)
            if alpha < 1 {
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = alpha
                fade.toValue = 1
                fade.duration = change.inserted.contains(url) ? 0.24 : 0.15
                fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                animations.append(fade)
            }
            guard !animations.isEmpty else { continue }
            let group = CAAnimationGroup()
            group.animations = animations
            group.duration = Self.duration
            layer.add(group, forKey: Self.key)
            moving.append(layer)
        }
        CATransaction.commit()
    }

    /// While cells move, hit test the photograph the pointer is actually over.
    func hitTest(_ point: NSPoint, in collection: NSCollectionView) -> Int? {
        for ghost in fading.values where (ghost.presentation()?.opacity ?? 0) > 0.5 {
            guard let host = ghost.superlayer, let source = collection.layer else { continue }
            if ghost.frame.contains(host.convert(point, from: source)) { return nil }
        }
        let cells = collection.visibleItems().compactMap { $0 as? MediaGridItem }
            .sorted { ($0.view.layer?.presentation()?.zPosition ?? 0) > ($1.view.layer?.presentation()?.zPosition ?? 0) }
        for cell in cells {
            guard let parent = cell.view.superview, !cell.view.isHidden,
                  (cell.view.layer?.presentation()?.opacity ?? 1) > 0.15 else { continue }
            let delta = displacement(of: cell)
            var location = parent.convert(point, from: collection)
            location.x -= delta.x
            location.y -= delta.y
            if cell.containsPhoto(atCellPoint: cell.view.convert(location, from: parent)) {
                return collection.indexPath(for: cell)?.item
            }
        }
        return nil
    }

    func finish() {
        generation &+= 1
        for layer in moving { layer.removeAnimation(forKey: Self.key) }
        for ghost in fading.values { ghost.removeFromSuperlayer() }
        moving.removeAll()
        fading.removeAll()
    }
}
