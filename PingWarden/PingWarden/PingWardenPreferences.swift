//
//  PingWardenPreferences.swift
//  PingWarden
//
//  Copyright (c) 2025-2026 Oliver Ames. All rights reserved.
//  Licensed under the MIT License.
//

import Foundation
import os.log

private let log = Logger(subsystem: "com.amesvt.pingwarden", category: "Preferences")

final class PingWardenPreferences: @unchecked Sendable {
    static let shared = PingWardenPreferences()

    private let appGroupID = "PV3W52NDZ3.com.amesvt.pingwarden"
    private let legacyAppGroupID = "group.com.amesvt.pingwarden"
    private let legacyMigrationKey = "LegacyAppGroupMigrationCompleted"
    private let monitoringEnabledKey = "AWDLMonitoringEnabled"
    private let effectiveMonitoringEnabledKey = "AWDLEffectiveMonitoringEnabled"
    private let protectionPauseUntilKey = "ProtectionPauseUntil" // Epoch seconds of an active pause, absent when none
    private let lastStateKey = "AWDLLastState"
    private let controlCenterEnabledKey = "ControlCenterWidgetEnabled"
    private let controlCenterOnlyKey = InterfaceVisibilityPolicy.controlCenterOnlyPreferenceKey
    private let gameModeAutoDetectKey = "GameModeAutoDetect"
    private let showDockIconKey = "ShowDockIcon"
    private let showMenuDropdownMetricsKey = "ShowMenuDropdownMetrics"
    private let completedSessionCountKey = "CompletedProtectedSessionCount"
    private let lifetimeInterventionCountKey = "LifetimeInterventionCount"
    private let crashReportingEnabledKey = CrashReportingPolicy.preferenceKey
    private let betaChannelEnabledKey = "BetaChannelEnabled"
    private let lastSeenWhatsNewVersionKey = "LastSeenWhatsNewVersion"

    let defaults: UserDefaults

    private init() {
        if let suite = UserDefaults(suiteName: appGroupID) {
            log.debug("Successfully connected to App Group suite")
            defaults = suite
        } else {
            log.error("Failed to create App Group suite, using standard defaults")
            defaults = UserDefaults.standard
        }

        migrateLegacyPreferencesIfAvailable()

        // `register` only applies when the key has never been written.
        CrashReportingPolicy.registerDefault(in: defaults)
    }

    private func migrateLegacyPreferencesIfAvailable() {
        guard !defaults.bool(forKey: legacyMigrationKey) else { return }

        if #available(macOS 15.0, *) {
            defaults.set(true, forKey: legacyMigrationKey)
            return
        }

        do {
            let data = try Data(contentsOf: legacyPreferencesURL)
            guard let values = try PropertyListSerialization.propertyList(
                from: data,
                options: [],
                format: nil
            ) as? [String: Any] else {
                log.warning("Legacy App Group preferences were not a dictionary")
                defaults.set(true, forKey: legacyMigrationKey)
                return
            }

            for (key, value) in values where defaults.object(forKey: key) == nil {
                defaults.set(value, forKey: key)
            }
            log.info("Migrated \(values.count) legacy App Group preference values")
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            log.debug("No legacy App Group preferences found")
        } catch {
            log.warning("Legacy App Group migration failed: \(error.localizedDescription)")
            return
        }

