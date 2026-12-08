import Foundation

enum InterfaceVisibilityMode: Equatable, Sendable {
    case menuBarIcon
    case hideMenuBarIcon
    case controlCenterOnly
}

enum LaunchReason: Equatable, Sendable {
    case direct
    case loginItem
    case sessionRestore
    case updateRelaunch
    case controlCenter

    var isSilent: Bool { self != .direct }
}

struct LaunchSignals: Equatable, Sendable {
    var launchedAsLoginItem = false
    // `NSApplication.launchIsDefaultUserInfoKey` is false when macOS relaunched the app to restore state.
    var launchIsDefault = true
    var arguments: [String] = []
    var relaunchedByUpdater = false
    var launchedByControlCenter = false
}

struct LaunchReasonState: Equatable, Sendable {
    private(set) var reason: LaunchReason

    init(signals: LaunchSignals) {
        reason = InterfaceVisibilityPolicy.launchReason(from: signals)
    }

    mutating func record(_ newReason: LaunchReason) {
        guard reason == .direct else { return }
        reason = newReason
    }
}

struct LaunchPresentationGate: Equatable, Sendable {
    enum Step: Sendable {
        case welcome
        case licenseNotice
    }

    private(set) var welcomeSettled = false
    private(set) var licenseNoticeSettled = false
    private(set) var hasOpened = false

    mutating func settle(_ step: Step) -> Bool {
        switch step {
        case .welcome: welcomeSettled = true
        case .licenseNotice: licenseNoticeSettled = true
        }
        guard welcomeSettled, licenseNoticeSettled, !hasOpened else { return false }
        hasOpened = true
        return true
    }
}

enum InterfaceVisibilityPolicy {
    // NSWorkspace ignores launch arguments from sandboxed widgets.
    static let controlCenterLaunchArgument = "--launched-by-control-center"

    static let controlCenterOnlyPreferenceKey = "ControlCenterOnlyEnabled"

    static let updateRelaunchMarkerLifetime: TimeInterval = 600

    static func mode(controlCenterOnlySaved: Bool, legacyHideMenuBarIconSaved: Bool) -> InterfaceVisibilityMode {
        if controlCenterOnlySaved { return .controlCenterOnly }
        if legacyHideMenuBarIconSaved { return .hideMenuBarIcon }
        return .menuBarIcon
    }

    static func effectiveMode(_ mode: InterfaceVisibilityMode, controlCenterAvailable: Bool) -> InterfaceVisibilityMode {
        controlCenterAvailable ? mode : .menuBarIcon
    }

    static func isMenuBarIconHidden(mode: InterfaceVisibilityMode, controlCenterAvailable: Bool) -> Bool {
        effectiveMode(mode, controlCenterAvailable: controlCenterAvailable) != .menuBarIcon
    }

    static func dockIconOverride(mode: InterfaceVisibilityMode, controlCenterAvailable: Bool) -> Bool? {
        switch effectiveMode(mode, controlCenterAvailable: controlCenterAvailable) {
        case .menuBarIcon: return nil
        case .hideMenuBarIcon: return true
        case .controlCenterOnly: return false
        }
    }

    static func isDockIconShown(
        mode: InterfaceVisibilityMode,
        showDockIconPreference: Bool,
        controlCenterAvailable: Bool
    ) -> Bool {
        dockIconOverride(mode: mode, controlCenterAvailable: controlCenterAvailable) ?? showDockIconPreference
    }

    static func launchReason(from signals: LaunchSignals) -> LaunchReason {
        if signals.launchedByControlCenter || signals.arguments.contains(controlCenterLaunchArgument) {
            return .controlCenter
        }
        if signals.launchedAsLoginItem { return .loginItem }
        if signals.relaunchedByUpdater { return .updateRelaunch }
        if !signals.launchIsDefault { return .sessionRestore }
        return .direct
    }

    static func isUpdateRelaunchMarkerFresh(markedAt: Date?, now: Date) -> Bool {
        guard let markedAt else { return false }
        let age = now.timeIntervalSince(markedAt)
        return age >= 0 && age <= updateRelaunchMarkerLifetime
    }

    static func shouldOpenSettingsAtLaunch(
        mode: InterfaceVisibilityMode,
        controlCenterAvailable: Bool,
        showDockIconPreference: Bool,
        launchReason: LaunchReason,
        welcomeVisible: Bool,
        licenseNoticeVisible: Bool
    ) -> Bool {
        let menuBarIconHidden = isMenuBarIconHidden(mode: mode, controlCenterAvailable: controlCenterAvailable)
        let dockIconShown = isDockIconShown(
            mode: mode,
            showDockIconPreference: showDockIconPreference,
            controlCenterAvailable: controlCenterAvailable
        )
        guard menuBarIconHidden, !dockIconShown else { return false }
        guard !launchReason.isSilent else { return false }
        return !welcomeVisible && !licenseNoticeVisible
    }
}

enum InterfaceVisibilityCopy {
    static let controlCenterOnlyTitle = "Control Center Only"
    static let controlCenterOnlyDetail = "Use the Control Center toggle instead of the menu bar and Dock icons"
    static let addControlInstruction = "Add the Ping Protection control from Control Center → Edit Controls."
    static let returnToSettingsInstruction = "Open Ping Warden from Applications or Spotlight to return to Settings."

    static let confirmationTitle = "Use Control Center Only?"
    static let confirmationButton = "Use Control Center Only"
    static let confirmationMessage = "Ping Warden's menu bar and Dock icons will be hidden. \(addControlInstruction) To return to Settings, open Ping Warden from Applications or Spotlight."

    static let legacyStatusTitle = "Menu Bar Icon Hidden"
    static let legacyStatusDetail = "You chose Hide Menu Bar Icon in an earlier version. Ping Warden keeps its Dock icon so Settings stays one click away."
    static let showMenuBarIconButton = "Show Menu Bar Icon"

    static func interfaceFooter(mode: InterfaceVisibilityMode) -> String? {
        switch mode {
        case .menuBarIcon:
            return nil
        case .hideMenuBarIcon:
            return "Turn on Control Center Only to hide the Dock icon too, or show the menu bar icon again."
        case .controlCenterOnly:
            return "\(addControlInstruction) Ping Warden also leaves the Dock. \(returnToSettingsInstruction)"
        }
    }

    static func generalFooter(mode: InterfaceVisibilityMode) -> String? {
        switch mode {
        case .menuBarIcon:
            return nil
        case .hideMenuBarIcon:
            return "The menu bar icon is hidden, so Ping Warden keeps its Dock icon. Show Dock Icon applies again when the menu bar icon is restored."
        case .controlCenterOnly:
            return "Control Center Only is on, so Ping Warden has no menu bar or Dock icon. Use the Control Center toggle. \(returnToSettingsInstruction)"
        }
    }
}
