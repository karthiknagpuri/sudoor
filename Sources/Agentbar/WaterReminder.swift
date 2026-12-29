import AppKit
import SwiftUI
import AgentbarCore

/// Hydration reminder. A compact island card drops from the notch at the
/// scheduled time, counts glasses toward a daily goal, and collapses into a
/// small pill if ignored, so it never blocks the screen.
///
/// Scheduling is wall-clock: the due time is persisted (relaunches keep the
/// countdown) and armed on a wall-time dispatch timer, which keeps counting
/// while the Mac sleeps (a run-loop Timer pauses during sleep, so reminders
/// used to arrive late by however long the lid was closed). Wake and unlock
/// also re-check, and a due reminder waits for unlock instead of firing
/// behind the lock screen.
final class WaterReminderController: NSObject {
    // Settings
    private(set) var enabled = false
    private(set) var schedule = WaterSchedule(intervalMinutes: 60)
    private(set) var dailyGoal = 8
    private(set) var log: [String: Int] = [:]
    /// Wall-clock time of the next reminder; nil while off or while showing.
    private(set) var nextDue: Date?

    /// Persists settings: called with a mutator over config.json.
    var store: (((inout [String: Any]) -> Void) -> Void)?
    /// Menu refresh after any visible change.
    var onChange: (() -> Void)?
    /// True while a permission prompt is waiting; water waits a minute
    /// rather than interrupt a decision.
    var isBusy: () -> Bool = { false }

    private var timer: DispatchSourceTimer?
    private var panel: NSPanel?
    private var model: WaterCardModel?
    private var collapseWork: DispatchWorkItem?
    private var waitingForUnlock = false

    var todayCount: Int { log[WaterLog.dayKey(Date())] ?? 0 }

    // MARK: - Setup

