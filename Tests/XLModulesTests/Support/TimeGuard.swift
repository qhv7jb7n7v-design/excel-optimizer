import Foundation

/// A wall-clock guard against quadratic behaviour, not a benchmark. Slow CI runners set
/// `XLOPT_TIME_SCALE` (for example 3) to widen every guard at once.
func timeLimit(_ seconds: Double) -> Duration {
    let scale = ProcessInfo.processInfo.environment["XLOPT_TIME_SCALE"].flatMap(Double.init) ?? 1
    return .milliseconds(Int64(seconds * max(scale, 1) * 1000))
}

/// The same guard for `Date` based measurements.
func timeLimitSeconds(_ seconds: Double) -> TimeInterval {
    let scale = ProcessInfo.processInfo.environment["XLOPT_TIME_SCALE"].flatMap(Double.init) ?? 1
    return seconds * max(scale, 1)
}
