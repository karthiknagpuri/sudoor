// Small value types and parsers behind the menu.

import AppKit
import AgentbarCore

struct Req {
    let term: String
    let project: String
    let cwd: String
    let tool: String
    let detail: String
    let risk: String
    let time: Double
}

struct Hist {
    let agent: String
    let term: String
    let project: String
    let cwd: String
    let tool: String
    let detail: String
    let outcome: String
    let risk: String
    let ruleId: String
    let gitBase: String
    let time: Double
}

struct Workspace { let name: String; let path: String; let lastSeen: Double }

struct Bookmark { let name: String; let url: String }

struct ReviewRow { let oldNumber: Int?; let newNumber: Int?; let oldText: String?; let newText: String?; let kind: String }

struct ReviewHunk { let header: String; let rows: [ReviewRow] }

struct ReviewFile { let path: String; let additions: Int; let deletions: Int; let hunks: [ReviewHunk] }

/// Extracts the <title> of each <entry> from an arXiv Atom feed (skips the
/// feed-level title, which is the query echo, not a paper).
final class ArxivTitleParser: NSObject, XMLParserDelegate {
    private(set) var titles: [String] = []
    private var inEntry = false, inTitle = false, buf = ""
    func parser(_ p: XMLParser, didStartElement el: String, namespaceURI: String?,
                qualifiedName q: String?, attributes: [String: String]) {
        if el == "entry" { inEntry = true }
        else if el == "title", inEntry { inTitle = true; buf = "" }
    }
    func parser(_ p: XMLParser, foundCharacters s: String) { if inTitle { buf += s } }
    func parser(_ p: XMLParser, didEndElement el: String, namespaceURI: String?, qualifiedName q: String?) {
        if el == "title", inTitle {
            let t = buf.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            if !t.isEmpty { titles.append(t) }
            inTitle = false
        } else if el == "entry" { inEntry = false }
    }
}

/// Minimal SVG path data → NSBezierPath. Supports M/m L/l H/h V/v C/c A/a Z/z —
/// enough to render bundled-free vector glyphs (e.g. the GitHub octocat mark).
final class SVGPathParser {
    private let t: [Character]; private var i = 0
    private var cur = NSPoint.zero; private var start = NSPoint.zero
    private let path = NSBezierPath()
    init(_ d: String) { t = Array(d) }

    private func skipSep() { while i < t.count, " ,\n\t".contains(t[i]) { i += 1 } }
    private func num() -> CGFloat {
        skipSep(); var s = ""
        if i < t.count, t[i] == "-" || t[i] == "+" { s.append(t[i]); i += 1 }
        var dot = false
        while i < t.count {
            let c = t[i]
            if c.isNumber { s.append(c); i += 1 }
            else if c == "." && !dot { dot = true; s.append(c); i += 1 }
            else { break }
        }
        return CGFloat(Double(s) ?? 0)
    }
    private func flag() -> Bool { skipSep(); let f = i < t.count && t[i] == "1"; if i < t.count { i += 1 }; return f }

    func build() -> NSBezierPath {
        var cmd: Character = " "
        while i < t.count {
            skipSep(); if i >= t.count { break }
            if t[i].isLetter { cmd = t[i]; i += 1 }
            switch cmd {
            case "M": cur = NSPoint(x: num(), y: num()); path.move(to: cur); start = cur; cmd = "L"
            case "m": cur = NSPoint(x: cur.x + num(), y: cur.y + num()); path.move(to: cur); start = cur; cmd = "l"
            case "L": cur = NSPoint(x: num(), y: num()); path.line(to: cur)
            case "l": cur = NSPoint(x: cur.x + num(), y: cur.y + num()); path.line(to: cur)
            case "H": cur = NSPoint(x: num(), y: cur.y); path.line(to: cur)
            case "h": cur = NSPoint(x: cur.x + num(), y: cur.y); path.line(to: cur)
            case "V": cur = NSPoint(x: cur.x, y: num()); path.line(to: cur)
            case "v": cur = NSPoint(x: cur.x, y: cur.y + num()); path.line(to: cur)
            case "C":
                let c1 = NSPoint(x: num(), y: num()), c2 = NSPoint(x: num(), y: num())
                cur = NSPoint(x: num(), y: num()); path.curve(to: cur, controlPoint1: c1, controlPoint2: c2)
            case "c":
                let c1 = NSPoint(x: cur.x + num(), y: cur.y + num()), c2 = NSPoint(x: cur.x + num(), y: cur.y + num())
                let e = NSPoint(x: cur.x + num(), y: cur.y + num()); path.curve(to: e, controlPoint1: c1, controlPoint2: c2); cur = e
            case "A", "a":
                let rx = num(), ry = num(); _ = num(); let large = flag(), sweep = flag()
                let end = cmd == "A" ? NSPoint(x: num(), y: num()) : NSPoint(x: cur.x + num(), y: cur.y + num())
                arc(to: end, rx: rx, ry: ry, large: large, sweep: sweep); cur = end
            case "Z", "z": path.close(); cur = start
            default: i += 1
            }
        }
        return path
    }

    // Endpoint-parameterized arc → small line segments (ample at icon scale).
    private func arc(to end: NSPoint, rx: CGFloat, ry: CGFloat, large: Bool, sweep: Bool) {
        guard rx > 0, ry > 0 else { path.line(to: end); return }
        let x1 = cur.x, y1 = cur.y
        let px = (x1 - end.x) / 2, py = (y1 - end.y) / 2
        var rxa = abs(rx), rya = abs(ry)
        let l = (px*px)/(rxa*rxa) + (py*py)/(rya*rya)
        if l > 1 { let s = sqrt(l); rxa *= s; rya *= s }
        let sign: CGFloat = (large != sweep) ? 1 : -1
        let numr = max(0, rxa*rxa*rya*rya - rxa*rxa*py*py - rya*rya*px*px)
        let den = rxa*rxa*py*py + rya*rya*px*px
        let co = sign * sqrt(numr / max(den, 1e-9))
        let cxp = co * rxa * py / rya, cyp = -co * rya * px / rxa
        let cx = cxp + (x1 + end.x)/2, cy = cyp + (y1 + end.y)/2
        func ang(_ ux: CGFloat, _ uy: CGFloat, _ vx: CGFloat, _ vy: CGFloat) -> CGFloat {
            let dd = sqrt((ux*ux+uy*uy)*(vx*vx+vy*vy))
            var a = acos(max(-1, min(1, (ux*vx+uy*vy)/dd)))
            if ux*vy - uy*vx < 0 { a = -a }; return a
        }
        let theta1 = ang(1, 0, (px-cxp)/rxa, (py-cyp)/rya)
        var dtheta = ang((px-cxp)/rxa, (py-cyp)/rya, (-px-cxp)/rxa, (-py-cyp)/rya)
        if !sweep && dtheta > 0 { dtheta -= 2 * .pi }
        if sweep && dtheta < 0 { dtheta += 2 * .pi }
        let steps = max(8, Int(abs(dtheta) / (.pi/16)))
        for s in 1...steps {
            let th = theta1 + dtheta * CGFloat(s)/CGFloat(steps)
            path.line(to: NSPoint(x: cx + rxa*cos(th), y: cy + rya*sin(th)))
        }
    }
}
