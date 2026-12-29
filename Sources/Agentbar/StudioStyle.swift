import AppKit
import AgentbarCore

enum StudioStyle {
    // One neutral dark palette (VS Code / Zed style): chrome (title bar,
    // sidebar, status bar, tab strips) one step darker than content.
    static let accent = NSColor(srgbRed: 0.40, green: 0.58, blue: 1.0, alpha: 1)
    static let chromeBG = NSColor(srgbRed: 0.090, green: 0.094, blue: 0.106, alpha: 1)
    static let windowBG = chromeBG
    static let tileBG = NSColor(srgbRed: 0.118, green: 0.122, blue: 0.137, alpha: 1)
    static let tileBorder = NSColor.white.withAlphaComponent(0.07)
    static let termBG = tileBG
    static let termFG = NSColor(srgbRed: 0.86, green: 0.87, blue: 0.90, alpha: 1)
    static let hoverBG = NSColor.white.withAlphaComponent(0.05)

    /// Small borderless text+icon button used in the status bar.
    static func statusButton(_ symbolName: String?, title: String = "", target: AnyObject?, action: Selector?) -> NSButton {
        let b = NSButton(title: title, target: target, action: action)
        b.isBordered = false
        b.image = symbolName.flatMap { symbol($0, 10.5) }
        // Leading even while the title is empty: titles are filled in later.
        b.imagePosition = symbolName == nil ? .noImage : .imageLeading
        b.imageHugsTitle = true
        b.font = .systemFont(ofSize: 11.5)
        b.contentTintColor = .secondaryLabelColor
        b.lineBreakMode = .byTruncatingTail
        return b
    }

    static func hairline() -> NSView {
        let v = NSView()
        v.wantsLayer = true
        v.layer?.backgroundColor = tileBorder.cgColor
        v.translatesAutoresizingMaskIntoConstraints = false
        return v
    }

    static func symbol(_ name: String, _ size: CGFloat = 13, weight: NSFont.Weight = .regular) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: size, weight: weight))
    }

    static func iconButton(_ symbolName: String, tip: String, size: CGFloat = 13, target: AnyObject?, action: Selector?) -> NSButton {
        let b = NSButton(image: symbol(symbolName, size) ?? NSImage(), target: target, action: action)
        b.isBordered = false
        b.toolTip = tip
        b.contentTintColor = .secondaryLabelColor
        b.translatesAutoresizingMaskIntoConstraints = false
        b.widthAnchor.constraint(equalToConstant: 28).isActive = true
        b.heightAnchor.constraint(equalToConstant: 26).isActive = true
        return b
    }

    static func sectionLabel(_ text: String) -> NSTextField {
        let l = NSTextField(labelWithString: text.uppercased())
        l.font = .systemFont(ofSize: 10.5, weight: .semibold)
        l.textColor = .tertiaryLabelColor
        return l
    }

    static let avatarColors: [NSColor] = [
        NSColor(srgbRed: 0.05, green: 0.45, blue: 0.40, alpha: 1), NSColor(srgbRed: 0.33, green: 0.30, blue: 0.78, alpha: 1),
        NSColor(srgbRed: 0.70, green: 0.32, blue: 0.20, alpha: 1), NSColor(srgbRed: 0.16, green: 0.42, blue: 0.70, alpha: 1),
        NSColor(srgbRed: 0.62, green: 0.22, blue: 0.48, alpha: 1), NSColor(srgbRed: 0.42, green: 0.48, blue: 0.16, alpha: 1),
    ]

    static func initials(_ name: String) -> String {
        let words = name.split { !$0.isLetter && !$0.isNumber }
        if words.count >= 2 { return (String(words[0].prefix(1)) + String(words[1].prefix(1))).uppercased() }
        return String(name.filter { $0.isLetter || $0.isNumber }.prefix(2)).uppercased()
    }

    static func avatarColor(_ s: String) -> NSColor {
        avatarColors[Int(s.utf8.reduce(UInt32(5381)) { ($0 &* 33) &+ UInt32($1) } % UInt32(avatarColors.count))]
    }
}

/// Retains a closure for an NSMenuItem action.
final class ClosureMenuItem: NSObject {
    let fn: () -> Void
    init(_ fn: @escaping () -> Void) { self.fn = fn }
    @objc func fire(_ sender: Any?) { fn() }
}

/// Bold, disabled menu row (NSMenuItem.sectionHeader needs macOS 14).
func studioSectionHeader(_ title: String) -> NSMenuItem {
    let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
    i.attributedTitle = NSAttributedString(string: title, attributes: [
        .font: NSFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: NSColor.secondaryLabelColor,
    ])
    i.isEnabled = false
    return i
}
