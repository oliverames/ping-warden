// Copyright (c) 2025-2026 Oliver Ames. All rights reserved.
// Licensed under the MIT License.

import Foundation

enum HelperDiagnosticState: String, Sendable, CaseIterable {
    case enabled
    case notRegistered = "not_registered"
    case requiresApproval = "requires_approval"
    case notFound = "not_found"
    case unknown
}

enum HelperProblem: String, Sendable, CaseIterable {
    case helperBundleInvalid = "helper_bundle_invalid"
    case registrationFailed = "registration_failed"
    case registrationIncomplete = "registration_incomplete"
    case registrationApprovalTimedOut = "registration_approval_timed_out"
    case repairFailed = "repair_failed"
    case protectionEnableFailed = "protection_enable_failed"
    case protectionDisableFailed = "protection_disable_failed"
    case protectionReassertFailed = "protection_reassert_failed"
    case helperConnectionLost = "helper_connection_lost"
    case helperUnresponsive = "helper_unresponsive"
}

enum HelperFailureReason: String, Sendable {
    case timedOut = "timed_out"
    case noConnection = "no_connection"
    case xpcError = "xpc_error"
    case declined

    init(_ failure: HelperCommandFailure) {
        switch failure {
        case .timedOut: self = .timedOut
        case .noConnection: self = .noConnection
        case .rejected: self = .xpcError
        case .declined, .interfaceMissing: self = .declined
        }
    }
}

enum HelperDeclineReason: String, Sendable, CaseIterable {
    case shuttingDown = "shutting_down"
    case monitorStopped = "monitor_stopped"
    case readFailed = "read_failed"
    case writeFailed = "write_failed"
    case confirmReadFailed = "confirm_read_failed"
    case notConfirmed = "not_confirmed"
    case unknown

    static let minimumHelperVersion = "4.4.1"

    init(helperCode: Int) {
        switch helperCode {
        case 1: self = .shuttingDown
        case 2: self = .monitorStopped
        case 3: self = .readFailed
        case 4: self = .writeFailed
        case 5: self = .confirmReadFailed
        case 6: self = .notConfirmed
        default: self = .unknown
        }
    }

    static func helperCanReport(version: String) -> Bool {
        guard version.first?.isNumber == true else { return false }
        return version.compare(minimumHelperVersion, options: .numeric) != .orderedAscending
    }
}

enum HelperLateReply: String, Sendable, CaseIterable {
    case under10Seconds = "under_10s"
    case under20Seconds = "10_to_20s"
    case over20Seconds = "over_20s"
    case none

    init(replyDelay: TimeInterval?) {
        switch replyDelay {
        case nil: self = .none
        case let delay? where delay < 10: self = .under10Seconds
        case let delay? where delay < 20: self = .under20Seconds
        case _?: self = .over20Seconds
        }
    }
}

struct HelperProblemReport: Equatable, Sendable {
    static let reportableErrorDomains: Set<String> = [
        "SMAppServiceErrorDomain",
        NSPOSIXErrorDomain,
        NSCocoaErrorDomain,
        NSOSStatusErrorDomain,
        NSMachErrorDomain,
    ]

    let problem: HelperProblem
    let helperState: HelperDiagnosticState
    let failureReason: HelperFailureReason?
    let errorDomain: String?
    let errorCode: Int?
    private(set) var lateReply: HelperLateReply?
    let declineReason: HelperDeclineReason?

    init(
        problem: HelperProblem,
        helperState: HelperDiagnosticState,
        failure: HelperCommandFailure? = nil,
        error: NSError? = nil,
        lateReply: HelperLateReply? = nil,
        declineReason: HelperDeclineReason? = nil,
        posixError: Int = 0
    ) {
        self.problem = problem
        self.helperState = helperState
        self.lateReply = lateReply
        self.failureReason = failure.map(HelperFailureReason.init)
        self.declineReason = declineReason
        if let error {
            errorDomain = Self.reportableDomain(error.domain)
            errorCode = error.code
        } else if case .rejected(let code)? = failure {
            // NSXPCConnection errors are Cocoa errors (4097, 4099, ...).
            errorDomain = NSCocoaErrorDomain
            errorCode = code
        } else if posixError != 0 {
            errorDomain = NSPOSIXErrorDomain
            errorCode = posixError
        } else {
            errorDomain = nil
            errorCode = nil
        }
    }

    static func reportsDisableFailure(
        helperState: HelperDiagnosticState,
        failure: HelperCommandFailure?
    ) -> Bool {
        guard helperState == .notFound || helperState == .notRegistered else { return true }
        switch failure {
        case .rejected?, .noConnection?: return false
        case .timedOut?, .declined?, .interfaceMissing?, nil: return true
        }
    }

