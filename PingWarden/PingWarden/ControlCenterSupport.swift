import Foundation
import os.log
import Security
#if canImport(WidgetKit)
import WidgetKit
#endif

enum ControlCenterSupport {
    static let pingProtectionControlKind = "PingWardenWidget"

    static func reloadPingProtectionControl() {
        #if canImport(WidgetKit)
        if #available(macOS 26.0, *) {
            ControlCenter.shared.reloadControls(ofKind: pingProtectionControlKind)
        }
        #endif
    }

    @MainActor
    static func requestPingProtectionRefresh(_ trigger: ControlCenterRefreshTrigger) {
        ControlCenterRefresher.shared.request(trigger)
    }

    enum Availability: Equatable {
        case available
        case unsupportedOS
        case missingWidgetExtension
        case unsignedOrUntrusted

        var isAvailable: Bool {
            self == .available
        }

        var statusText: String {
            switch self {
            case .available:
                return "Ready"
            case .unsupportedOS, .missingWidgetExtension, .unsignedOrUntrusted:
                return "Unavailable"
            }
        }

        var detailText: String {
            InterfaceVisibilityCopy.controlCenterOnlyDetail
        }

        var footerText: String {
            switch self {
            case .available:
                return InterfaceVisibilityCopy.addControlInstruction
            case .unsupportedOS:
                return "Control Center widgets in Ping Warden require macOS 26 or newer."
            case .missingWidgetExtension:
                return "The Ping Warden widget extension was not found in this app bundle. Reinstall Ping Warden from a signed release."
            case .unsignedOrUntrusted:
                return "Control Center widgets require the app to be signed with Ping Warden's Developer ID certificate."
            }
        }
    }

    static func isAvailableForCurrentApp() -> Bool {
        availabilityForCurrentApp().isAvailable
    }

    // The signature check costs tens of milliseconds and runs on the main thread, so it is cached.
    private static let cachedAvailability = evaluateAvailability()

    static func availabilityForCurrentApp() -> Availability {
        cachedAvailability
    }

    private static func evaluateAvailability() -> Availability {
        guard #available(macOS 26.0, *) else {
            return .unsupportedOS
        }

        guard let widgetURL = Bundle.main.builtInPlugInsURL?.appendingPathComponent("PingWardenWidget.appex"),
              let widgetBundle = Bundle(url: widgetURL),
              let extensionInfo = widgetBundle.infoDictionary?["NSExtension"] as? [String: Any],
              extensionInfo["NSExtensionPointIdentifier"] as? String == "com.apple.widgetkit-extension" else {
            return .missingWidgetExtension
        }

        guard let bundleURL = Bundle.main.bundleURL as CFURL? else {
            return .unsignedOrUntrusted
        }

        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(bundleURL, [], &staticCode) == errSecSuccess,
              let code = staticCode else {
            return .unsignedOrUntrusted
        }

        var requirement: SecRequirement?
        let requirementString = "anchor apple generic and certificate leaf[subject.OU] = \"PV3W52NDZ3\""
        guard SecRequirementCreateWithString(requirementString as CFString, [], &requirement) == errSecSuccess,
              let req = requirement else {
            return .unsignedOrUntrusted
        }

        return SecStaticCodeCheckValidity(code, [], req) == errSecSuccess ? .available : .unsignedOrUntrusted
    }
}

@MainActor
final class ControlCenterRefresher {
    static let shared = ControlCenterRefresher()

    private let log = Logger(subsystem: "com.amesvt.pingwarden", category: "ControlCenter")
    private var coalescer = ControlCenterRefreshCoalescer()

    private init() {}

    func request(_ trigger: ControlCenterRefreshTrigger) {
        guard let delay = coalescer.request(
            trigger,
            controlCenterAvailable: ControlCenterSupport.isAvailableForCurrentApp()
        ) else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            self?.flush()
        }
    }

    private func flush() {
        let triggers = coalescer.flush()
        guard !triggers.isEmpty else { return }
        let reasons = triggers.map(\.rawValue).joined(separator: ",")
        log.info("Reloading the Ping Protection control (\(reasons, privacy: .public))")
        ControlCenterSupport.reloadPingProtectionControl()
    }
}