    func load(from cfg: [String: Any]) {
        enabled = (cfg["waterReminderEnabled"] as? Bool) ?? false
        let minutes = (cfg["waterReminderMinutes"] as? NSNumber)?.intValue ?? 60
        var hours: ActiveHours?
        if let start = (cfg["waterActiveStart"] as? NSNumber)?.intValue,
           let end = (cfg["waterActiveEnd"] as? NSNumber)?.intValue {
            hours = ActiveHours(start: start, end: end)
        }
        schedule = WaterSchedule(intervalMinutes: minutes, activeHours: hours)
        dailyGoal = max(1, (cfg["waterGoal"] as? NSNumber)?.intValue ?? 8)
        log = ((cfg["waterLog"] as? [String: Any]) ?? [:]).compactMapValues { ($0 as? NSNumber)?.intValue }
        if let t = (cfg["waterReminderNextAt"] as? NSNumber)?.doubleValue {
            nextDue = Date(timeIntervalSince1970: t)
        }

        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(self, selector: #selector(recheck), name: NSWorkspace.didWakeNotification, object: nil)
        ws.addObserver(self, selector: #selector(recheck), name: NSWorkspace.screensDidWakeNotification, object: nil)
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(screenUnlocked),
            name: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(recheck), name: .NSSystemClockDidChange, object: nil)

        if enabled {
            // A due time that passed while the app wasn't running fires now.
            if nextDue == nil { nextDue = schedule.nextDue(after: Date()) }
            arm()
        }
    }

    // MARK: - Settings (from the menu)

    func setEnabled(_ on: Bool) {
        enabled = on
        nextDue = on ? schedule.nextDue(after: Date()) : nil
        if !on { dismissPanel(animated: true) }
        persist()
        arm()
    }

    /// Choosing an interval also turns reminders on: picking "every 30
    /// minutes" and never getting reminded was the old trap.
    func setInterval(_ minutes: Int) {
        schedule.intervalMinutes = max(1, minutes)
        enabled = true
        if panel == nil { nextDue = schedule.nextDue(after: Date()) }
        persist()
        arm()
    }

    func setActiveHours(_ hours: ActiveHours?) {
        schedule.activeHours = hours
        if enabled, panel == nil, let due = nextDue {
            nextDue = schedule.clampedIntoActiveHours(due)
        }
        persist()
        arm()
    }

    func setGoal(_ goal: Int) {
        dailyGoal = max(1, goal)
        persist()
        model?.goal = dailyGoal
        onChange?()
    }

    func logGlass() {
        log = WaterLog.logging(log, on: Date())
        model?.count = todayCount
        persist()
        onChange?()
    }

    func resetToday() {
        log[WaterLog.dayKey(Date())] = nil
        model?.count = 0
        persist()
        onChange?()
    }

    func showNow() {
        timer?.cancel(); timer = nil
        present()
    }

    var nextDueText: String? {
        guard enabled, let nextDue else { return nil }
        let f = DateFormatter()
        f.timeStyle = .short
        f.dateStyle = Calendar.current.isDateInToday(nextDue) ? .none : .short
        f.doesRelativeDateFormatting = true
        return f.string(from: nextDue)
    }

    // MARK: - Scheduling

    private func persist() {
        let snapshot = (enabled, schedule, dailyGoal, log, nextDue)
        store? { cfg in
            cfg["waterReminderEnabled"] = snapshot.0
            cfg["waterReminderMinutes"] = snapshot.1.intervalMinutes
            if let h = snapshot.1.activeHours {
                cfg["waterActiveStart"] = h.start
                cfg["waterActiveEnd"] = h.end
            } else {
                cfg.removeValue(forKey: "waterActiveStart")
                cfg.removeValue(forKey: "waterActiveEnd")
            }
            cfg["waterGoal"] = snapshot.2
            cfg["waterLog"] = snapshot.3
            if let due = snapshot.4 {
                cfg["waterReminderNextAt"] = due.timeIntervalSince1970
            } else {
                cfg.removeValue(forKey: "waterReminderNextAt")
            }
        }
    }

    /// Arms a wall-clock timer for `nextDue` (or fires at once if it passed).
    private func arm() {
        timer?.cancel(); timer = nil
        onChange?()
        guard enabled, panel == nil, let due = nextDue else { return }
        let delay = due.timeIntervalSinceNow
        if delay <= 0 {
            DispatchQueue.main.async { [weak self] in self?.fire() }
            return
        }
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(wallDeadline: .now() + delay, leeway: .seconds(5))
        t.setEventHandler { [weak self] in self?.fire() }
        t.resume()
        timer = t
    }

    @objc private func recheck() {
        guard enabled, panel == nil else { return }
        arm()   // re-arms against the wall clock; fires if overdue
    }

    @objc private func screenUnlocked() {
        if waitingForUnlock { waitingForUnlock = false; fire() } else { recheck() }
    }

    private func fire() {
        guard enabled, panel == nil else { return }
        let now = Date()
        // Woke up overnight / outside active hours: skip to the next window.
        if !schedule.isActive(now) {
            nextDue = schedule.clampedIntoActiveHours(now)
            persist(); arm()
            return
        }
        if Self.screenIsLocked() {
            waitingForUnlock = true
            return
        }
        if isBusy() {
            nextDue = now.addingTimeInterval(60)
            arm()
            return
        }
        present()
    }

    private static func screenIsLocked() -> Bool {
        guard let info = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return (info["CGSSessionScreenIsLocked"] as? Bool) ?? false
    }

    // MARK: - Card

    private func present() {
        wlog("present panel=\(panel != nil)")
        guard panel == nil, let screen = Self.screenUnderPointer() else { return }
        nextDue = nil
        persist()
        onChange?()

        let model = WaterCardModel(count: todayCount, goal: dailyGoal,
                                   intervalMinutes: schedule.intervalMinutes)
        model.onDrank = { [weak self] in self?.handle(.drank) }
        model.onSnooze = { [weak self] m in self?.handle(.snooze(m)) }
        model.onSkip = { [weak self] in self?.handle(.skip) }
        model.onExpand = { [weak self] in self?.setCompact(false) }
        self.model = model

        let p = WaterPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                           backing: .buffered, defer: false)
        p.level = .statusBar
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        p.hidesOnDeactivate = false
        p.becomesKeyOnlyIfNeeded = true
        let host = NSHostingView(rootView: WaterCardView(model: model))
        p.contentView = host
        p.onKey = { [weak self] key in
            switch key {
            case .returnKey: self?.handle(.drank)
            case .escape: self?.handle(.skip)
            }
        }
        panel = p

        let final = Self.frame(for: .card, on: screen)
        var start = final
        start.origin.y += 24
        p.setFrame(start, display: false)
        p.alphaValue = 0
        p.orderFrontRegardless()
        wlog("presented frame=\(NSStringFromRect(final)) visible=\(p.isVisible) win=\(p.windowNumber) alpha=\(p.alphaValue) screen=\(NSStringFromRect(screen.frame))")
        NSAccessibility.post(element: p, notification: .announcementRequested,
                             userInfo: [.announcement: "Time to drink water", .priority: NSAccessibilityPriorityLevel.high.rawValue])
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = reduceMotion ? 0.12 : 0.38
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.25, 1.05)
            p.animator().setFrame(final, display: true)
            p.animator().alphaValue = 1
        }
        scheduleCollapse()
    }

    private enum Action { case drank, snooze(Int), skip }

    private func handle(_ action: Action) {
        collapseWork?.cancel()
        let now = Date()
        switch action {
        case .drank:
            logGlass()
            nextDue = schedule.nextDue(after: now)
            model?.celebrating = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
                self?.dismissPanel(animated: true)
            }
        case .snooze(let minutes):
            nextDue = now.addingTimeInterval(TimeInterval(minutes * 60))
            dismissPanel(animated: true)
        case .skip:
            nextDue = schedule.nextDue(after: now)
            dismissPanel(animated: true)
        }
        persist()
        onChange?()
    }

    /// Ignored for a minute: shrink to a small pill under the notch that
    /// stays until clicked, instead of covering work indefinitely.
    private func scheduleCollapse() {
        collapseWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.setCompact(true) }
        collapseWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 60, execute: work)
    }

    private func setCompact(_ compact: Bool) {
        guard let p = panel, let model, let screen = p.screen ?? Self.screenUnderPointer() else { return }
        model.compact = compact
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = reduceMotion ? 0.1 : 0.3
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            p.animator().setFrame(Self.frame(for: compact ? .pill : .card, on: screen), display: true)
        }
        if !compact { scheduleCollapse() }
    }

    private func dismissPanel(animated: Bool) {
        collapseWork?.cancel()
        guard let p = panel else { return }
        panel = nil
        model = nil
        let finish = { [weak self] in
            p.orderOut(nil)
            self?.arm()
        }
        guard animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { finish(); return }
        var end = p.frame
        end.origin.y += 20
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.25
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            p.animator().setFrame(end, display: true)
            p.animator().alphaValue = 0
        }, completionHandler: finish)
    }

    private enum Shape { case card, pill }

    /// Centered under the menu bar / notch of `screen`.
    private static func frame(for shape: Shape, on screen: NSScreen) -> NSRect {
        let size = shape == .card ? NSSize(width: 380, height: 168) : NSSize(width: 150, height: 36)
        let top = screen.visibleFrame.maxY - 8
        return NSRect(x: screen.frame.midX - size.width / 2, y: top - size.height,
                      width: size.width, height: size.height)
    }

    private static func screenUnderPointer() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { $0.frame.contains(mouse) })
            ?? NSScreen.main ?? NSScreen.screens.first
    }
}