    static func reportableDomain(_ domain: String) -> String {
        reportableErrorDomains.contains(domain) ? domain : "other"
    }

    func withLateReply(_ lateReply: HelperLateReply) -> HelperProblemReport {
        var report = self
        report.lateReply = lateReply
        return report
    }

    var rateLimitKey: String { problem.rawValue }

    var fingerprint: [String] {
        [
            "helper-problem",
            problem.rawValue,
            failureReason?.rawValue ?? "none",
            errorDomain ?? "none",
            errorCode.map(String.init) ?? "none",
        ]
    }

    var message: String {
        "Helper problem: \(problem.rawValue)"
    }

    func tags(appVersion: String, macOSVersion: String) -> [String: String] {
        var tags = [
            "helper_problem": problem.rawValue,
            "helper_state": helperState.rawValue,
            "app_version": appVersion,
            "macos_version": macOSVersion,
        ]
        if let failureReason { tags["failure_reason"] = failureReason.rawValue }
        if let lateReply { tags["late_reply"] = lateReply.rawValue }
        if let declineReason { tags["decline_reason"] = declineReason.rawValue }
        if let errorDomain { tags["error_domain"] = errorDomain }
        if let errorCode { tags["error_code"] = String(errorCode) }
        return tags
    }
}

enum StateBreadcrumb: String, Sendable, CaseIterable {
    case setupStarted = "setup.started"
    case setupAwaitingApproval = "setup.awaiting_approval"
    case setupSucceeded = "setup.succeeded"
    case setupFailed = "setup.failed"
    case repairStarted = "repair.started"
    case repairSucceeded = "repair.succeeded"
    case repairFailed = "repair.failed"
    case repairNeedsApproval = "repair.needs_approval"
    case protectionEnableRequested = "protection.enable_requested"
    case protectionEnabled = "protection.enabled"
    case protectionEnableFailed = "protection.enable_failed"
    case protectionDisableRequested = "protection.disable_requested"
    case protectionDisabled = "protection.disabled"
    case protectionDisableFailed = "protection.disable_failed"
    case helperConnectionInterrupted = "helper.connection_interrupted"
    case helperConnectionLost = "helper.connection_lost"
    case setupWindowOpened = "window.setup_opened"
    case settingsWindowOpened = "window.settings_opened"
    case aboutWindowOpened = "window.about_opened"
    case licenseNoticeWindowOpened = "window.license_notice_opened"

    static let categoryPrefix = "app."

    var category: String {
        Self.categoryPrefix + String(rawValue.prefix(while: { $0 != "." }))
    }

    static let allowedCategories: Set<String> = Set(allCases.map(\.category))

    static func isAllowed(category: String, message: String?) -> Bool {
        guard allowedCategories.contains(category), let message else { return false }
        return StateBreadcrumb(rawValue: message)?.category == category
    }
}

enum HelperTelemetrySignal: Sendable, Equatable {
    case breadcrumb(StateBreadcrumb)
    case problem(HelperProblemReport)
}

struct DiagnosticEventRateLimiter {
    let minimumInterval: TimeInterval
    let sessionCap: Int
    // Last send per key, in seconds since 1970.
    private(set) var lastSent: [String: TimeInterval]
    private(set) var sentCount = 0

    init(
        minimumInterval: TimeInterval = 30 * 60,
        sessionCap: Int = 10,
        lastSent: [String: TimeInterval] = [:]
    ) {
        self.minimumInterval = minimumInterval
        self.sessionCap = sessionCap
        self.lastSent = lastSent
    }

    mutating func shouldSend(key: String, now: TimeInterval) -> Bool {
        guard sentCount < sessionCap else { return false }
        if let last = lastSent[key], now >= last, now - last < minimumInterval {
            return false
        }
        lastSent[key] = now
        sentCount += 1
        return true
    }

    func activeEntries(now: TimeInterval) -> [String: TimeInterval] {
        lastSent.filter { now >= $0.value && now - $0.value < minimumInterval }
    }
}

enum DiagnosticRateLimitStore {
    static let defaultsKey = "DiagnosticsHelperEventLastSent"

    static func load(from defaults: UserDefaults) -> [String: TimeInterval] {
        guard let stored = defaults.dictionary(forKey: defaultsKey) else { return [:] }
        var values: [String: TimeInterval] = [:]
        for (key, value) in stored {
            guard HelperProblem(rawValue: key) != nil,
                  let number = value as? NSNumber,
                  number.doubleValue.isFinite else { continue }
            values[key] = number.doubleValue
        }
        return values
    }

