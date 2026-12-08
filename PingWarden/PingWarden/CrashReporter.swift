//
//  CrashReporter.swift
//  PingWarden
//
//  Copyright (c) 2025-2026 Oliver Ames. All rights reserved.
//  Licensed under the MIT License.
//

import Foundation
import os.log
#if canImport(SystemConfiguration)
import SystemConfiguration
#endif

#if canImport(Sentry)
import Sentry
#endif

private let log = Logger(subsystem: "com.amesvt.pingwarden", category: "CrashReporter")

@MainActor
enum CrashReporter {
    private static var startedThisProcess = false
    static var relaunchRequired: Bool {
        PingWardenPreferences.shared.isCrashReportingEnabled && !startedThisProcess
    }

    // Not a secret: DSNs are designed to be embedded in distributed client binaries.
    private static let dsn = "https://3492628142810aa2deb988baaec35d0c@o4511410883985408.ingest.us.sentry.io/4511410888704000"

    // Posting this is how the SDK's session tracker learns an app without a key window is in use.
    static let sessionStartNotification = Notification.Name("SentryHybridSdkDidBecomeActive")

    private static var rateLimiter = DiagnosticEventRateLimiter(
        lastSent: DiagnosticRateLimitStore.load(from: rateLimitDefaults)
    )

    static var rateLimitDefaults: UserDefaults = .standard

    static var now: () -> TimeInterval = { Date().timeIntervalSince1970 }

