import Foundation
import CoreGraphics

public enum DockSide: String {
    case left, right

    public var flipped: DockSide { self == .right ? .left : .right }
}

/// Pure geometry for docking the companion browser panel beside a terminal
/// window. All rects are in CG coordinates (origin top-left of the primary
/// display), the space CGWindowList and the Accessibility API report in;
/// `appKitRect` converts to AppKit's bottom-left space for NSWindow.setFrame.
public enum DockGeometry {
    public static let minPanelWidth: CGFloat = 380   // matches the panel's minSize; narrower leaves the URL field unreadable

    /// Frame for a panel of `width` glued to `side` of `terminal`, matching the
    /// terminal's height. When the requested width doesn't fit between the
    /// terminal and the screen edge, the panel gives up width first (down to
    /// `minPanelWidth`) so it stays BESIDE the terminal; only when even the
    /// minimum can't fit does the clamp slide it over the terminal's edge
    /// (still better than falling off-screen).
    public static func panelFrame(terminal: CGRect, visibleScreen: CGRect,
                                  side: DockSide, width: CGFloat) -> CGRect {
        var w = min(max(width, minPanelWidth), visibleScreen.width)
        let h = min(terminal.height, visibleScreen.height)
        let room = side == .right ? visibleScreen.maxX - terminal.maxX
                                  : terminal.minX - visibleScreen.minX
        if room < w { w = max(minPanelWidth, room) }
        var x = side == .right ? terminal.maxX : terminal.minX - w
        x = min(max(x, visibleScreen.minX), visibleScreen.maxX - w)
        var y = terminal.minY
        y = min(max(y, visibleScreen.minY), visibleScreen.maxY - h)
        return CGRect(x: x, y: y, width: w, height: h)
    }

    /// Frame for the terminal-tabs strip: a visible bar sitting flush ON TOP
    /// of the terminal window (above its top edge, full window width). When
    /// the full strip height doesn't fit between the screen top and the
    /// window, the strip is pushed up against the screen top so it stays
    /// mostly above the window and only its bottom sliver overlays the
    /// title-bar band, starting `leftInset` in so the traffic lights stay
    /// clickable. Tradeoff: a few covered title-bar points beat parking the
    /// strip squarely over the terminal's own title bar and native tabs
    /// (which the old hardcoded overlay did). When there is no room above at
    /// all (native fullscreen, window flush with the screen top) it returns
    /// nil — callers hide the strip rather than permanently covering the
    /// terminal's first text rows. CG (top-left origin) coords.
    public static func tabStripFrame(terminal: CGRect, visibleScreen: CGRect,
                                     height: CGFloat, leftInset: CGFloat = 0) -> CGRect? {
        if terminal.minY - height >= visibleScreen.minY {
            let x = max(terminal.minX, visibleScreen.minX)
            let w = max(0, min(terminal.maxX, visibleScreen.maxX) - x)
            return CGRect(x: x, y: terminal.minY - height, width: w, height: height)
        }
        guard terminal.minY > visibleScreen.minY else { return nil }
        let x = max(terminal.minX + leftInset, visibleScreen.minX)
        let w = max(0, min(terminal.maxX - 8, visibleScreen.maxX) - x)
        return CGRect(x: x, y: visibleScreen.minY, width: w, height: height)
    }

    /// CG (top-left origin) → AppKit (bottom-left origin) rect conversion.
    /// `primaryScreenHeight` is the full frame height of NSScreen.screens[0].
    public static func appKitRect(fromCG rect: CGRect, primaryScreenHeight: CGFloat) -> CGRect {
        CGRect(x: rect.minX, y: primaryScreenHeight - rect.maxY,
               width: rect.width, height: rect.height)
    }

    /// AppKit (bottom-left origin) → CG (top-left origin) rect conversion.
    public static func cgRect(fromAppKit rect: CGRect, primaryScreenHeight: CGFloat) -> CGRect {
        CGRect(x: rect.minX, y: primaryScreenHeight - rect.maxY,
               width: rect.width, height: rect.height)
    }
}
