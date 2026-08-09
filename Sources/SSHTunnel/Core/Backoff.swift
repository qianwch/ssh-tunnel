import Foundation

/// 重连指数退避：1, 2, 4, 8, 16, 32 秒，上限 60 秒。
enum Backoff {
    static func delay(attempt: Int) -> TimeInterval {
        guard attempt < 6 else { return 60 }
        return TimeInterval(1 << max(0, attempt))
    }
}
