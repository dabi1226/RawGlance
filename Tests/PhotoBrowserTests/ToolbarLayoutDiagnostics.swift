import XCTest
import AppKit
@testable import PhotoBrowser

final class ToolbarLayoutDiagnostics: XCTestCase {
    @MainActor
    func testVisibleToolbarControlsFitAtMinimumAndRegularWindowSizes() throws {
        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        let toolbar = try XCTUnwrap(window.toolbar)
        let controls: Set<NSToolbarItem.Identifier> = [
            .viewMode, .zoomLevel, .gridStyle, .sortOrder, .contentFilter, .photoSearch, .photoInfo
        ]
        for size in [BrowserController.minimumUsableSize, BrowserController.openingSize] {
            window.setFrame(NSRect(origin: .zero, size: size), display: true)
            window.layoutIfNeeded()
            let frames = (toolbar.visibleItems ?? []).compactMap { item -> CGRect? in
                guard controls.contains(item.itemIdentifier), let view = item.view,
                      view.window === window, !view.isHiddenOrHasHiddenAncestor else { return nil }
                return view.convert(view.bounds, to: nil)
            }.sorted { $0.minX < $1.minX }
            XCTAssertFalse(frames.isEmpty)
            for frame in frames {
                XCTAssertFalse(frame.isEmpty)
                XCTAssertGreaterThanOrEqual(frame.minX, -1)
                XCTAssertLessThanOrEqual(frame.maxX, window.frame.width + 1)
            }
            for (left, right) in zip(frames, frames.dropFirst()) {
                XCTAssertLessThanOrEqual(left.maxX, right.minX + 1)
            }
        }
    }
}
