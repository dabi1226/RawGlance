import AppKit
import PhotoBrowserCore

/// Keep field editing on AppKit's own field editor, including marked text and its undo stack.
/// Bind actions to that editor so a text operation never falls through to the file selection.
@MainActor
enum EditingMenu {
    static func make(for editor: NSTextView) -> NSMenu {
        let menu = NSMenu()
        menu.allowsContextMenuPlugIns = false
        menu.autoenablesItems = false
        func add(_ title: String, _ action: Selector, _ target: AnyObject?, enabled: Bool) {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = target
            item.isEnabled = enabled && target != nil
        }
        let selected = editor.selectedRange().length > 0
        if editor.isEditable {
            let undo = editor.undoManager
            add(L("撤销"), #selector(UndoManager.undo), undo, enabled: undo?.canUndo == true)
            add(L("重做"), #selector(UndoManager.redo), undo, enabled: undo?.canRedo == true)
            menu.addItem(.separator())
            add(L("剪切"), #selector(NSText.cut(_:)), editor, enabled: selected)
        }
        add(L("拷贝"), #selector(NSText.copy(_:)), editor, enabled: selected)
        if editor.isEditable {
            add(L("粘贴"), #selector(NSText.paste(_:)), editor,
                enabled: AppPreferences.pasteboard.availableType(from: [.string]) != nil)
        }
        menu.addItem(.separator())
        add(L("全选"), #selector(NSResponder.selectAll(_:)), editor, enabled: !editor.string.isEmpty)
        return menu
    }

    static func make(for field: NSTextField) -> NSMenu? {
        guard field.isSelectable || field.isEditable else { return nil }
        if field.currentEditor() == nil { field.window?.makeFirstResponder(field) }
        guard let editor = field.currentEditor() as? NSTextView else { return nil }
        return make(for: editor)
    }
}

// NSTextField and NSSearchField are themselves the shared field editor's delegates.
// Supply the menu after AppKit has decided which text the user clicked.
final class BrowserTextField: NSTextField {
    override func menu(for event: NSEvent) -> NSMenu? { EditingMenu.make(for: self) }

    @objc(textView:menu:forEvent:atIndex:)
    private func editingMenu(_ view: NSTextView, _ menu: NSMenu, _ event: NSEvent, _ index: Int) -> NSMenu? {
        EditingMenu.make(for: view)
    }
}

final class BrowserSearchField: NSSearchField {
    override func menu(for event: NSEvent) -> NSMenu? { EditingMenu.make(for: self) }

    @objc(textView:menu:forEvent:atIndex:)
    private func editingMenu(_ view: NSTextView, _ menu: NSMenu, _ event: NSEvent, _ index: Int) -> NSMenu? {
        EditingMenu.make(for: view)
    }
}

final class BrowserTextView: NSTextView {
    override func menu(for event: NSEvent) -> NSMenu? { EditingMenu.make(for: self) }
}
