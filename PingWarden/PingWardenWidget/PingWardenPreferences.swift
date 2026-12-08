//
//  PingWardenPreferences.swift
//  PingWardenWidget
//
//  Copyright (c) 2025-2026 Oliver Ames. All rights reserved.
//  Licensed under the MIT License.
//

import Foundation
import os.log

private let log = Logger(subsystem: "com.amesvt.pingwarden", category: "WidgetPreferences")

final class PingWardenPreferences: @unchecked Sendable {
    static let shared = PingWardenPreferences()

    private let appGroupID = "PV3W52NDZ3.com.amesvt.pingwarden"
    private let monitoringEnabledKey = "AWDLMonitoringEnabled"
    private let effectiveMonitoringEnabledKey = "AWDLEffectiveMonitoringEnabled"
    private let lastStateKey = "AWDLLastState"
    private let protectionPauseUntilKey = "ProtectionPauseUntil"
    private let controlCenterEnabledKey = "ControlCenterWidgetEnabled"
    private let gameModeAutoDetectKey = "GameModeAutoDetect"
    private let showDockIconKey = "ShowDockIcon"
    private let showMenuDropdownMetricsKey = "ShowMenuDropdownMetrics"

    // A `lazy var` is not thread-safe, and the async intent perform() can race control rendering on first access.
    private let defaults: UserDefaults?

    let usesAppGroupSuite: Bool

    var defaultsForLicenseGate: UserDefaults {
        defaults ?? .standard
    }

    var defaultsForLaunchHandoff: UserDefaults {
        defaults ?? .standard
    }

    private init() {
        if let suite = UserDefaults(suiteName: appGroupID) {
            log.debug("Successfully connected to App Group suite")
            defaults = suite
            usesAppGroupSuite = true
        } else {
            log.error("Failed to create App Group suite, using standard defaults")
            defaults = UserDefaults.standard
            usesAppGroupSuite = false
        }
    }

    var isMonitoringEnabled: Bool {
        get {
            return defaults?.bool(forKey: monitoringEnabledKey) ?? false
        }
        set {
            guard let defaults = defaults else {
                log.error("Cannot set \(self.monitoringEnabledKey): defaults is nil")
                return
            }
            defaults.set(newValue, forKey: monitoringEnabledKey)
        }
    }

    var lastKnownState: String {
        get {
            return defaults?.string(forKey: lastStateKey) ?? "unknown"
        }
        set {
            guard let defaults = defaults else {
                log.error("Cannot set \(self.lastStateKey): defaults is nil")
                return
            }
            defaults.set(newValue, forKey: lastStateKey)
        }
    }

    var protectionPauseUntil: Date? {
        get {
            let timestamp = defaults?.double(forKey: protectionPauseUntilKey) ?? 0
            guard timestamp > 0 else { return nil }
            return Date(timeIntervalSince1970: timestamp)
        }
        set {
            guard let defaults = defaults else {
                log.error("Cannot set \(self.protectionPauseUntilKey): defaults is nil")
                return
            }
            if let newValue {
                defaults.set(newValue.timeIntervalSince1970, forKey: protectionPauseUntilKey)
            } else {
                defaults.removeObject(forKey: protectionPauseUntilKey)
            }
        }
    }

    var effectiveMonitoringEnabled: Bool {
        get {
            return defaults?.bool(forKey: effectiveMonitoringEnabledKey) ?? false
        }
        set {
            guard let defaults = defaults else {
                log.error("Cannot set \(self.effectiveMonitoringEnabledKey): defaults is nil")
                return
            }
            defaults.set(newValue, forKey: effectiveMonitoringEnabledKey)
        }
    }

    var controlCenterWidgetEnabled: Bool {
        get {
            return defaults?.bool(forKey: controlCenterEnabledKey) ?? false
        }
        set {
            guard let defaults = defaults else {
                log.error("Cannot set \(self.controlCenterEnabledKey): defaults is nil")
                return
            }
            defaults.set(newValue, forKey: controlCenterEnabledKey)
        }
    }

    var gameModeAutoDetect: Bool {
        get {
            return defaults?.bool(forKey: gameModeAutoDetectKey) ?? false
        }
        set {
            guard let defaults = defaults else {
                log.error("Cannot set \(self.gameModeAutoDetectKey): defaults is nil")
                return
            }
            defaults.set(newValue, forKey: gameModeAutoDetectKey)
        }
    }

    var showDockIcon: Bool {
        get {
            return defaults?.bool(forKey: showDockIconKey) ?? false
        }
        set {
            guard let defaults = defaults else {
                log.error("Cannot set \(self.showDockIconKey): defaults is nil")
                return
            }
            defaults.set(newValue, forKey: showDockIconKey)
        }
    }

    var showMenuDropdownMetrics: Bool {
        get {
            return defaults?.bool(forKey: showMenuDropdownMetricsKey) ?? false
        }
        set {
            guard let defaults = defaults else {
                log.error("Cannot set \(self.showMenuDropdownMetricsKey): defaults is nil")
                return
            }
            defaults.set(newValue, forKey: showMenuDropdownMetricsKey)
        }
    }
}

extension Notification.Name {
    static let awdlMonitoringStateChanged = Notification.Name("com.amesvt.pingwarden.notification.MonitoringStateChanged")
    static let awdlEffectiveMonitoringStateChanged = Notification.Name("com.amesvt.pingwarden.notification.EffectiveMonitoringStateChanged")
}
