import Foundation

enum ControlProtectionState {
    enum InterfaceState: CaseIterable, Sendable {
        case down
        case up
        case unknown
    }

    static func isProtected(
        usesSharedPreferences: Bool,
        effectiveMonitoringEnabled: Bool,
        containingAppIsRunning: Bool,
        interfaceState: InterfaceState
    ) -> Bool {
        usesSharedPreferences && effectiveMonitoringEnabled &&
            containingAppIsRunning && interfaceState == .down
    }

    static func matchesContainingApp(
        expectedBundleIdentifier: String,
        expectedBundleURL: URL,
        runningBundleIdentifier: String?,
        runningBundleURL: URL?,
        isTerminated: Bool
    ) -> Bool {
        !isTerminated && runningBundleIdentifier == expectedBundleIdentifier &&
            runningBundleURL?.standardizedFileURL == expectedBundleURL.standardizedFileURL
    }
}