/// Non-activating, but takes key on click so Return / Esc work.
private final class WaterPanel: NSPanel {
    enum Key { case returnKey, escape }
    var onKey: ((Key) -> Void)?
    override var canBecomeKey: Bool { true }
    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 36, 76: onKey?(.returnKey)
        case 53: onKey?(.escape)
        default: super.keyDown(with: event)
        }
    }
    override func cancelOperation(_ sender: Any?) { onKey?(.escape) }
}

func wlog(_ m: String) {
    let line = "\(Date()) \(m)\n"
    let path = NSHomeDirectory() + "/.island/water-debug.log"
    if let h = FileHandle(forWritingAtPath: path) { h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); h.closeFile() }
    else { try? line.write(toFile: path, atomically: true, encoding: .utf8) }
}

// MARK: - SwiftUI card

final class WaterCardModel: ObservableObject {
    @Published var count: Int
    @Published var goal: Int
    @Published var compact = false
    @Published var celebrating = false
    let intervalMinutes: Int
    var onDrank: () -> Void = {}
    var onSnooze: (Int) -> Void = { _ in }
    var onSkip: () -> Void = {}
    var onExpand: () -> Void = {}

    init(count: Int, goal: Int, intervalMinutes: Int) {
        self.count = count
        self.goal = goal
        self.intervalMinutes = intervalMinutes
    }
}

private let waterTint = Color(red: 0.26, green: 0.71, blue: 1.0)

struct WaterCardView: View {
    @ObservedObject var model: WaterCardModel

    var body: some View {
        Group {
            if model.compact { pill } else { card }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: model.compact ? 18 : 24, style: .continuous)
                .fill(Color.black.opacity(0.92))
                .overlay(
                    RoundedRectangle(cornerRadius: model.compact ? 18 : 24, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
                )
        )
        .environment(\.colorScheme, .dark)
    }

