import AppKit

/// One place for the window's visual language.
///
/// Every value here is a *semantic* system colour, so AppKit switches light and dark mode for
/// us. There are deliberately no literal RGB values: a hard-coded colour cannot follow the
/// system appearance, and this app must follow it.
enum Theme {
    /// Behind photo grids and the waterfall: neutral and slightly recessed so the photos, not
    /// the chrome, carry the colour.
    static var canvas: NSColor { .underPageBackgroundColor }
    /// General chrome. The system sidebar material draws sidebars and the inspector, so this is
    /// only used where a plain fill is genuinely needed.
    static var chrome: NSColor { .windowBackgroundColor }
    /// 侧栏、列表和面板的导航图标用系统的强调色——就像访达的边栏：位置和文件夹是彩色的，
    /// 磁盘是中性灰。整块界面都刷成灰会让应用看着像没上色。
    static var accent: NSColor { .controlAccentColor }
    static var separator: NSColor { .separatorColor }
    static var primaryText: NSColor { .labelColor }
    static var secondaryText: NSColor { .secondaryLabelColor }

    /// The system separator, which redraws itself for the current appearance.
    ///
    /// This replaces a hand-filled `NSBox`: setting `fillColor`/`borderType` by hand is both
    /// deprecated and frozen at the colour that was current when it was set.
    static func separatorLine() -> NSBox {
        let line = NSBox()
        line.boxType = .separator
        line.translatesAutoresizingMaskIntoConstraints = false
        return line
    }

    static func label(_ text: String, size: CGFloat = 11.5, weight: NSFont.Weight = .regular,
                      color: NSColor = Theme.secondaryText) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = .systemFont(ofSize: size, weight: weight)
        field.textColor = color
        field.lineBreakMode = .byTruncatingMiddle
        return field
    }
}

/// 导航与列表的行视图：选中胶囊固定成**柔和的中性底**，不随窗口焦点换色。
///
/// 背景：源列表的选中胶囊默认会随"窗口是否活跃"换色（活跃 = 强调色实心，不活跃 = 中性浅色）。
/// 这次换色正好发生在**点进这个窗口**的那一刻，而那时你原来选中的那一行还是选中状态，于是它先被
/// 画成一帧另一种颜色、下一帧才让位——用户看到的就是"点了另一行，原来那行闪一下"。
///
/// 这里让 `isEmphasized` 恒为 false：外观与焦点无关，那一帧从根上不存在；同时保留柔和的浅色胶囊
/// 与原本的图标配色（位置用强调色、磁盘用中性灰），不做成整行强调色实心块——那样太重。
final class StableViewRowView: NSTableRowView {
    override var isEmphasized: Bool {
        get { false }
        set { }
    }
}

/// A view whose fill follows the system appearance.
///
/// `CALayer.backgroundColor` takes a `CGColor`, which is a snapshot of the colour *for the
/// appearance that was current when it was taken*. Assigning one in `init` therefore keeps the
/// old mode's colour forever; AppKit's answer is to re-apply it in
/// `viewDidChangeEffectiveAppearance()`, which this class does.
class AppearanceAwareView: NSView {
    var fillColor: NSColor = .clear {
        didSet { applyLayerColors() }
    }
    var borderColor: NSColor? {
        didSet { applyLayerColors() }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyLayerColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyLayerColors()
    }

    private func applyLayerColors() {
        wantsLayer = true
        // `NSColor.cgColor` 解析的是 `NSAppearance.currentDrawing()` 而非视图自身的 `effectiveAppearance`；
        // 在 `viewDidChangeEffectiveAppearance()` 回调中必须显式切入当前 `effectiveAppearance`，
        // 否则系统实时切换日/夜间模式时 CALayer 会一直残留旧模式的背景色。
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = fillColor.cgColor
            if let borderColor {
                layer?.borderColor = borderColor.cgColor
            }
        }
    }
}