    static func save(_ values: [String: TimeInterval], to defaults: UserDefaults) {
        if values.isEmpty {
            defaults.removeObject(forKey: defaultsKey)
        } else {
            defaults.set(values, forKey: defaultsKey)
        }
    }
}

enum DiagnosticPaths {
    static let bundleName = "Ping Warden.app"

    static let systemPrefixes = ["/System/Library/", "/System/iOSSupport/", "/System/Cryptexes/", "/usr/lib/", "/usr/libexec/"]

    static func reduce(_ path: String, bundlePath: String) -> String {
        let bundle = bundlePath.hasSuffix("/") ? String(bundlePath.dropLast()) : bundlePath
        if bundle.split(separator: "/").count >= 1,
           let range = path.range(of: bundle + "/", options: [.anchored, .caseInsensitive]) {
            return bundleName + "/" + path[range.upperBound...]
        }
        if !path.contains("/../"), systemPrefixes.contains(where: { path.hasPrefix($0) }) {
            return path
        }
        return (path as NSString).lastPathComponent
    }
}

enum DiagnosticRelease {
    static let bundleIdentifier = "com.amesvt.pingwarden"

    static func releaseName(shortVersion: String, build: String) -> String {
        "\(bundleIdentifier)@\(shortVersion)+\(build)"
    }

    static let releaseChannelInfoKey = "PingWardenReleaseChannel"

    static func environment(releaseChannel: String?, isDebugBuild: Bool) -> String {
        if isDebugBuild { return "development" }
        if releaseChannel?.trimmingCharacters(in: .whitespaces).lowercased() == "beta" { return "beta" }
        return "production"
    }
}

enum DiagnosticContextPolicy {
    static let allowedKeys: [String: Set<String>] = [
        "app": ["app_version", "app_build"],
        "os": ["name", "version", "build"],
        "device": ["family", "model", "arch"],
    ]

    static func filter(_ contexts: [String: [String: Any]]) -> [String: [String: Any]] {
        var kept: [String: [String: Any]] = [:]
        for (name, values) in contexts {
            guard let allowed = allowedKeys[name] else { continue }
            let filtered = values.filter { allowed.contains($0.key) }
            if !filtered.isEmpty { kept[name] = filtered }
        }
        return kept
    }
}

enum DiagnosticScrubber {
    static let redactedURL = "<url>"
    static let redactedEmail = "<email>"
    static let redactedIP = "<ip>"
    static let redactedMAC = "<mac>"
    static let redactedHost = "<host>"
    static let redactedUser = "<user>"
    static let redactedName = "<name>"

    static let codeSuffixes: Set<String> = [
        "swift", "m", "h", "c", "cpp", "hpp", "plist", "framework",
        "dylib", "xpc", "appex", "bundle", "nib", "xib", "storyboard",
        "json", "xml", "txt", "log", "strings", "dmg",
    ]

    private static let tld = #"(\p{L}[\p{L}\p{M}]{1,62}|[Xx][Nn]--[A-Za-z0-9-]{1,59})"#
    private static let label = #"[\p{L}\p{N}](?:[\p{L}\p{M}\p{N}-]{0,61}[\p{L}\p{M}\p{N}])?"#