        defaults.set(true, forKey: legacyMigrationKey)
    }

    var isMonitoringEnabled: Bool {
        get { defaults.bool(forKey: monitoringEnabledKey) }
        set {
            defaults.set(newValue, forKey: monitoringEnabledKey)
            DistributedNotificationCenter.default().postNotificationName(
                .awdlMonitoringStateChanged,
                object: nil,
                userInfo: nil,
                deliverImmediately: true
            )
            ControlCenterSupport.reloadPingProtectionControl()
        }
    }

    var effectiveMonitoringEnabled: Bool {
        get { defaults.bool(forKey: effectiveMonitoringEnabledKey) }
        set {
            defaults.set(newValue, forKey: effectiveMonitoringEnabledKey)
            DistributedNotificationCenter.default().postNotificationName(
                .awdlEffectiveMonitoringStateChanged,
                object: nil,
                userInfo: nil,
                deliverImmediately: true
            )
            NotificationCenter.default.post(name: .awdlMonitorStateChanged, object: nil)
            ControlCenterSupport.reloadPingProtectionControl()
        }
    }

    var lastKnownState: String {
        get { defaults.string(forKey: lastStateKey) ?? "unknown" }
        set { defaults.set(newValue, forKey: lastStateKey) }
    }

    var protectionPauseUntil: Date? {
        get {
            let timestamp = defaults.double(forKey: protectionPauseUntilKey)
            guard timestamp > 0 else { return nil }
            return Date(timeIntervalSince1970: timestamp)
        }
        set {
            if let newValue {
                defaults.set(newValue.timeIntervalSince1970, forKey: protectionPauseUntilKey)
            } else {
                defaults.removeObject(forKey: protectionPauseUntilKey)
            }
        }
    }

    var controlCenterWidgetEnabled: Bool {
        get { defaults.bool(forKey: controlCenterEnabledKey) }
        set {
            defaults.set(newValue, forKey: controlCenterEnabledKey)
            NotificationCenter.default.post(name: .controlCenterModeChanged, object: nil)
        }
    }

    var controlCenterOnlyEnabled: Bool {
        defaults.bool(forKey: controlCenterOnlyKey)
    }

    var interfaceVisibilityMode: InterfaceVisibilityMode {
        InterfaceVisibilityPolicy.mode(
            controlCenterOnlySaved: controlCenterOnlyEnabled,
            legacyHideMenuBarIconSaved: controlCenterWidgetEnabled
        )
    }

    func enableControlCenterOnly() {
        defaults.set(true, forKey: controlCenterOnlyKey)
        NotificationCenter.default.post(name: .controlCenterModeChanged, object: nil)
    }

    func showMenuBarIcon() {
        if defaults.bool(forKey: controlCenterOnlyKey) {
            defaults.set(false, forKey: controlCenterOnlyKey)
        }
        if defaults.bool(forKey: controlCenterEnabledKey) {
            defaults.set(false, forKey: controlCenterEnabledKey)
        }
        NotificationCenter.default.post(name: .controlCenterModeChanged, object: nil)
    }

    var gameModeAutoDetect: Bool {
        get { defaults.bool(forKey: gameModeAutoDetectKey) }
        set {
            defaults.set(newValue, forKey: gameModeAutoDetectKey)
            NotificationCenter.default.post(name: .gameModeAutoDetectChanged, object: nil)
        }
    }

    var showDockIcon: Bool {
        get { defaults.bool(forKey: showDockIconKey) }
        set {
            defaults.set(newValue, forKey: showDockIconKey)
            NotificationCenter.default.post(name: .dockIconVisibilityChanged, object: nil)
        }
    }

    var showMenuDropdownMetrics: Bool {
        get { defaults.bool(forKey: showMenuDropdownMetricsKey) }
        set {
            defaults.set(newValue, forKey: showMenuDropdownMetricsKey)
            NotificationCenter.default.post(name: .menuDropdownMetricsChanged, object: nil)
        }
    }

    var completedProtectedSessionCount: Int {
        get { max(0, defaults.integer(forKey: completedSessionCountKey)) }
        set { defaults.set(max(0, newValue), forKey: completedSessionCountKey) }
    }

    var lifetimeInterventionCount: Int {
        get { max(0, defaults.integer(forKey: lifetimeInterventionCountKey)) }
        set { defaults.set(max(0, newValue), forKey: lifetimeInterventionCountKey) }
    }

    var isCrashReportingEnabled: Bool {
        get { defaults.bool(forKey: crashReportingEnabledKey) }
        set { defaults.set(newValue, forKey: crashReportingEnabledKey) }
    }

    var betaChannelEnabled: Bool {
        get { defaults.bool(forKey: betaChannelEnabledKey) }
        set { defaults.set(newValue, forKey: betaChannelEnabledKey) }
    }

    var lastSeenWhatsNewVersion: String? {
        get { defaults.string(forKey: lastSeenWhatsNewVersionKey) }
        set { defaults.set(newValue, forKey: lastSeenWhatsNewVersionKey) }
    }

    func resetForRemoval() {
        CrashReportingPolicy.prepareForRemoval(in: defaults)
        defaults.removePersistentDomain(forName: appGroupID)

        if #unavailable(macOS 15.0),
           FileManager.default.fileExists(atPath: legacyPreferencesURL.path) {
            do {
                try FileManager.default.removeItem(at: legacyPreferencesURL)
            } catch {
                log.warning("Could not remove legacy App Group preferences: \(error.localizedDescription)")
            }
        }
    }

    private var legacyPreferencesURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Group Containers", isDirectory: true)
            .appendingPathComponent(legacyAppGroupID, isDirectory: true)
            .appendingPathComponent("Library/Preferences", isDirectory: true)
            .appendingPathComponent("\(legacyAppGroupID).plist", isDirectory: false)
    }
}

extension Notification.Name {
    static let awdlMonitoringStateChanged = Notification.Name("com.amesvt.pingwarden.notification.MonitoringStateChanged")
    static let awdlEffectiveMonitoringStateChanged = Notification.Name("com.amesvt.pingwarden.notification.EffectiveMonitoringStateChanged")
    static let awdlMonitorStateChanged = Notification.Name("com.amesvt.pingwarden.notification.MonitorStateChanged")
    static let controlCenterModeChanged = Notification.Name("com.amesvt.pingwarden.notification.ControlCenterModeChanged")
    static let gameModeAutoDetectChanged = Notification.Name("com.amesvt.pingwarden.notification.GameModeAutoDetectChanged")
    static let dockIconVisibilityChanged = Notification.Name("com.amesvt.pingwarden.notification.DockIconVisibilityChanged")
    static let menuDropdownMetricsChanged = Notification.Name("com.amesvt.pingwarden.notification.MenuDropdownMetricsChanged")
}