    private static var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
    }

    private static var buildNumber: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "unknown"
    }

    static var macOSVersion: String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
    }

    static var isDebugBuild: Bool {
        #if DEBUG
        return true
        #else
        return false
        #endif
    }

    static var isReporting: Bool {
        startedThisProcess && PingWardenPreferences.shared.isCrashReportingEnabled
    }

    static func startIfEnabled() {
        guard PingWardenPreferences.shared.isCrashReportingEnabled else {
            log.info("Crash reporting opted out by user; Sentry not initialized")
            return
        }

        #if canImport(Sentry)
        let version = appVersion
        let build = buildNumber
        let environment = DiagnosticRelease.environment(
            releaseChannel: Bundle.main.infoDictionary?[DiagnosticRelease.releaseChannelInfoKey] as? String,
            isDebugBuild: isDebugBuild
        )

        SentrySDK.start { options in
            options.dsn = Self.dsn
            // Matches release.sh's `sentry_release_for_app` so dSYMs attach to the same release.
            options.releaseName = DiagnosticRelease.releaseName(shortVersion: version, build: build)
            options.dist = build
            options.environment = environment

            options.debug = false

            options.sendDefaultPii = false

            // The macOS SDK does not catch uncaught NSExceptions without this option.
            options.enableCrashHandler = true
            options.enableUncaughtNSExceptionReporting = true

            options.enableAutoSessionTracking = true
            options.sessionTrackingIntervalMillis = UInt.max

            options.tracesSampleRate = 0.0
            // Profiling is sampled as a subset of traces, so 0% tracing keeps it off.
            options.enableAutoPerformanceTracing = false
            options.enableCoreDataTracing = false
            options.enableFileIOTracing = false

            options.enableNetworkTracking = false
            options.enableNetworkBreadcrumbs = false
            options.enableCaptureFailedRequests = false

            options.enableAutoBreadcrumbTracking = false
            options.beforeBreadcrumb = { crumb in
                Self.filterBreadcrumb(crumb)
            }

            options.attachStacktrace = false

            options.enableAppHangTracking = false
            options.enableMetricKit = false
            options.enableLogs = false
            options.sendClientReports = true

            options.beforeSend = { event in
                guard PingWardenPreferences.shared.isCrashReportingEnabled else {
                    return nil
                }
                return Self.scrub(event)
            }
        }
        startedThisProcess = true
        NotificationCenter.default.post(name: sessionStartNotification, object: nil)
        log.info("Sentry initialized (release: \(version, privacy: .public), environment: \(environment, privacy: .public))")
        #else
        log.notice("Sentry SDK not linked; add via SPM: https://github.com/getsentry/sentry-cocoa")
        #endif
    }

    static func stop() {
        startedThisProcess = false
        #if canImport(Sentry)
        SentrySDK.close()
        #endif
    }

    nonisolated static func submit(_ signal: HelperTelemetrySignal) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                record(signal)
            }
        }
    }

    static func record(_ signal: HelperTelemetrySignal) {
        guard isReporting else { return }
        #if canImport(Sentry)
        switch signal {
        case .breadcrumb(let state):
            let crumb = Breadcrumb(level: .info, category: state.category)
            crumb.message = state.rawValue
            crumb.type = "info"
            SentrySDK.addBreadcrumb(crumb)
        case .problem(let report):
            let time = now()
            guard rateLimiter.shouldSend(key: report.rateLimitKey, now: time) else {
                log.debug("Helper problem \(report.problem.rawValue, privacy: .public) not sent: rate limited")
                return
            }
            DiagnosticRateLimitStore.save(rateLimiter.activeEntries(now: time), to: rateLimitDefaults)
            let event = Event(level: .warning)
            event.message = SentryMessage(formatted: report.message)
            event.fingerprint = report.fingerprint
            event.tags = report.tags(appVersion: appVersion, macOSVersion: macOSVersion)
            _ = SentrySDK.capture(event: event)
        }
        #endif
    }

    static func resetRateLimiter(_ limiter: DiagnosticEventRateLimiter? = nil) {
        rateLimiter = limiter ?? DiagnosticEventRateLimiter(
            lastSent: DiagnosticRateLimitStore.load(from: rateLimitDefaults)
        )
    }

    #if canImport(Sentry)
    nonisolated static func filterBreadcrumb(_ crumb: Breadcrumb) -> Breadcrumb? {
        StateBreadcrumb.isAllowed(category: crumb.category, message: crumb.message) ? crumb : nil
    }

    nonisolated static let ownEventFingerprints: Set<String> = ["helper-problem", "delivery-verification"]

    nonisolated static let bundlePath = Bundle.main.bundlePath

    nonisolated static func scrub(_ event: Event) -> Event {
        event.serverName = nil
        event.user = nil
        event.extra = nil
        event.transaction = nil
        event.modules = nil
        event.request = nil
        event.stacktrace = nil
        if let context = event.context {
            let kept = DiagnosticContextPolicy.filter(context)
            event.context = kept.isEmpty ? nil : kept
        }
        if let head = event.fingerprint?.first, ownEventFingerprints.contains(head) {
        } else {
            event.message = nil
            event.tags = nil
            event.fingerprint = nil
        }
        for exception in event.exceptions ?? [] {
            exception.value = nil
            exception.type = exception.type.map { scrubText($0) }
            if let mechanism = exception.mechanism {
                mechanism.desc = nil
                mechanism.data = nil
                mechanism.helpLink = nil
                mechanism.type = scrubText(mechanism.type)
            }
            reduceFrames(exception.stacktrace)
        }
        for thread in event.threads ?? [] {
            thread.name = nil
            reduceFrames(thread.stacktrace)
        }
        for image in event.debugMeta ?? [] {
            image.codeFile = image.codeFile.map { DiagnosticPaths.reduce($0, bundlePath: bundlePath) }
        }
        if let breadcrumbs = event.breadcrumbs {
            event.breadcrumbs = breadcrumbs.filter {
                StateBreadcrumb.isAllowed(category: $0.category, message: $0.message)
            }
        }
        return event
    }

    nonisolated static let localIdentifiers: [String] = {
        var names = [NSUserName(), NSFullUserName()]
        #if canImport(SystemConfiguration)
        if let computerName = SCDynamicStoreCopyComputerName(nil, nil) as String? {
            names.append(computerName)
        }
        if let localHostName = SCDynamicStoreCopyLocalHostName(nil) as String? {
            names.append(localHostName)
        }
        #endif
        return names.filter { !$0.isEmpty }
    }()

    nonisolated private static func scrubText(_ text: String) -> String {
        DiagnosticScrubber.scrub(text, knownIdentifiers: localIdentifiers)
    }

    nonisolated private static func reduceFrames(_ stacktrace: SentryStacktrace?) {
        stacktrace?.registers = [:]
        for frame in stacktrace?.frames ?? [] {
            frame.package = frame.package.map { DiagnosticPaths.reduce($0, bundlePath: bundlePath) }
            frame.fileName = frame.fileName.map { DiagnosticPaths.reduce($0, bundlePath: bundlePath) }
            frame.contextLine = nil
            frame.preContext = nil
            frame.postContext = nil
            frame.vars = nil
        }
    }
    #endif

    #if DEBUG
    static let deliveryTestFingerprint = ["delivery-verification"]

    static func sendDeliveryTestEvent() {
        guard isReporting else {
            log.notice("Sentry delivery test skipped: reporting is off")
            return
        }
        #if canImport(Sentry)
        let event = Event(level: .info)
        event.message = SentryMessage(formatted: "Delivery verification")
        event.fingerprint = deliveryTestFingerprint
        event.tags = [
            "delivery_test": "true",
            "app_version": appVersion,
            "macos_version": macOSVersion,
        ]
        let eventID = SentrySDK.capture(event: event)
        SentrySDK.flush(timeout: 5)
        log.notice("Sentry delivery test sent: \(String(describing: eventID), privacy: .public)")
        #endif
    }
    #endif
}
