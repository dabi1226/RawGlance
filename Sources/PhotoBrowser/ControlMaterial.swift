import AppKit

/// Use the system material directly so toolbar sizing and hit testing stay native.
@MainActor
protocol ControlMaterial: NSView {
    var contentView: NSView? { get set }
    var cornerRadius: CGFloat { get set }
    func enableInteractionFeedback()
}

@available(macOS 26.0, *)
extension NSGlassEffectView: ControlMaterial {
    func enableInteractionFeedback() {
        if #available(macOS 27.0, *) { effectIsInteractive = true }
    }
}

private final class VibrantControl: NSVisualEffectView, ControlMaterial {
    var cornerRadius: CGFloat = 0 {
        didSet { layer?.cornerRadius = cornerRadius }
    }

    var contentView: NSView? {
        didSet {
            oldValue?.removeFromSuperview()
            guard let view = contentView else { return }
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: leadingAnchor),
                view.trailingAnchor.constraint(equalTo: trailingAnchor),
                view.topAnchor.constraint(equalTo: topAnchor),
                view.bottomAnchor.constraint(equalTo: bottomAnchor)
            ])
        }
    }

    func enableInteractionFeedback() {} // The enclosed controls handle highlighting on macOS 15.
}

@MainActor
func controlMaterial() -> any ControlMaterial {
    if #available(macOS 26.0, *) { return NSGlassEffectView() }
    return vibrantControlMaterial()
}

@MainActor
func vibrantControlMaterial() -> any ControlMaterial {
    let view = VibrantControl()
    view.blendingMode = .withinWindow
    view.material = .popover
    view.wantsLayer = true
    view.layer?.masksToBounds = true
    return view
}
