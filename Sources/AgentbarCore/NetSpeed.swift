import Foundation

/// Pure math for the menu bar network speedometer: turning raw interface byte
/// counters into a per-second rate, and rates into menu-bar-sized strings.
public enum NetSpeed {
    /// Bytes/sec from two counter snapshots. Interface counters can jump
    /// backwards (32-bit wrap, an interface detaching mid-sum), and a rate
    /// computed across a discontinuity would show a phantom multi-GB spike —
    /// report 0 for that tick instead.
    public static func rate(previous: UInt64, current: UInt64, over seconds: Double) -> Double {
        guard seconds > 0, current >= previous else { return 0 }
        return Double(current - previous) / seconds
    }

    /// Menu-bar-compact rate: always KB or above so the width stays stable
    /// ("0.0KB" when idle, never bare bytes), one decimal until two digits,
    /// then whole numbers ("0.3KB", "48KB", "1.2MB", "560MB", "1.1GB").
    public static func compact(_ bytesPerSecond: Double) -> String {
        var value = max(0, bytesPerSecond) / 1024
        for unit in ["KB", "MB"] {
            if value < 999.5 {
                return value < 9.95 ? String(format: "%.1f%@", value, unit)
                                    : String(format: "%.0f%@", value, unit)
            }
            value /= 1024
        }
        return value < 9.95 ? String(format: "%.1fGB", value) : String(format: "%.0fGB", value)
    }

    /// Human-readable cumulative total for the menu ("0.0 KB", "890 KB",
    /// "4.2 MB", "1.3 GB", "2.1 TB") — same digit rules as `compact`, with a
    /// space before the unit since menu rows have room to breathe.
    public static func totalCompact(_ bytes: UInt64) -> String {
        var value = Double(bytes) / 1024
        for unit in ["KB", "MB", "GB"] {
            if value < 999.5 {
                return value < 9.95 ? String(format: "%.1f %@", value, unit)
                                    : String(format: "%.0f %@", value, unit)
            }
            value /= 1024
        }
        return value < 9.95 ? String(format: "%.1f TB", value) : String(format: "%.0f TB", value)
    }
}
