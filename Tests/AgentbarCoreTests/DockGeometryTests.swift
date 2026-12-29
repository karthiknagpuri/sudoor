import XCTest
import AgentbarCore

final class DockGeometryTests: XCTestCase {
    let screen = CGRect(x: 0, y: 25, width: 1728, height: 1054)   // menu bar off top
    let terminal = CGRect(x: 100, y: 100, width: 900, height: 600)

    func testDocksRight() {
        let f = DockGeometry.panelFrame(terminal: terminal, visibleScreen: screen, side: .right, width: 420)
        XCTAssertEqual(f, CGRect(x: 1000, y: 100, width: 420, height: 600))
    }

    func testDocksLeft() {
        let f = DockGeometry.panelFrame(terminal: terminal, visibleScreen: screen, side: .left, width: 420)
        // Only 100pt of screen exists left of the terminal — the panel shrinks
        // to its minimum width and still has to overlap the terminal's edge.
        XCTAssertEqual(f, CGRect(x: 0, y: 100, width: DockGeometry.minPanelWidth, height: 600))
    }

    func testClampsToRightScreenEdge() {
        let wide = CGRect(x: 900, y: 100, width: 800, height: 600)   // maxX = 1700
        let f = DockGeometry.panelFrame(terminal: wide, visibleScreen: screen, side: .right, width: 420)
        XCTAssertEqual(f.maxX, screen.maxX)
        XCTAssertEqual(f.width, DockGeometry.minPanelWidth)   // shrunk to min, then clamped
    }

    func testShrinksToFitBesideTerminal() {
        // 388pt of screen right of the terminal: instead of overlapping the
        // terminal, the panel gives up width (still above minPanelWidth).
        let term = CGRect(x: 900, y: 100, width: 440, height: 600)   // maxX = 1340
        let f = DockGeometry.panelFrame(terminal: term, visibleScreen: screen, side: .right, width: 420)
        XCTAssertEqual(f, CGRect(x: 1340, y: 100, width: 388, height: 600))
    }

    func testTallTerminalClampedToScreenHeight() {
        let tall = CGRect(x: 100, y: 0, width: 900, height: 2000)
        let f = DockGeometry.panelFrame(terminal: tall, visibleScreen: screen, side: .right, width: 420)
        XCTAssertEqual(f.height, screen.height)
        XCTAssertEqual(f.minY, screen.minY)
    }

    func testMinimumWidthEnforced() {
        let f = DockGeometry.panelFrame(terminal: terminal, visibleScreen: screen, side: .right, width: 100)
        XCTAssertEqual(f.width, DockGeometry.minPanelWidth)
    }

    func testTabStripSitsOnTopOfTerminal() {
        let f = DockGeometry.tabStripFrame(terminal: terminal, visibleScreen: screen,
                                           height: 36, leftInset: 78)
        XCTAssertEqual(f, CGRect(x: 100, y: 64, width: 900, height: 36))   // 100 - 36
    }

    func testTabStripPartialRoomPinsToScreenTop() throws {
        let top = CGRect(x: 100, y: 30, width: 900, height: 600)   // only 5pt above
        let f = try XCTUnwrap(DockGeometry.tabStripFrame(terminal: top, visibleScreen: screen,
                                                         height: 36, leftInset: 78))
        XCTAssertEqual(f.minY, screen.minY)            // pushed against the screen top
        XCTAssertEqual(f.minX, top.minX + 78)          // clear of traffic lights
        XCTAssertEqual(f.maxX, top.maxX - 8)
    }

    func testTabStripHiddenWhenNoRoomAbove() {
        // Native fullscreen: the window is flush with the screen top — nil
        // tells the caller to hide the strip rather than cover shell output.
        let full = CGRect(x: 0, y: 0, width: 1728, height: 1079)
        XCTAssertNil(DockGeometry.tabStripFrame(terminal: full, visibleScreen: full,
                                                height: 36, leftInset: 78))
    }

    func testTabStripClampedToScreen() throws {
        let wide = CGRect(x: -50, y: 100, width: 3000, height: 600)
        let f = try XCTUnwrap(DockGeometry.tabStripFrame(terminal: wide, visibleScreen: screen,
                                                         height: 36, leftInset: 78))
        XCTAssertEqual(f.minX, screen.minX)            // above-mode, clamped left
        XCTAssertEqual(f.maxX, screen.maxX)
    }

    func testCoordinateFlipRoundTrip() {
        let h: CGFloat = 1080
        let cg = CGRect(x: 40, y: 60, width: 300, height: 200)
        let appKit = DockGeometry.appKitRect(fromCG: cg, primaryScreenHeight: h)
        XCTAssertEqual(appKit, CGRect(x: 40, y: h - 260, width: 300, height: 200))
        XCTAssertEqual(DockGeometry.cgRect(fromAppKit: appKit, primaryScreenHeight: h), cg)
    }
}
