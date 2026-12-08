import Foundation

enum XPCReconnectPolicy {
    static let maxDelaySeconds: TimeInterval = 30

    static func delayForAttempt(_ attempt: Int) -> TimeInterval {
        guard attempt > 0 else { return 0 }
        // Cap the exponent before pow() — pow(2, 1100) overflows to +inf.
        let boundedAttempt = min(attempt, 16)
        return min(pow(2.0, Double(boundedAttempt - 1)), maxDelaySeconds)
    }
}
