import Foundation

public enum DonbySafeNumeric {
    /// Converts a `Double` to `Int` without trapping on NaN, infinity, or out-of-range values.
    public static func int(
        from value: Double,
        fallback: Int = 0,
        min lower: Int = Int.min,
        max upper: Int = Int.max
    ) -> Int {
        let effectiveLower = Swift.min(lower, upper)
        let effectiveUpper = Swift.max(lower, upper)
        guard value.isFinite else {
            return Swift.min(Swift.max(fallback, effectiveLower), effectiveUpper)
        }
        // Double(Int.max) rounds up to 2^63 on 64-bit platforms, so >= avoids Int(value) trapping.
        if value >= Double(Int.max) {
            return effectiveUpper
        }
        if value <= Double(Int.min) {
            return effectiveLower
        }
        let converted = Int(value)
        return Swift.min(Swift.max(converted, effectiveLower), effectiveUpper)
    }

    /// Converts a `Double` to `Int64` without trapping on NaN, infinity, or out-of-range values.
    public static func int64(
        from value: Double,
        fallback: Int64 = 0,
        min lower: Int64 = Int64.min,
        max upper: Int64 = Int64.max
    ) -> Int64 {
        let effectiveLower = Swift.min(lower, upper)
        let effectiveUpper = Swift.max(lower, upper)
        guard value.isFinite else {
            return Swift.min(Swift.max(fallback, effectiveLower), effectiveUpper)
        }
        // Double(Int64.max) rounds up to 2^63, so >= avoids Int64(value) trapping.
        if value >= Double(Int64.max) {
            return effectiveUpper
        }
        if value <= Double(Int64.min) {
            return effectiveLower
        }
        let converted = Int64(value)
        return Swift.min(Swift.max(converted, effectiveLower), effectiveUpper)
    }
}
