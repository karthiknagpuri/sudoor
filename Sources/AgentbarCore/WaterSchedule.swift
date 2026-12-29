import Foundation

/// Minutes from midnight. An end at or before the start means the window runs
/// past midnight (e.g. 22:00-02:00). The end is exclusive.
public struct ActiveHours: Equatable, Sendable {
    public var start: Int
    public var end: Int
    public init(start: Int, end: Int) { self.start = start; self.end = end }
}

/// Wall-clock scheduling for the water reminder. Pure value logic so it can be
/// unit tested; the controller only arms a timer for `nextDue`.
public struct WaterSchedule: Equatable, Sendable {
    public var intervalMinutes: Int
    /// nil = remind all day.
    public var activeHours: ActiveHours?

    public init(intervalMinutes: Int, activeHours: ActiveHours? = nil) {
        self.intervalMinutes = max(1, intervalMinutes)
        self.activeHours = activeHours
    }

    /// Whether reminders may appear at `date`.
    public func isActive(_ date: Date, calendar: Calendar = .current) -> Bool {
        guard let hours = activeHours else { return true }
        let c = calendar.dateComponents([.hour, .minute], from: date)
        let m = (c.hour ?? 0) * 60 + (c.minute ?? 0)
        let start = hours.start, end = hours.end
        if start < end { return m >= start && m < end }
        return m >= start || m < end   // overnight window
    }

    /// `date` itself when inside active hours, else the next window start.
    public func clampedIntoActiveHours(_ date: Date, calendar: Calendar = .current) -> Date {
        guard let hours = activeHours, !isActive(date, calendar: calendar) else { return date }
        let startOfDay = calendar.startOfDay(for: date)
        guard var candidate = calendar.date(byAdding: .minute, value: hours.start, to: startOfDay)
        else { return date }
        if candidate <= date {
            candidate = calendar.date(byAdding: .day, value: 1, to: candidate) ?? candidate
        }
        return candidate
    }

    /// When the next reminder is due after one is handled (or the schedule
    /// starts) at `date`: one interval later, moved into active hours.
    public func nextDue(after date: Date, calendar: Calendar = .current) -> Date {
        clampedIntoActiveHours(date.addingTimeInterval(TimeInterval(intervalMinutes * 60)),
                               calendar: calendar)
    }
}

/// Per-day glass counts, keyed "yyyy-MM-dd" in the user's calendar.
public enum WaterLog {
    public static func dayKey(_ date: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    /// Adds one glass for `date`'s day and drops entries older than `keepDays`.
    public static func logging(_ log: [String: Int], on date: Date, keepDays: Int = 30,
                               calendar: Calendar = .current) -> [String: Int] {
        var out = log
        out[dayKey(date, calendar: calendar), default: 0] += 1
        if let cutoff = calendar.date(byAdding: .day, value: -keepDays, to: date) {
            let oldest = dayKey(cutoff, calendar: calendar)
            out = out.filter { $0.key >= oldest }
        }
        return out
    }
}
