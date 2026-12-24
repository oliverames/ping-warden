// Copyright (c) 2025-2026 Oliver Ames. All rights reserved.
// Licensed under the MIT License.

import Foundation

enum ProtectionFailureCopy {
    enum Action: Equatable, Sendable {
        case turnOn
        case turnOff
        case pause
        case startSession
    }

    static let helperNotResponding = "Ping Warden's helper is not responding. Open Settings → Advanced and click Repair."

    static let repairHint = "Open Settings → Advanced and click Repair."

    static func message(for action: Action, failure: HelperCommandFailure?) -> String {
        if failure == .interfaceMissing {
            let missing = "this Mac has no AWDL interface (awdl0) right now"
            switch action {
            case .turnOn: return "Ping Protection could not turn on because \(missing), so there is nothing to block."
            case .turnOff: return "Ping Protection could not turn off because \(missing). Quit Ping Warden to stop it."
            case .pause: return "Ping Protection could not pause because \(missing). Quit Ping Warden to stop it."
            case .startSession: return "The latency session did not start because \(missing), so there is nothing to block."
            }
        }
        let helperSilent = failure?.helperDidNotAnswer ?? false
        switch (action, helperSilent) {
        case (.turnOn, true):
            return "Ping Protection could not turn on because the helper is not responding. \(repairHint)"
        case (.turnOn, false):
            return "Ping Protection could not turn on. \(repairHint)"
        case (.turnOff, true):
            return "Ping Protection could not turn off because the helper is not responding. \(repairHint) If wireless sharing stays unavailable, restart your Mac."
        case (.turnOff, false):
            return "Ping Protection could not turn off. Quit Ping Warden to restore wireless sharing, then try again."
        case (.pause, true):
            return "Ping Protection could not pause because the helper is not responding. \(repairHint) If wireless sharing stays unavailable, restart your Mac."
        case (.pause, false):
            return "Ping Protection could not pause. Quit Ping Warden to restore wireless sharing, then try again."
        case (.startSession, true):
            return "Ping Protection could not turn on because the helper is not responding, so the latency session did not start. \(repairHint)"
        case (.startSession, false):
            return "Ping Protection could not turn on, so the latency session did not start."
        }
    }

    static let lostHelperConnection = "Lost connection to the helper, so Ping Protection turned off. \(repairHint)"

    static let restoreAfterReconnectFailed = "Ping Protection could not be restored after the helper restarted. \(repairHint)"

    static let setupIncomplete = "Ping Protection is waiting for setup. Choose Finish Setup to approve the helper in \(SystemSettingsCopy.loginItemsPaneName)."
}

enum SystemSettingsCopy {
    enum Variant: Equatable, Sendable {
        case loginItems
        case loginItemsAndExtensions
        case appBackgroundActivity

        init(osMajorVersion: Int) {
            switch osMajorVersion {
            case ..<15: self = .loginItems
            case 15..<26: self = .loginItemsAndExtensions
            default: self = .appBackgroundActivity
            }
        }

        var paneName: String {
            self == .loginItems ? "Login Items" : "Login Items & Extensions"
        }

        var backgroundSectionName: String {
            self == .appBackgroundActivity ? "App Background Activity" : "Allow in the Background"
        }
    }

    static func loginItemsPaneName(osMajorVersion: Int) -> String {
        Variant(osMajorVersion: osMajorVersion).paneName
    }

    static func loginItemsPath(osMajorVersion: Int) -> String {
        "System Settings → General → \(loginItemsPaneName(osMajorVersion: osMajorVersion))"
    }

    static func backgroundSectionName(osMajorVersion: Int) -> String {
        Variant(osMajorVersion: osMajorVersion).backgroundSectionName
    }

    static func switchBreadcrumb(osMajorVersion: Int) -> [String] {
        let variant = Variant(osMajorVersion: osMajorVersion)
        return ["System Settings", "General", variant.paneName, variant.backgroundSectionName]
    }

    static func turnOnInstruction(osMajorVersion: Int) -> String {
        "Turn on Ping Warden under \(backgroundSectionName(osMajorVersion: osMajorVersion)) in \(loginItemsPath(osMajorVersion: osMajorVersion))"
    }

    static let variant = Variant(osMajorVersion: currentMajorVersion)
    static let loginItemsPaneName = loginItemsPaneName(osMajorVersion: currentMajorVersion)
    static let loginItemsPath = loginItemsPath(osMajorVersion: currentMajorVersion)
    static let backgroundSectionName = backgroundSectionName(osMajorVersion: currentMajorVersion)
    static let switchBreadcrumb = switchBreadcrumb(osMajorVersion: currentMajorVersion)
    static let turnOnInstruction = turnOnInstruction(osMajorVersion: currentMajorVersion)

    private static var currentMajorVersion: Int {
        ProcessInfo.processInfo.operatingSystemVersion.majorVersion
    }
}

enum LicenseCopy {
    static let supportEmail = "oliver@ames.consulting"

    static let required = "Ping Protection needs a one-time $15 license. If you already bought one, enter the key in Settings → License. Donated before version 4? Email \(supportEmail)."

    static let transitionEnded = "The transition period has ended. \(required)"

    static func required(transitionEnded ended: Bool) -> String {
        ended ? transitionEnded : required
    }

    static func stayedOffAtLaunch(transitionEnded ended: Bool) -> String {
        "Ping Protection stayed off. \(required(transitionEnded: ended))"
    }

    static let revoked = "The license for Ping Protection is no longer valid, so protection turned off. Enter a valid key in Settings → License. If you think this is a mistake, email \(supportEmail)."

    static let keyNotAccepted = "Gumroad did not accept this key. Check that you copied the whole key from your Gumroad receipt, then try again. If it still fails, email \(supportEmail)."
}
