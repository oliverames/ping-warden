import AppKit
import Darwin
import Foundation
import WidgetKit

struct PingProtectionValueProvider: ControlValueProvider {
    var previewValue: Bool { false }

    func currentValue() async throws -> Bool {
        await MainActor.run {
            let preferences = PingWardenPreferences.shared
            guard preferences.usesAppGroupSuite, preferences.effectiveMonitoringEnabled else {
                return false
            }

            let appIsRunning = Self.containingAppIsRunning()
            let interfaceState = appIsRunning ? Self.readAWDLState() : .unknown
            return ControlProtectionState.isProtected(
                usesSharedPreferences: preferences.usesAppGroupSuite,
                effectiveMonitoringEnabled: preferences.effectiveMonitoringEnabled,
                containingAppIsRunning: appIsRunning,
                interfaceState: interfaceState
            )
        }
    }

    @MainActor
    private static func containingAppIsRunning() -> Bool {
        let identifier = "com.amesvt.pingwarden"
        let appURL = Bundle.main.bundleURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        guard Bundle(url: appURL)?.bundleIdentifier == identifier else { return false }

        // AppKit's time-varying process properties are snapshots updated with the main run loop.
        return NSRunningApplication.runningApplications(withBundleIdentifier: identifier).contains { app in
            ControlProtectionState.matchesContainingApp(
                expectedBundleIdentifier: identifier,
                expectedBundleURL: appURL,
                runningBundleIdentifier: app.bundleIdentifier,
                runningBundleURL: app.bundleURL,
                isTerminated: app.isTerminated
            )
        }
    }

    private static func readAWDLState() -> ControlProtectionState.InterfaceState {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else { return .unknown }
        defer { freeifaddrs(first) }

        var foundAWDL = false
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let interface = cursor {
            let entry = interface.pointee
            if let name = entry.ifa_name, String(cString: name) == "awdl0" {
                foundAWDL = true
                if entry.ifa_flags & UInt32(IFF_UP) != 0 { return .up }
            }
            cursor = entry.ifa_next
        }
        return foundAWDL ? .down : .unknown
    }
}
