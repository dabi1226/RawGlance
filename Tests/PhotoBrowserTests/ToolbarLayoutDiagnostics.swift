import XCTest
import AppKit
@testable import PhotoBrowser

/// Layout diagnostics, printed rather than asserted.
///
/// The top of the window is judged by the user from a real screenshot; this only reports the
/// numbers behind what that screenshot shows, so a fix can target the actual geometry instead of
/// a guess. Nothing here decides whether the result looks right.
final class ToolbarLayoutDiagnostics: XCTestCase {

    func testDumpToolbarGeometry() throws {
        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        window.setFrame(NSRect(x: 0, y: 0, width: 1280, height: 800), display: false)
        window.makeKeyAndOrderFront(nil)
        window.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        window.layoutIfNeeded()

        let contentWidth = window.contentView?.bounds.width ?? 0
        print("=== 窗口 contentView 宽度: \(contentWidth) pt ===")

        if let split = window.contentViewController as? NSSplitViewController {
            for item in split.splitViewItems {
                let frame = item.viewController.view.frame
                print(String(format: "分栏 %@: x=%.1f w=%.1f collapsed=%@",
                             item.isCollapsed ? "折叠" : "展开", frame.minX, frame.width,
                             item.isCollapsed ? "是" : "否"))
            }
            print("分隔条 style=\(split.splitView.dividerStyle.rawValue)")
        } else {
            print("!! contentViewController 不是 NSSplitViewController")
        }

        print("=== 标题栏内部视图（窗口坐标，只列有宽度的）===")
        func describe(_ view: NSView, depth: Int) {
            let frame = view.convert(view.bounds, to: nil)
            guard frame.width > 1, frame.height > 1 else { return }
            let name = String(describing: type(of: view))
            if depth <= 5 {
                print(String(format: "%@%-30@ x=%7.1f y=%6.1f w=%6.1f h=%5.1f",
                             String(repeating: "  ", count: depth) as NSString,
                             name as NSString, frame.minX, frame.minY, frame.width, frame.height))
            }
            for sub in view.subviews { describe(sub, depth: depth + 1) }
        }
        if let themeFrame = window.contentView?.superview {
            describe(themeFrame, depth: 0)
        }

        let toolbar = try XCTUnwrap(window.toolbar)
        print("=== 工具栏 item（窗口坐标）===")
        for item in toolbar.items {
            let view = item.view
            let frameInWindow: NSRect
            if let view, let superview = view.superview {
                frameInWindow = view.convert(view.bounds, to: nil)
            } else if let view {
                frameInWindow = view.frame
            } else {
                frameInWindow = .zero
            }
            print(String(format: "%-34@ x=%7.1f w=%6.1f  view=%@",
                         item.itemIdentifier.rawValue as NSString,
                         frameInWindow.minX, frameInWindow.width,
                         (view.map { String(describing: type(of: $0)) } ?? "无") as NSString))
        }

        // The waterfall must not start flush against the toolbar.
        if let content = browser.contentHostForTesting.superview {
            let firstRowTop = browser.contentHostForTesting.frame.maxY
            print(String(format: "内容列高度=%.1f 顶部留白=%.1f", content.bounds.height,
                         content.bounds.height - firstRowTop))
        }

        window.orderOut(nil)
    }
}