    private static let urlPattern = regex(#"[A-Za-z][A-Za-z0-9+.-]*://[^\s"'<>]+"#)
    private static let emailPattern = regex(#"[\p{L}\p{M}\p{N}._%+-]+@(?:"# + label + #"\.)+"# + tld + #"(?![\p{L}\p{M}\p{N}_-])"#)
    private static let usersPathPattern = regex(#"(?i)/(Users|home)/[^/\s"']+"#)
    private static let tildeUserPattern = regex(#"(?<![\p{L}\p{N}_/~])~[A-Za-z_][A-Za-z0-9._-]*"#)
    private static let windowsHomePattern = regex(#"(?i)\b([A-Z]):\\(Users|Documents and Settings)\\[^\\\r\n"']+"#)
    private static let mixedIPPattern = regex(
        #"(?<![0-9A-Za-z:.])(?:[0-9A-Fa-f]{0,4}:){2,6}(?:\d{1,3}\.){3}\d{1,3}(?:%[0-9A-Za-z._-]+)?(?![0-9A-Za-z.])"#
    )
    private static let macPattern = regex(
        #"(?<![0-9A-Fa-f:.-])(?:[0-9A-Fa-f]{2}([:-])(?:[0-9A-Fa-f]{2}\1){4}[0-9A-Fa-f]{2}|(?:[0-9A-Fa-f]{4}\.){2}[0-9A-Fa-f]{4})(?![0-9A-Fa-f:.-])"#
    )
    private static let ipv6Pattern: NSRegularExpression = {
        let hex = "[0-9A-Fa-f]{1,4}"
        let zone = "(?:%[0-9A-Za-z._-]+)?"
        let before = "(?<![0-9A-Za-z:])"
        let after = "(?![0-9A-Za-z:])"
        let forms = [
            "(?:\(hex):){7}\(hex)",
            "(?:\(hex):){1,7}:(?:\(hex)(?::\(hex)){0,6})?",
            "::(?:\(hex)(?::\(hex)){0,6})",
            "::",
        ]
        return regex(forms.map { before + $0 + zone + after }.joined(separator: "|"))
    }()
    private static let ipv4Pattern = regex(#"(?<![0-9.])(?:\d{1,3}\.){3}\d{1,3}(?![0-9.])"#)
    private static let hostPattern = regex(
        #"(?<![\p{L}\p{M}\p{N}_.-])(?:"# + label + #"\.)+"# + tld + #"(?![\p{L}\p{M}\p{N}_-])(?::\d{1,5})?(?:/[^\s"'<>]*)?"#
    )

    static func scrub(
        _ text: String,
        homeDirectory: String = NSHomeDirectory(),
        knownIdentifiers: [String] = []
    ) -> String {
        var result = text
        for identifier in knownIdentifiers.sorted(by: { $0.count > $1.count }) {
            let trimmed = identifier.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            if trimmed.count >= 3 {
                result = result.replacingOccurrences(
                    of: trimmed,
                    with: redactedName,
                    options: [.caseInsensitive, .diacriticInsensitive]
                )
            } else {
                result = replace(
                    regex("(?i)(?<![\\p{L}\\p{M}\\p{N}])" + NSRegularExpression.escapedPattern(for: trimmed) + "(?![\\p{L}\\p{M}\\p{N}])"),
                    in: result,
                    with: redactedName
                )
            }
        }
        result = replace(urlPattern, in: result, with: redactedURL)
        result = replace(emailPattern, in: result, with: redactedEmail)
        result = scrubPath(result, homeDirectory: homeDirectory)
        result = replace(mixedIPPattern, in: result, with: redactedIP)
        result = replace(macPattern, in: result, with: redactedMAC)
        result = replace(ipv6Pattern, in: result, with: redactedIP)
        result = replace(ipv4Pattern, in: result, with: redactedIP)
        result = replaceHosts(in: result)
        return result
    }

    static func scrubPath(_ path: String, homeDirectory: String = NSHomeDirectory()) -> String {
        var result = path
        let home = homeDirectory.hasSuffix("/") ? String(homeDirectory.dropLast()) : homeDirectory
        if home.split(separator: "/").count >= 2 {
            result = replace(
                regex("(?i)" + NSRegularExpression.escapedPattern(for: home) + #"(?=/|$|[\s"'])"#),
                in: result,
                with: "~"
            )
        }
        result = replaceTemplate(usersPathPattern, in: result, template: "/$1/\(redactedUser)")
        result = replace(tildeUserPattern, in: result, with: "~\(redactedUser)")
        result = replaceTemplate(windowsHomePattern, in: result, template: #"$1:\\$2\\"# + redactedUser)
        return result
    }

    private static func regex(_ pattern: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: pattern)
    }

    private static func replace(_ pattern: NSRegularExpression, in text: String, with literal: String) -> String {
        replaceTemplate(pattern, in: text, template: NSRegularExpression.escapedTemplate(for: literal))
    }

    private static func replaceTemplate(_ pattern: NSRegularExpression, in text: String, template: String) -> String {
        pattern.stringByReplacingMatches(
            in: text,
            range: NSRange(text.startIndex..., in: text),
            withTemplate: template
        )
    }

    private static func replaceHosts(in text: String) -> String {
        let nsText = text as NSString
        var result = ""
        var cursor = 0
        for match in hostPattern.matches(in: text, range: NSRange(location: 0, length: nsText.length)) {
            let suffix = nsText.substring(with: match.range(at: 1)).lowercased()
            guard !codeSuffixes.contains(suffix) else { continue }
            result += nsText.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            result += redactedHost
            cursor = match.range.location + match.range.length
        }
        result += nsText.substring(from: cursor)
        return result
    }
}
