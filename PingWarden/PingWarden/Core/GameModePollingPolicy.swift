import Foundation

enum GameModePollingPolicy {
    static let activeInterval: TimeInterval = 2
    static let inactiveInterval: TimeInterval = 10
    static let idleInterval: TimeInterval = 30
    static let idleStreakThreshold: Int = 9

    static func interval(isActive: Bool) -> TimeInterval {
        isActive ? activeInterval : inactiveInterval
    }

    static func interval(isActive: Bool, idleStreakTicks: Int) -> TimeInterval {
        guard !isActive else { return activeInterval }
        return idleStreakTicks >= idleStreakThreshold ? idleInterval : inactiveInterval
    }
}
