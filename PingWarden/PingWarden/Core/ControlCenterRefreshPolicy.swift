import Foundation

enum ControlCenterRefreshTrigger: String, CaseIterable, Sendable {
    case appLaunch
    case helperRecovered
    case repairFinished
    case systemWake
}

struct ControlCenterRefreshCoalescer: Sendable {
    static let defaultWindow: TimeInterval = 0.5

    let window: TimeInterval
    private(set) var pendingTriggers: [ControlCenterRefreshTrigger] = []

    init(window: TimeInterval = ControlCenterRefreshCoalescer.defaultWindow) {
        self.window = max(0, window)
    }

    var hasPendingReload: Bool { !pendingTriggers.isEmpty }

    mutating func request(
        _ trigger: ControlCenterRefreshTrigger,
        controlCenterAvailable: Bool
    ) -> TimeInterval? {
        guard controlCenterAvailable else { return nil }
        let startsWindow = pendingTriggers.isEmpty
        if !pendingTriggers.contains(trigger) {
            pendingTriggers.append(trigger)
        }
        return startsWindow ? window : nil
    }

    mutating func flush() -> [ControlCenterRefreshTrigger] {
        defer { pendingTriggers = [] }
        return pendingTriggers
    }
}