    private var pill: some View {
        Button(action: model.onExpand) {
            HStack(spacing: 7) {
                Image(systemName: "drop.fill").foregroundStyle(waterTint)
                Text("Water time").font(.system(size: 12, weight: .semibold))
                Text("\(model.count)/\(model.goal)")
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Water reminder, \(model.count) of \(model.goal) glasses. Click to open.")
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 12) {
                GlassGauge(fraction: Double(model.count) / Double(max(1, model.goal)),
                           celebrating: model.celebrating)
                    .frame(width: 40, height: 48)
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.celebrating ? "Nice, keep it flowing" : "Time to drink water")
                        .font(.system(size: 15, weight: .semibold))
                    Text(progressText)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Button(action: model.onSkip) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(Color.white.opacity(0.1)))
                }
                .buttonStyle(.plain)
                .help("Skip this one (Esc)")
                .accessibilityLabel("Skip this reminder")
            }
            GoalDots(count: model.count, goal: model.goal)
            HStack(spacing: 8) {
                Button(action: model.onDrank) {
                    Label("I drank a glass", systemImage: "checkmark")
                        .font(.system(size: 12.5, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background(Capsule().fill(waterTint))
                        .foregroundStyle(Color.black)
                }
                .buttonStyle(.plain)
                .help("Log a glass (Return)")
                .disabled(model.celebrating)
                ForEach([5, 15, 30], id: \.self) { m in
                    Button { model.onSnooze(m) } label: {
                        Text("\(m)m")
                            .font(.system(size: 12, weight: .medium).monospacedDigit())
                            .frame(width: 40)
                            .padding(.vertical, 7)
                            .background(Capsule().fill(Color.white.opacity(0.1)))
                    }
                    .buttonStyle(.plain)
                    .help("Remind me again in \(m) minutes")
                    .accessibilityLabel("Snooze \(m) minutes")
                    .disabled(model.celebrating)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }

    private var progressText: String {
        let left = max(0, model.goal - model.count)
        if model.count >= model.goal { return "Goal reached: \(model.count) of \(model.goal) glasses today" }
        return "\(model.count) of \(model.goal) glasses today · \(left) to go"
    }
}

/// A glass that fills toward today's goal.
private struct GlassGauge: View {
    let fraction: Double
    let celebrating: Bool
    @State private var wave = false

    var body: some View {
        let f = min(1, max(0.08, fraction))
        ZStack(alignment: .bottom) {
            GlassShape().fill(Color.white.opacity(0.08))
            GlassShape()
                .fill(LinearGradient(colors: [waterTint.opacity(0.95), waterTint.opacity(0.6)],
                                     startPoint: .bottom, endPoint: .top))
                .mask(alignment: .bottom) {
                    GeometryReader { geo in
                        Rectangle()
                            .frame(height: geo.size.height * f + (wave ? 2 : -1))
                            .frame(maxHeight: .infinity, alignment: .bottom)
                    }
                }
            GlassShape().stroke(Color.white.opacity(0.35), lineWidth: 1.2)
            if celebrating {
                Image(systemName: "checkmark")
                    .font(.system(size: 14, weight: .heavy))
                    .foregroundStyle(.white)
                    .frame(maxHeight: .infinity)
                    .transition(.scale.combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.5, dampingFraction: 0.7), value: fraction)
        .animation(.spring(response: 0.35, dampingFraction: 0.6), value: celebrating)
        .onAppear {
            guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
            withAnimation(.easeInOut(duration: 1.6).repeatForever(autoreverses: true)) { wave = true }
        }
        .accessibilityHidden(true)
    }
}

private struct GlassShape: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        let inset = r.width * 0.14
        p.move(to: CGPoint(x: r.minX, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX - inset, y: r.maxY - 3))
        p.addQuadCurve(to: CGPoint(x: r.maxX - inset - 3, y: r.maxY),
                       control: CGPoint(x: r.maxX - inset, y: r.maxY))
        p.addLine(to: CGPoint(x: r.minX + inset + 3, y: r.maxY))
        p.addQuadCurve(to: CGPoint(x: r.minX + inset, y: r.maxY - 3),
                       control: CGPoint(x: r.minX + inset, y: r.maxY))
        p.closeSubpath()
        return p
    }
}

/// One dot per glass in today's goal.
private struct GoalDots: View {
    let count: Int
    let goal: Int

    var body: some View {
        HStack(spacing: 5) {
            ForEach(0..<min(goal, 16), id: \.self) { i in
                Capsule()
                    .fill(i < count ? waterTint : Color.white.opacity(0.14))
                    .frame(height: 5)
            }
        }
        .animation(.easeOut(duration: 0.3), value: count)
        .accessibilityElement()
        .accessibilityLabel("\(count) of \(goal) glasses today")
    }
}
