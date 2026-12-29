import AppKit
import AgentbarCore

enum Highlighter {
    static let keywords: Set<String> = [
        "func", "let", "var", "if", "else", "for", "while", "return", "import", "from", "export", "default",
        "class", "struct", "enum", "case", "switch", "break", "continue", "guard", "in", "of", "const",
        "function", "async", "await", "try", "catch", "throw", "throws", "new", "this", "self", "true",
        "false", "nil", "null", "undefined", "def", "elif", "pass", "lambda", "with", "as", "type",
        "interface", "extends", "implements", "public", "private", "static", "final", "override", "do",
        "protocol", "extension", "init", "fn", "mut", "pub", "use", "impl", "match", "yield", "not", "and", "or",
    ]
    static let word = regex("\\b[A-Za-z_][A-Za-z0-9_]*\\b")
    static let number = regex("\\b\\d+(\\.\\d+)?\\b")
    static let string = regex("\"(\\\\.|[^\"\\\\\\n])*\"|'(\\\\.|[^'\\\\\\n])*'|`[^`]*`")
    static let comment = regex("//[^\\n]*|#(?![!{\\[])[^\\n]*|/\\*[\\s\\S]*?\\*/")

    /// The patterns are constants, so a bad one is a programming error.
    private static func regex(_ pattern: String) -> NSRegularExpression {
        do { return try NSRegularExpression(pattern: pattern) } catch { preconditionFailure("Bad pattern \(pattern): \(error)") }
    }

    static func apply(_ storage: NSTextStorage, ext: String, font: NSFont) {
        let s = storage.string as NSString
        let full = NSRange(location: 0, length: s.length)
        storage.beginEditing()
        storage.addAttribute(.font, value: font, range: full)
        storage.addAttribute(.foregroundColor, value: NSColor(white: 0.86, alpha: 1), range: full)
        guard s.length < 300_000 else { storage.endEditing(); return }
        if ext == "diff" || ext == "patch" {
            s.enumerateSubstrings(in: full, options: [.byLines, .substringNotRequired]) { _, r, _, _ in
                let line = s.substring(with: r)
                let color: NSColor? = line.hasPrefix("+++") || line.hasPrefix("---") ? .secondaryLabelColor
                    : line.hasPrefix("+") ? .systemGreen : line.hasPrefix("-") ? .systemRed
                    : line.hasPrefix("@@") ? .systemBlue : line.hasPrefix("diff ") ? .labelColor : nil
                if let color { storage.addAttribute(.foregroundColor, value: color, range: r) }
            }
            storage.endEditing(); return
        }
        let hashComments = ["py", "sh", "zsh", "bash", "rb", "yml", "yaml", "toml", "env"].contains(ext)
        if !["md", "txt", "json", "csv"].contains(ext) {
            for m in word.matches(in: s as String, range: full) where keywords.contains(s.substring(with: m.range)) {
                storage.addAttribute(.foregroundColor, value: NSColor.systemPink, range: m.range)
            }
            for m in number.matches(in: s as String, range: full) {
                storage.addAttribute(.foregroundColor, value: NSColor.systemPurple, range: m.range)
            }
        }
        let strings = string.matches(in: s as String, range: full).map(\.range)
        for r in strings { storage.addAttribute(.foregroundColor, value: NSColor.systemOrange, range: r) }
        if ext != "md" && ext != "txt" {
            for m in comment.matches(in: s as String, range: full) {
                if strings.contains(where: { NSLocationInRange(m.range.location, $0) }) { continue }
                if s.substring(with: m.range).hasPrefix("#") && !hashComments { continue }
                storage.addAttribute(.foregroundColor, value: NSColor.systemGray, range: m.range)
            }
        }
        storage.endEditing()
    }
}
