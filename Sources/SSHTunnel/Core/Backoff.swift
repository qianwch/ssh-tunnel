import Foundation

/// Exponential reconnect backoff: 1, 2, 4, 8, 16, 32 seconds, capped at 60 seconds.
enum Backoff {
    static func delay(attempt: Int) -> TimeInterval {
        guard attempt < 6 else { return 60 }
        return TimeInterval(1 << max(0, attempt))
    }
}
