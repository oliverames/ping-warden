//
//  PingWardenMonitor.swift
//  PingWarden
//
//  Copyright (c) 2025-2026 Oliver Ames. All rights reserved.
//  Licensed under the MIT License.
//

import Foundation
import AppKit
import ServiceManagement
import os.log

private let log = Logger(subsystem: "com.amesvt.pingwarden", category: "Monitor")

private let signposter = OSSignposter(subsystem: "com.amesvt.pingwarden", category: "Performance")

final class LockedValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    @discardableResult
    func withValue<Result>(_ body: (inout Value) -> Result) -> Result {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}

class PingWardenMonitor: @unchecked Sendable {
    static let shared = PingWardenMonitor()

    private let xpcServiceName = "com.amesvt.pingwarden.xpc"

    private let helperPlistName = "com.amesvt.pingwarden.helper.plist"

    private let registrationTimeoutSeconds: TimeInterval = 60.0

    private let maxXPCRetries = 3

    // Three tries allow a slow helper as long as a protection command does.
    private var helperReplyTimeout: TimeInterval = 5.0

    private var helperRetryDelay: TimeInterval = 1.0

    private var declineReasonTimeout: TimeInterval = 2.0

    // On slower Macs the helper confirmed 5 to 10 seconds after the request.
    private var enableCommandTimeout: TimeInterval = 15.0

    private var disableCommandTimeout: TimeInterval = 15.0

    private var lateReplyGrace: TimeInterval = 15.0

    private var heldTimeoutReports: [UInt64: HelperProblemReport] = [:]

    private let freshRegistrationConfirmAttempts = 5

    private var registrationPollInterval: TimeInterval = 1.0

    private var notRegisteredGraceSeconds: TimeInterval = 10.0

    private var loginItemsHandoffDelay: TimeInterval = 10.0

    // Registering moments after unregistering can be refused with Operation not permitted.
    private var registrationRetryInterval: TimeInterval = 2.0
    private let refusedRegistrationRetries = 3

    private var _xpcRetryCount = 0

    private lazy var helperService: SMAppService = {
        return SMAppService.daemon(plistName: helperPlistName)
    }()

    private var _xpcConnection: NSXPCConnection?

    private let stateLock = NSLock()
    private var _isMonitoring = false
    private var _confirmedMonitoring = false

    private var _isRegisteringHelper = false

    private var _registrationAttempts = 0
    private let maxRegistrationAttempts = 3

    private var _isHandlingInvalidation = false

    private var _protectionOperationGeneration: UInt64 = 0
    private var _desiredProtectionEnabled = false

    private var _operationEndedByConnectionDrop: (ended: UInt64, next: UInt64)?

    private var _lastCommandFailure: HelperCommandFailure?

    private var _lastConnectionFailure: HelperCommandFailure?

    private var _isRepairingHelper = false
    private var _reconnectDeferredForRepair = false

    private var repairCompletions: [@Sendable (Bool) -> Void] = []

    var defersProtectionReassertion = false

    private var pendingEnable: EnableRequest?

    private var pendingStopCount = 0

    private final class EnableRequest: @unchecked Sendable {
        let operationID: UInt64
        var persistUserPreference: Bool
        private var waiters: [@Sendable (Bool) -> Void] = []

        init(operationID: UInt64, persistUserPreference: Bool, completion: (@Sendable (Bool) -> Void)?) {
            self.operationID = operationID
            self.persistUserPreference = persistUserPreference
            if let completion { waiters.append(completion) }
        }

        func join(persistUserPreference: Bool, completion: (@Sendable (Bool) -> Void)?) {
            self.persistUserPreference = self.persistUserPreference || persistUserPreference
            if let completion { waiters.append(completion) }
        }

        func finish(_ success: Bool) {
            let current = waiters
            waiters = []
            current.forEach { $0(success) }
        }
    }

    var automatedErrorHandler: (@Sendable (String) -> Void)?

    var helperResponseHandler: (@Sendable () -> Void)?

    var telemetryHandler: (@Sendable (HelperTelemetrySignal) -> Void)? {
        get { telemetryState.withValue { $0.handler } }
        set {
            let pending: [HelperTelemetrySignal] = telemetryState.withValue { state in
                state.handler = newValue
                defer { state.pending = [] }
                return newValue == nil ? [] : state.pending
            }
            if let newValue {
                pending.forEach { newValue($0) }
            }
        }
    }

    private struct TelemetryState {
        var handler: (@Sendable (HelperTelemetrySignal) -> Void)?
        var pending: [HelperTelemetrySignal] = []
    }

    private let telemetryState = LockedValue(TelemetryState())
    private let maxPendingTelemetry = 32

    var awdlInterfaceExists: () -> Bool = { if_nametoindex("awdl0") != 0 }

    private(set) var lastSetupFailureMessage: String?

    private var pendingRegistrationPresentsErrors = true

    private(set) var registrationOpenedLoginItems = false

    private var xpcConnection: NSXPCConnection? {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _xpcConnection
        }
        set {
            stateLock.lock()
            defer { stateLock.unlock() }
            _xpcConnection = newValue
        }
    }

    private var isRegisteringHelper: Bool {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _isRegisteringHelper
        }
        set {
            stateLock.lock()
            defer { stateLock.unlock() }
            _isRegisteringHelper = newValue
        }
    }

    private var xpcRetryCount: Int {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _xpcRetryCount
        }
        set {
            stateLock.lock()
            defer { stateLock.unlock() }
            _xpcRetryCount = newValue
        }
    }

    private var isMonitoring: Bool {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _isMonitoring
        }
        set {
            stateLock.lock()
            defer { stateLock.unlock() }
            _isMonitoring = newValue
            _confirmedMonitoring = newValue
        }
    }

    private let stateObservers = StateObserverRegistry()

    private var registrationTimer: Timer?

    private var registrationTimeoutTimer: Timer?

    private var registrationPollStartedAt: TimeInterval = 0
    private var registrationNotRegisteredSince: TimeInterval?
    private var registrationLastPolledStatus: SMAppService.Status?
    private var registrationOpensLoginItemsIfPending = false
    private var registrationFailureDetail: String?
    private var registrationRetriesRemaining = 0
    private var registrationLastRetryAt: TimeInterval?

    private var _cachedHelperStatus: SMAppService.Status?
    private var _lastObservedHelperStatus: SMAppService.Status?
    private var _cachedHelperStatusTime: TimeInterval = 0

    private let helperStatusCacheLifetime: TimeInterval = 2

    private var pendingRegistrationCompletion: (@Sendable (Bool) -> Void)?

    private init() {
        log.info("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
        log.info("PingWardenMonitor v\(version) initializing (SMAppService + XPC)...")
        log.info("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

        let status = refreshHelperStatus()
        log.info("  Helper service status: \(self.statusDescription(status))")
        log.info("  XPC service name: \(self.xpcServiceName)")
        log.info("  Helper plist: \(self.helperPlistName)")

        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.invalidateHelperStatus()
        }

        if status == .enabled {
            log.info("  Helper already enabled, connecting XPC...")
            connectXPC()

            if PingWardenPreferences.shared.isMonitoringEnabled {
                if !LicenseManager.launchGateAllowsProtection {
                    log.info("  Monitoring restore blocked: no valid license entitlement at launch")
                } else if let pausedUntil = PingWardenPreferences.shared.protectionPauseUntil,
                   pausedUntil > Date() {
                    log.info("  Monitoring restore deferred: paused until \(pausedUntil)")
                } else {
                    log.info("  Restoring monitoring state from preferences")
                    startMonitoring(persistUserPreference: false)
                }
            }
        }

        log.info("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    }

    // MARK: - Public API

    var isHelperRegistered: Bool {
        registrationStatus == .enabled
    }

    var registrationStatus: SMAppService.Status {
        let now = ProcessInfo.processInfo.systemUptime
        stateLock.lock()
        let cached = _cachedHelperStatus
        let age = now - _cachedHelperStatusTime
        stateLock.unlock()
        if let cached, age < helperStatusCacheLifetime {
            return cached
        }
        return refreshHelperStatus()
    }

    @discardableResult
    func refreshHelperStatus() -> SMAppService.Status {
        // Never hold stateLock across the system call.
        let status = helperService.status
        let now = ProcessInfo.processInfo.systemUptime
        stateLock.lock()
        _cachedHelperStatus = status
        _lastObservedHelperStatus = status
        _cachedHelperStatusTime = now
        stateLock.unlock()
        return status
    }

    private var helperIsEnabledNow: Bool {
        refreshHelperStatus() == .enabled
    }

    private func invalidateHelperStatus() {
        stateLock.lock()
        _cachedHelperStatus = nil
        stateLock.unlock()
    }

    var isMonitoringActive: Bool {
        stateLock.lock()
        let active = _isMonitoring && _confirmedMonitoring && _xpcConnection != nil
        stateLock.unlock()
        return active
    }

    var isMonitoringRequested: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isMonitoring
    }

    var isProtectionDesired: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _desiredProtectionEnabled
    }

    var isProtectionCommandInFlight: Bool {
        pendingEnable != nil || pendingStopCount > 0
    }

    var isRepairingHelper: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isRepairingHelper
    }

    var isHelperSetupInProgress: Bool { isRegisteringHelper }

    var lastCommandFailure: HelperCommandFailure? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _lastCommandFailure
    }

    private func recordCommandFailure(_ failure: HelperCommandFailure?) {
        stateLock.lock()
        _lastCommandFailure = failure
        stateLock.unlock()
    }

    private func recordCommandTimeout() {
        stateLock.lock()
        if _lastCommandFailure == nil {
            _lastCommandFailure = .timedOut
        }
        stateLock.unlock()
    }

    private func helperResponded() {
        let handler = helperResponseHandler
        DispatchQueue.main.async { handler?() }
    }

    private func recordBreadcrumb(_ state: StateBreadcrumb) {
        emitTelemetry(.breadcrumb(state))
    }

    private func emitTelemetry(_ signal: HelperTelemetrySignal) {
        let limit = maxPendingTelemetry
        let handler: (@Sendable (HelperTelemetrySignal) -> Void)? = telemetryState.withValue { state in
            if let handler = state.handler { return handler }
            if state.pending.count < limit { state.pending.append(signal) }
            return nil
        }
        handler?(signal)
    }

    private func recordFailure(
        _ breadcrumb: StateBreadcrumb?,
        problem: HelperProblem,
        failure: HelperCommandFailure? = nil,
        error: NSError? = nil,
        declineReason: HelperDeclineReason? = nil,
        posixError: Int = 0,
        heldForLateReply hold: (operationID: UInt64, until: DispatchTime)? = nil
    ) {
        if let breadcrumb {
            emitTelemetry(.breadcrumb(breadcrumb))
        }
        let report = HelperProblemReport(
            problem: problem,
            helperState: cachedDiagnosticState(),
            failure: failure,
            error: error,
            declineReason: declineReason,
            posixError: posixError
        )
        guard let hold, failure == .timedOut else {
            emitTelemetry(.problem(report))
            return
        }
        heldTimeoutReports[hold.operationID] = report
        DispatchQueue.main.asyncAfter(deadline: hold.until) { [weak self] in
            self?.releaseHeldTimeoutReport(for: hold.operationID, replyDelay: nil)
        }
    }

    private func recordDisableFailure(
        _ failure: HelperCommandFailure?,
        heldForLateReply hold: (operationID: UInt64, until: DispatchTime)? = nil
    ) {
        guard HelperProblemReport.reportsDisableFailure(helperState: cachedDiagnosticState(), failure: failure) else {
            log.notice("Turn-off reached no helper and none is registered; not reporting it")
            recordBreadcrumb(.protectionDisableFailed)
            return
        }
        recordFailure(
            .protectionDisableFailed,
            problem: .protectionDisableFailed,
            failure: failure,
            heldForLateReply: hold
        )
    }

    private func reportDeclinedProtectionChange(enabling: Bool) {
        dispatchPrecondition(condition: .onQueue(.main))
        let problem: HelperProblem = enabling ? .protectionEnableFailed : .protectionDisableFailed
        emitTelemetry(.breadcrumb(enabling ? .protectionEnableFailed : .protectionDisableFailed))
        // Helpers before 4.4.4 decline when awdl0 doesn't exist.
        guard awdlInterfaceExists() else {
            log.notice("The helper declined because awdl0 does not exist; not reporting it")
            recordCommandFailure(.interfaceMissing)
            return
        }
        recordCommandFailure(.declined)
        let didReport = LockedValue(false)
        let report: @Sendable (HelperDeclineReason, Int) -> Void = { [weak self] reason, posixError in
            let claimed = didReport.withValue { reported in
                guard !reported else { return false }
                reported = true
                return true
            }
            guard claimed else { return }
            DispatchQueue.main.async {
                self?.recordFailure(
                    nil,
                    problem: problem,
                    failure: .declined,
                    declineReason: reason,
                    posixError: posixError
                )
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + declineReasonTimeout) {
            report(.unknown, 0)
        }
        guard let versionProxy = getHelperProxy(logsMissingConnection: false, onError: { _ in
            report(.unknown, 0)
        }) else {
            report(.unknown, 0)
            return
        }
        versionProxy.getVersion(reply: { [weak self] version in
            guard HelperDeclineReason.helperCanReport(version: version),
                  let reasonProxy = self?.getHelperProxy(logsMissingConnection: false, onError: { _ in
                      report(.unknown, 0)
                  }) else {
                report(.unknown, 0)
                return
            }
            reasonProxy.getLastCommandFailure(reply: { failure, posixError in
                report(HelperDeclineReason(helperCode: failure), posixError)
            })
        })
    }

    private func releaseHeldTimeoutReport(for operationID: UInt64, replyDelay: TimeInterval?) {
        guard let report = heldTimeoutReports.removeValue(forKey: operationID) else { return }
        emitTelemetry(.problem(report.withLateReply(HelperLateReply(replyDelay: replyDelay))))
    }

    func flushHeldTelemetry(_ deliver: (HelperTelemetrySignal) -> Void) {
        dispatchPrecondition(condition: .onQueue(.main))
        let held = heldTimeoutReports.sorted { $0.key < $1.key }.map(\.value)
        heldTimeoutReports = [:]
        held.forEach { deliver(.problem($0)) }
    }

    private func cachedDiagnosticState() -> HelperDiagnosticState {
        stateLock.lock()
        let observed = _lastObservedHelperStatus
        stateLock.unlock()
        return observed.map(diagnosticState) ?? .unknown
    }

    private func diagnosticState(_ status: SMAppService.Status) -> HelperDiagnosticState {
        switch status {
        case .enabled: return .enabled
        case .notRegistered: return .notRegistered
        case .requiresApproval: return .requiresApproval
        case .notFound: return .notFound
        @unknown default: return .unknown
        }
    }

    private func reportAutomatedError(_ message: String) {
        log.error("Reporting without an alert: \(message, privacy: .public)")
        let handler = automatedErrorHandler
        DispatchQueue.main.async { handler?(message) }
    }

    func adoptExternallyAppliedMonitoringState(_ active: Bool) {
        stateLock.lock()
        _protectionOperationGeneration &+= 1
        let operationID = _protectionOperationGeneration
        let remainsConfirmed = active && _isMonitoring && _confirmedMonitoring && _xpcConnection != nil
        _isMonitoring = active
        _confirmedMonitoring = remainsConfirmed
        _desiredProtectionEnabled = remainsConfirmed && _desiredProtectionEnabled
        stateLock.unlock()
        notifyStateChange()
        confirmAdoptedStateWithHelper(expectedActive: active, operationID: operationID)
    }

    private func confirmAdoptedStateWithHelper(expectedActive: Bool, operationID: UInt64) {
        guard helperIsEnabledNow else { return }
        if xpcConnection == nil {
            connectXPC()
        }
        guard let proxy = getHelperProxy() else { return }

        proxy.isAWDLEnabled(reply: { [weak self] awdlEnabled in
            guard let monitor = self else { return }
            DispatchQueue.main.async {
                monitor.helperResponded()
                let helperSaysActive = !awdlEnabled
                guard monitor.isCurrentProtectionOperation(operationID) else { return }
                if helperSaysActive != expectedActive {
                    log.warning("Externally reported protection state (\(expectedActive)) disagrees with the helper (\(helperSaysActive)); adopting the helper's state")
                }
                monitor.stateLock.lock()
                monitor._isMonitoring = helperSaysActive
                monitor._confirmedMonitoring = helperSaysActive
                monitor._desiredProtectionEnabled = helperSaysActive
                monitor.stateLock.unlock()
                PingWardenPreferences.shared.effectiveMonitoringEnabled = helperSaysActive
                PingWardenPreferences.shared.lastKnownState = helperSaysActive ? "down" : "up"
                monitor.notifyStateChange()
            }
        })
    }

    @discardableResult
    func addStateObserver(_ observer: @escaping @Sendable () -> Void) -> UUID {
        stateObservers.add(observer)
    }

    func removeStateObserver(_ token: UUID) {
        stateObservers.remove(token)
    }

    private func validateHelperBundle() -> HelperBundleValidator.ValidationFailure? {
        let failure = HelperBundleValidator.validate(
            appBundlePath: Bundle.main.bundlePath,
            helperPlistName: helperPlistName
        )
        if let failure {
            log.error("Helper bundle validation failed at: \(failure.path, privacy: .public)")
        } else {
            log.debug("Helper bundle validation passed")
        }
        return failure
    }

    private func reportBundleFailure(_ failure: HelperBundleValidator.ValidationFailure, presentsErrors: Bool) {
        if failure.isDamagedBundle {
            recordFailure(.setupFailed, problem: .helperBundleInvalid)
        } else {
            recordBreadcrumb(.setupFailed)
        }
        reportSetupFailureOnMain(failure.userMessage, title: failure.userTitle, presentsErrors: presentsErrors)
    }

    func registerHelper(
        presentsErrors: Bool = true,
        completion: (@Sendable (Bool) -> Void)? = nil
    ) {
        log.notice("registerHelper() called")
        recordBreadcrumb(.setupStarted)

        if let failure = validateHelperBundle() {
            reportBundleFailure(failure, presentsErrors: presentsErrors)
            completion?(false)
            return
        }

        let signpostID = signposter.makeSignpostID()
        let state = signposter.beginInterval("RegisterHelper", id: signpostID)

        let currentStatus = refreshHelperStatus()
        log.notice("Current status: \(self.statusDescription(currentStatus), privacy: .public)")

        switch currentStatus {
        case .enabled:
            log.notice("Helper already enabled")
            recordBreadcrumb(.setupSucceeded)
            signposter.endInterval("RegisterHelper", state)
            connectXPC()
            completion?(true)
            return

        case .requiresApproval:
            log.notice("Helper requires approval - opening System Settings")
            recordBreadcrumb(.setupAwaitingApproval)
            SMAppService.openSystemSettingsLoginItems()
            startPollingForRegistration(presentsErrors: presentsErrors, openedLoginItems: true, completion: completion)
            signposter.endInterval("RegisterHelper", state)
            return

        case .notRegistered, .notFound:
            log.notice("Registering helper with SMAppService...")
            do {
                try helperService.register()
                let submittedStatus = refreshHelperStatus()
                log.notice("Registration request submitted (status: \(self.statusDescription(submittedStatus), privacy: .public))")
                startPollingForRegistration(
                    presentsErrors: presentsErrors,
                    opensLoginItemsIfPending: true,
                    completion: completion
                )
                signposter.endInterval("RegisterHelper", state)
            } catch let error as NSError {
                let failureStatus = refreshHelperStatus()
                log.error("Registration failed: \(error.localizedDescription, privacy: .public) (domain: \(error.domain, privacy: .public), code: \(error.code), status: \(self.statusDescription(failureStatus), privacy: .public))")
                signposter.endInterval("RegisterHelper", state)

                if failureStatus == .enabled {
                    log.notice("Helper is enabled after the registration request")
                    recordBreadcrumb(.setupSucceeded)
                    connectXPC()
                    completion?(true)
                } else if failureStatus == .requiresApproval || Self.isPendingApprovalError(error) {
                    log.notice("Registration is waiting for approval")
                    recordBreadcrumb(.setupAwaitingApproval)
                    startPollingForRegistration(
                        presentsErrors: presentsErrors,
                        opensLoginItemsIfPending: true,
                        failureDetail: error.localizedDescription,
                        retriesRefusedRegistration: failureStatus != .requiresApproval,
                        completion: completion
                    )
                } else {
                    recordFailure(.setupFailed, problem: .registrationFailed, error: error)
                    reportSetupFailureOnMain(
                        "Ping Warden could not register its helper. Try again. \(error.localizedDescription)",
                        title: "Helper Setup Failed",
                        presentsErrors: presentsErrors
                    )
                    completion?(false)
                }
            }

        @unknown default:
            log.error("Unknown helper status: \(String(describing: currentStatus))")
            signposter.endInterval("RegisterHelper", state)
            completion?(false)
        }
    }

    static func isPendingApprovalError(_ error: NSError) -> Bool {
        // The SMAppServiceErrorDomain constant requires macOS 15; its value is used directly so macOS 13 and 14 match too.
        (error.domain == "SMAppServiceErrorDomain" || error.domain == NSPOSIXErrorDomain)
            && error.code == Int(EPERM)
    }

    func confirmHelperResponds(
        attempts: Int = 3,
        completion: @escaping @Sendable (Bool) -> Void
    ) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.confirmHelperResponds(attempts: attempts, completion: completion)
            }
            return
        }
        guard helperIsEnabledNow else {
            completion(false)
            return
        }
        let retryIfSilent: @Sendable (Bool) -> Void = { [weak self] responded in
            let monitor = self
            DispatchQueue.main.async {
                guard let monitor, !responded, attempts > 1 else {
                    completion(responded)
                    return
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + monitor.helperRetryDelay) {
                    monitor.confirmHelperResponds(attempts: attempts - 1, completion: completion)
                }
            }
        }
        if xpcConnection == nil {
            connectXPC(onValidated: retryIfSilent)
        } else {
            validateXPCConnection(completion: retryIfSilent)
        }
    }

    func repairHelperRegistration(
        presentsErrors: Bool = true,
        completion: @escaping @Sendable (Bool) -> Void
    ) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.repairHelperRegistration(presentsErrors: presentsErrors, completion: completion)
            }
            return
        }
        guard beginRepair(joining: completion) else { return }
        runHelperProbe { [weak self] outcome in
            guard let self else { return }
            if outcome == .responding {
                self.finishRepair(true)
            } else {
                self.runReregistration(presentsErrors: presentsErrors)
            }
        }
    }

    func probeHelper(completion: @escaping @Sendable (HelperProbeOutcome) -> Void) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.probeHelper(completion: completion)
            }
            return
        }
        let joined: @Sendable (Bool) -> Void = { repaired in
            completion(repaired ? .responding : .silent)
        }
        if !repairCompletions.isEmpty {
            log.info("Joining the helper repair already in progress for a probe")
            repairCompletions.append(joined)
            return
        }
        guard beginRepair(joining: { _ in }) else { return }
        runHelperProbe { [weak self] outcome in
            self?.finishRepair(
                outcome == .responding,
                sendsProblem: false,
                unrepairedBreadcrumb: .repairNeedsApproval
            )
            completion(outcome)
        }
    }

    func reregisterHelper(
        presentsErrors: Bool = true,
        completion: @escaping @Sendable (Bool) -> Void
    ) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.reregisterHelper(presentsErrors: presentsErrors, completion: completion)
            }
            return
        }
        guard beginRepair(joining: completion) else { return }
        runReregistration(presentsErrors: presentsErrors)
    }

    private func beginRepair(joining completion: @escaping @Sendable (Bool) -> Void) -> Bool {
        dispatchPrecondition(condition: .onQueue(.main))
        repairCompletions.append(completion)
        guard repairCompletions.count == 1 else {
            log.info("Joining the helper repair already in progress")
            return false
        }
        stateLock.lock()
        _isRepairingHelper = true
        _isRegisteringHelper = true
        stateLock.unlock()
        lastSetupFailureMessage = nil
        recordBreadcrumb(.repairStarted)
        notifyStateChange()
        return true
    }

    private func runHelperProbe(completion: @escaping @Sendable (HelperProbeOutcome) -> Void) {
        guard helperIsEnabledNow else {
            completion(.notEnabled)
            return
        }
        confirmHelperResponds { responds in
            DispatchQueue.main.async {
                completion(responds ? .responding : .silent)
            }
        }
    }

    private func runReregistration(presentsErrors: Bool) {
        let finish: @Sendable (Bool) -> Void = { [weak self] repaired in
            let monitor = self
            DispatchQueue.main.async {
                monitor?.finishRepair(repaired)
            }
        }
        let finishAfterReportedFailure: @Sendable () -> Void = { [weak self] in
            let monitor = self
            DispatchQueue.main.async {
                monitor?.finishRepair(false, sendsProblem: false)
            }
        }
        let registerThenConfirm: @Sendable () -> Void = { [weak self] in
            guard let self else {
                finish(false)
                return
            }
            self.registerHelper(presentsErrors: presentsErrors) { registered in
                DispatchQueue.main.async {
                    guard registered else {
                        finishAfterReportedFailure()
                        return
                    }
                    self.confirmHelperResponds(
                        attempts: self.freshRegistrationConfirmAttempts,
                        completion: finish
                    )
                }
            }
        }

        guard helperIsEnabledNow else {
            registerThenConfirm()
            return
        }

        if let failure = validateHelperBundle() {
            reportBundleFailure(failure, presentsErrors: presentsErrors)
            finishAfterReportedFailure()
            return
        }
        log.warning("Helper is registered but not answering; rebuilding its registration")
        let plistName = helperPlistName
        Task { @MainActor in
            do {
                try await SMAppService.daemon(plistName: plistName).unregister()
                self.refreshHelperStatus()
                log.notice("Stale helper registration removed")
            } catch {
                log.error("Helper unregister during repair failed: \(error.localizedDescription)")
            }
            registerThenConfirm()
        }
    }

    private func finishRepair(
        _ repaired: Bool,
        sendsProblem: Bool = true,
        unrepairedBreadcrumb: StateBreadcrumb = .repairFailed
    ) {
        dispatchPrecondition(condition: .onQueue(.main))
        let completions = repairCompletions
        repairCompletions = []
        stateLock.lock()
        _isRepairingHelper = false
        _isRegisteringHelper = false
        let reconnectWasDeferred = _reconnectDeferredForRepair
        _reconnectDeferredForRepair = false
        if repaired {
            _xpcRetryCount = 0
        }
        let stillRequested = _isMonitoring
        let hasConnection = _xpcConnection != nil
        let connectionFailure = _lastConnectionFailure
        stateLock.unlock()

        if repaired {
            recordBreadcrumb(.repairSucceeded)
        } else if !sendsProblem {
            recordBreadcrumb(unrepairedBreadcrumb)
        } else {
            recordFailure(.repairFailed, problem: .repairFailed, failure: connectionFailure)
        }

        if reconnectWasDeferred, stillRequested, !hasConnection {
            if repaired {
                connectXPC()
            } else {
                log.error("Helper repair failed while protection was requested; giving up the reconnect")
                stateLock.lock()
                _isMonitoring = false
                _confirmedMonitoring = false
                _desiredProtectionEnabled = false
                stateLock.unlock()
                PingWardenPreferences.shared.effectiveMonitoringEnabled = false
            }
        }
        notifyStateChange()
        completions.forEach { $0(repaired) }
    }

    func awdlInterfaceIsUp() async -> Bool? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: HelperRecovery.interfaceIsUp(flagsLine: self.getAWDLInterfaceStatus()))
            }
        }
    }

    func startMonitoring(
        persistUserPreference: Bool = true,
        completion: (@Sendable (Bool) -> Void)? = nil
    ) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.startMonitoring(persistUserPreference: persistUserPreference, completion: completion)
            }
            return
        }
        if let pendingEnable, isCurrentProtectionOperation(pendingEnable.operationID) {
            log.info("Joining the enable-protection command already in flight")
            pendingEnable.join(persistUserPreference: persistUserPreference, completion: completion)
            return
        }
        recordBreadcrumb(.protectionEnableRequested)
        let operationID = beginProtectionOperation(enabled: true)
        startMonitoring(
            operationID: operationID,
            persistUserPreference: persistUserPreference,
            completion: completion
        )
    }

    private func startMonitoring(
        operationID: UInt64,
        persistUserPreference: Bool,
        completion: (@Sendable (Bool) -> Void)?
    ) {
        guard isCurrentProtectionOperation(operationID), LicenseManager.launchGateAllowsProtection else {
            abandonEnable(operationID)
            completion?(false)
            return
        }
        log.info("┌─────────────────────────────────────────────────────┐")
        log.info("│ startMonitoring() called                            │")
        log.info("└─────────────────────────────────────────────────────┘")

        guard helperIsEnabledNow else {
            log.info("Helper not registered - starting registration flow")
            guard !isRegisteringHelper, !isRepairingHelper else {
                log.debug("Already registering helper, skipping")
                abandonEnable(operationID)
                completion?(false)
                return
            }

            stateLock.lock()
            _registrationAttempts += 1
            let attempts = _registrationAttempts
            stateLock.unlock()

            if attempts > maxRegistrationAttempts {
                log.error("Max registration attempts (\(self.maxRegistrationAttempts)) exceeded, giving up")
                lastSetupFailureMessage = "Ping Warden could not register its helper after several attempts. Open Settings → Advanced and click Repair, or check \(SystemSettingsCopy.loginItemsPath)."
                abandonEnable(operationID)
                completion?(false)
                return
            }

            isRegisteringHelper = true
            registerHelper(presentsErrors: false) { [weak self] success in
                guard let self else { return }
                self.isRegisteringHelper = false
                guard self.isCurrentProtectionOperation(operationID) else {
                    completion?(false)
                    return
                }
                if success && self.helperIsEnabledNow {
                    self.stateLock.lock()
                    self._registrationAttempts = 0
                    self.stateLock.unlock()
                    self.startMonitoring(
                        operationID: operationID,
                        persistUserPreference: persistUserPreference,
                        completion: completion
                    )
                } else {
                    self.abandonEnable(operationID)
                    completion?(false)
                }
            }
            return
        }

        if xpcConnection == nil {
            connectXPC()
        }

        recordCommandFailure(nil)
        let request = EnableRequest(
            operationID: operationID,
            persistUserPreference: persistUserPreference,
            completion: completion
        )
        let didComplete = LockedValue(false)
        let claimCompletion: @Sendable () -> Bool = {
            didComplete.withValue { completed in
                guard !completed else { return false }
                completed = true
                return true
            }
        }
        // Fixed from the send, so a late main thread cannot stretch the wait.
        let lateReplyWaitEnds = DispatchTime.now() + enableCommandTimeout + lateReplyGrace
        let failUnanswered: @Sendable () -> Void = { [weak self] in
            guard claimCompletion() else { return }
            guard let self else {
                request.finish(false)
                return
            }
            if self.pendingEnable === request {
                self.pendingEnable = nil
            }
            guard self.isCurrentProtectionOperation(operationID) else {
                if self.wasEndedByConnectionDrop(operationID) {
                    log.error("The helper connection failed before it confirmed enabling Ping Protection")
                    self.recordCommandTimeout()
                    self.recordFailure(.protectionEnableFailed, problem: .protectionEnableFailed, failure: self.lastCommandFailure)
                }
                self.notifyStateChange()
                request.finish(false)
                return
            }
            log.error("The helper did not confirm enabling Ping Protection")
            self.recordCommandTimeout()
            let failure = self.lastCommandFailure
            self.recordFailure(
                .protectionEnableFailed,
                problem: .protectionEnableFailed,
                failure: failure,
                heldForLateReply: (operationID, lateReplyWaitEnds)
            )
            // XPC preserves message order.
            self.stopMonitoring(persistUserPreference: false, compensating: true, completion: nil)
            self.recordCommandFailure(failure)
            PingWardenPreferences.shared.effectiveMonitoringEnabled = false
            self.notifyStateChange()
            request.finish(false)
        }

        guard let proxy = getHelperProxy(onError: { [weak self] error in
            self?.recordCommandFailure(.rejected(code: (error as NSError).code))
            DispatchQueue.main.async { failUnanswered() }
        }) else {
            log.error("Failed to get helper proxy")
            recordCommandFailure(.noConnection)
            recordFailure(.protectionEnableFailed, problem: .protectionEnableFailed, failure: .noConnection)
            abandonEnable(operationID)
            PingWardenPreferences.shared.effectiveMonitoringEnabled = false
            notifyStateChange()
            request.finish(false)
            return
        }

        log.info("Sending setAWDLEnabled(false) via XPC...")
        pendingEnable = request
        notifyStateChange()

        DispatchQueue.main.asyncAfter(deadline: .now() + enableCommandTimeout) {
            failUnanswered()
        }

        let sentAt = ProcessInfo.processInfo.systemUptime
        proxy.setAWDLEnabled(false, reply: { [weak self] success in
            // Timed here, before the main-queue hop.
            let replyDelay = ProcessInfo.processInfo.systemUptime - sentAt
            guard let monitor = self else { return }
            DispatchQueue.main.async {
                monitor.helperResponded()
                guard claimCompletion() else {
                    monitor.releaseHeldTimeoutReport(for: operationID, replyDelay: replyDelay)
                    return
                }
                if monitor.pendingEnable === request {
                    monitor.pendingEnable = nil
                }
                guard monitor.isCurrentProtectionOperation(operationID) else {
                    log.info("Ignoring stale enable-protection reply")
                    monitor.notifyStateChange()
                    request.finish(false)
                    return
                }
                if success {
                    monitor.recordCommandFailure(nil)
                    monitor.isMonitoring = true
                    if request.persistUserPreference {
                        PingWardenPreferences.shared.isMonitoringEnabled = true
                    }
                    PingWardenPreferences.shared.effectiveMonitoringEnabled = true
                    PingWardenPreferences.shared.lastKnownState = "down"
                    monitor.notifyStateChange()
                    log.info("✅ AWDL monitoring started")
                    monitor.recordBreadcrumb(.protectionEnabled)
                    request.finish(true)
                } else {
                    log.error("❌ Failed to disable AWDL")
                    monitor.reportDeclinedProtectionChange(enabling: true)
                    monitor.abandonEnable(operationID)
                    PingWardenPreferences.shared.effectiveMonitoringEnabled = false
                    monitor.notifyStateChange()
                    request.finish(false)
                }
            }
        })
    }

    private func abandonEnable(_ operationID: UInt64) {
        stateLock.lock()
        if operationID == _protectionOperationGeneration, !_isMonitoring {
            _desiredProtectionEnabled = false
        }
        stateLock.unlock()
    }

    func stopMonitoring(
        persistUserPreference: Bool = true,
        completion: (@Sendable (Bool) -> Void)? = nil
    ) {
        stopMonitoring(
            persistUserPreference: persistUserPreference,
            compensating: false,
            completion: completion
        )
    }

    private func stopMonitoring(
        persistUserPreference: Bool,
        compensating: Bool,
        completion: (@Sendable (Bool) -> Void)?
    ) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.stopMonitoring(
                    persistUserPreference: persistUserPreference,
                    compensating: compensating,
                    completion: completion
                )
            }
            return
        }
        let operationID = beginProtectionOperation(enabled: false)
        if !compensating {
            recordBreadcrumb(.protectionDisableRequested)
        }
        log.info("┌─────────────────────────────────────────────────────┐")
        log.info("│ stopMonitoring() called                             │")
        log.info("└─────────────────────────────────────────────────────┘")

        if xpcConnection == nil {
            connectXPC()
        }

        recordCommandFailure(nil)
        let didComplete = LockedValue(false)
        let claimCompletion: @Sendable () -> Bool = { [weak self] in
            let claimed = didComplete.withValue { completed in
                guard !completed else { return false }
                completed = true
                return true
            }
            if claimed, !compensating {
                self?.pendingStopCount -= 1
            }
            return claimed
        }
        let lateReplyWaitEnds = DispatchTime.now() + disableCommandTimeout + lateReplyGrace
        let failUnanswered: @Sendable () -> Void = { [weak self] in
            guard claimCompletion() else { return }
            guard let self else {
                completion?(false)
                return
            }
            guard self.isCurrentProtectionOperation(operationID) else {
                if !compensating, self.wasEndedByConnectionDrop(operationID) {
                    self.recordCommandTimeout()
                    self.recordDisableFailure(self.lastCommandFailure)
                }
                self.notifyStateChange()
                completion?(false)
                return
            }
            log.error("The helper did not confirm disabling Ping Protection")
            self.recordCommandTimeout()
            if !compensating {
                self.recordDisableFailure(
                    self.lastCommandFailure,
                    heldForLateReply: (operationID, lateReplyWaitEnds)
                )
            }
            PingWardenPreferences.shared.lastKnownState = "unknown"
            self.notifyStateChange()
            completion?(false)
        }

        guard let proxy = getHelperProxy(onError: { [weak self] error in
            self?.recordCommandFailure(.rejected(code: (error as NSError).code))
            DispatchQueue.main.async { failUnanswered() }
        }) else {
            log.warning("No helper proxy - cannot confirm Ping Protection stopped")
            recordCommandFailure(.noConnection)
            if !compensating {
                recordDisableFailure(.noConnection)
            }
            PingWardenPreferences.shared.lastKnownState = "unknown"
            notifyStateChange()
            completion?(false)
            return
        }

        log.info("Sending setAWDLEnabled(true) via XPC...")
        if !compensating {
            pendingStopCount += 1
            notifyStateChange()
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + disableCommandTimeout) {
            failUnanswered()
        }

        let sentAt = ProcessInfo.processInfo.systemUptime
        proxy.setAWDLEnabled(true, reply: { [weak self] success in
            let replyDelay = ProcessInfo.processInfo.systemUptime - sentAt
            guard let monitor = self else { return }
            DispatchQueue.main.async {
                monitor.helperResponded()
                monitor.releaseHeldTimeoutReport(for: operationID, replyDelay: replyDelay)
                guard monitor.isCurrentProtectionOperation(operationID) else {
                    log.info("Ignoring stale disable-protection reply")
                    if claimCompletion() {
                        monitor.notifyStateChange()
                        completion?(false)
                    }
                    return
                }
                let reportCompletion = claimCompletion()
                if success {
                    monitor.recordCommandFailure(nil)
                    monitor.isMonitoring = false
                    if persistUserPreference {
                        PingWardenPreferences.shared.isMonitoringEnabled = false
                    }
                    PingWardenPreferences.shared.effectiveMonitoringEnabled = false
                    PingWardenPreferences.shared.lastKnownState = "up"
                    monitor.notifyStateChange()
                    log.info("✅ AWDL monitoring stopped - AirDrop/Handoff available")
                    monitor.recordBreadcrumb(.protectionDisabled)
                } else {
                    log.error("❌ Failed to enable AWDL")
                    if compensating {
                        monitor.recordCommandFailure(.declined)
                    } else {
                        monitor.reportDeclinedProtectionChange(enabling: false)
                    }
                    PingWardenPreferences.shared.lastKnownState = "unknown"
                    monitor.notifyStateChange()
                }
                guard reportCompletion else { return }
                completion?(success)
            }
        })
    }

    func setProtectionEnabled(
        _ enabled: Bool,
        persistUserPreference: Bool = true
    ) async -> Bool {
        await withCheckedContinuation { continuation in
            if enabled {
                startMonitoring(persistUserPreference: persistUserPreference) { success in
                    continuation.resume(returning: success)
                }
            } else {
                stopMonitoring(persistUserPreference: persistUserPreference) { success in
                    continuation.resume(returning: success)
                }
            }
        }
    }

    // Call from a background thread: uses synchronous semaphore waits.
    func performHealthCheck() -> (isHealthy: Bool, message: String) {
        assert(!Thread.isMainThread, "performHealthCheck must not be called on the main thread")
        log.info("Performing health check...")

        guard helperIsEnabledNow else {
            log.info("Health check: Helper not registered")
            return (false, "The helper is not set up.")
        }

        if xpcConnection == nil {
            connectXPC()
        }

        let helperStatus = LockedValue("Unknown")
        let helperVersion = LockedValue("Unknown")
        let rejection = LockedValue<HelperCommandFailure?>(nil)
        var statusAnswered = false
        var versionAnswered = false
        let statusSemaphore = DispatchSemaphore(value: 0)
        let versionSemaphore = DispatchSemaphore(value: 0)

        let statusProxy = getHelperProxy(onError: { error in
            rejection.withValue { $0 = .rejected(code: (error as NSError).code) }
            statusSemaphore.signal()
        })
        guard let statusProxy else {
            log.info("Health check: Cannot connect to helper")
            return (false, "No connection to the helper could be made.")
        }
        statusProxy.getAWDLStatus(reply: { status in
            helperStatus.withValue { $0 = status }
            statusSemaphore.signal()
        })
        if statusSemaphore.wait(timeout: .now() + helperReplyTimeout) == .timedOut {
            log.warning("Health check: getAWDLStatus timed out")
        } else if rejection.withValue({ $0 }) == nil {
            statusAnswered = true
        }

        if rejection.withValue({ $0 }) == nil, let versionProxy = getHelperProxy(onError: { error in
            rejection.withValue { $0 = .rejected(code: (error as NSError).code) }
            versionSemaphore.signal()
        }) {
            versionProxy.getVersion(reply: { version in
                helperVersion.withValue { $0 = version }
                versionSemaphore.signal()
            })
            if versionSemaphore.wait(timeout: .now() + helperReplyTimeout) == .timedOut {
                log.warning("Health check: getVersion timed out")
            } else if rejection.withValue({ $0 }) == nil {
                versionAnswered = true
            }
        }

        if !statusAnswered && !versionAnswered {
            let failure = rejection.withValue { $0 } ?? .timedOut
            recordConnectionFailure(failure)
            recordFailure(nil, problem: .helperUnresponsive, failure: failure)
            return (false, "The helper did not respond: \(failure.diagnosticDescription).")
        }
        helperResponded()

        let awdlStatus = getAWDLInterfaceStatus()
        log.debug("AWDL interface status: \(awdlStatus)")

        let verdict = HelperRecovery.interfaceHealth(
            protectionRequested: isMonitoring,
            interfaceUp: HelperRecovery.interfaceIsUp(flagsLine: awdlStatus)
        )
        guard verdict.isHealthy else {
            log.warning("Health check: AWDL is UP despite monitoring being active")
            return (false, verdict.summary)
        }

        let finalHelperVersion = helperVersion.withValue { $0 }
        let message = "The helper answered (version \(finalHelperVersion)). \(verdict.summary)"
        log.info("Health check: \(message)")
        return (true, message)
    }
    
    func getInterventionCount(completion: @escaping @Sendable (Int?) -> Void) {
        // A failed connection never delivers the reply, so the XPC error handler must complete the request too.
        let finished = LockedValue(false)
        let finish: @Sendable (Int?) -> Void = { count in
            let first = finished.withValue { done -> Bool in
                defer { done = true }
                return !done
            }
            guard first else { return }
            DispatchQueue.main.async {
                completion(count)
            }
        }
        guard let proxy = getHelperProxy(logsMissingConnection: false, onError: { _ in finish(nil) }) else {
            log.debug("Cannot get intervention count: No helper proxy")
            completion(nil)
            return
        }

        proxy.getAWDLInterventionCount(reply: { count in
            finish(Int(count))
        })
    }

    func currentAWDLInterfaceStatus() -> String {
        getAWDLInterfaceStatus()
    }
    
    func resetInterventionCount(completion: @escaping @Sendable (Bool) -> Void = { _ in }) {
        // A failed connection never delivers the reply, so the XPC error handler must complete the request too.
        let finished = LockedValue(false)
        let finish: @Sendable (Bool) -> Void = { success in
            let first = finished.withValue { done -> Bool in
                defer { done = true }
                return !done
            }
            guard first else { return }
            DispatchQueue.main.async {
                if success {
                    log.info("Intervention counter reset successfully")
                }
                completion(success)
            }
        }
        guard let proxy = getHelperProxy(onError: { _ in finish(false) }) else {
            log.warning("Cannot reset intervention count: No helper proxy")
            completion(false)
            return
        }

        proxy.resetAWDLInterventionCount(reply: { success in
            finish(success)
        })
    }

    // MARK: - XPC Connection Management

    private func beginProtectionOperation(enabled: Bool) -> UInt64 {
        stateLock.lock()
        defer { stateLock.unlock() }
        _protectionOperationGeneration &+= 1
        _desiredProtectionEnabled = enabled
        return _protectionOperationGeneration
    }

    private func isCurrentProtectionOperation(_ operationID: UInt64) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return operationID == _protectionOperationGeneration
    }

    private func wasEndedByConnectionDrop(_ operationID: UInt64) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let drop = _operationEndedByConnectionDrop else { return false }
        return drop.ended == operationID && drop.next == _protectionOperationGeneration
    }

    @discardableResult
    private func incrementXPCRetryCount() -> Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        _xpcRetryCount += 1
        return _xpcRetryCount
    }

    private func connectXPC(onValidated: (@Sendable (Bool) -> Void)? = nil) {
        log.debug("Connecting to XPC service: \(self.xpcServiceName)")

        // The daemon runs as root, so .privileged is required.
        let connection = NSXPCConnection(machServiceName: xpcServiceName, options: .privileged)
        connection.remoteObjectInterface = NSXPCInterface(with: PingWardenHelperProtocol.self)
        let connectionID = ObjectIdentifier(connection)

        connection.interruptionHandler = { [weak self] in
            log.warning("XPC connection interrupted")
            let monitor = self
            DispatchQueue.main.async {
                monitor?.handleXPCInterruption(for: connectionID)
            }
        }

        connection.invalidationHandler = { [weak self] in
            log.warning("XPC connection invalidated")
            let monitor = self
            DispatchQueue.main.async {
                monitor?.handleXPCInvalidation(for: connectionID)
            }
        }

        connection.activate()

        stateLock.lock()
        let previousConnection = _xpcConnection
        _xpcConnection = connection
        _confirmedMonitoring = false
        stateLock.unlock()

        previousConnection?.invalidate()

        log.info("XPC connection activated")

        validateXPCConnection { [weak self] isValid in
            let monitor = self
            DispatchQueue.main.async {
                defer { onValidated?(isValid) }
                guard let monitor,
                      monitor.xpcConnection.map(ObjectIdentifier.init) == connectionID else { return }
                guard isValid else {
                    if monitor.isMonitoringRequested {
                        log.warning("Helper did not answer on a connection that carries a protection request")
                        monitor.handleXPCInvalidation(for: connectionID)
                    }
                    return
                }
                monitor.xpcRetryCount = 0
                monitor.reassertMonitoringStateIfNeeded()
            }
        }
    }

    private func validateXPCConnection(completion: (@Sendable (Bool) -> Void)? = nil) {
        let didComplete = LockedValue(false)

        let finish: @Sendable (Bool) -> Bool = { isValid in
            let shouldFinish = didComplete.withValue { value in
                guard !value else { return false }
                value = true
                return true
            }
            guard shouldFinish else { return false }
            completion?(isValid)
            return true
        }

        guard let proxy = getHelperProxy(onError: { [weak self] error in
            let failure = HelperCommandFailure.rejected(code: (error as NSError).code)
            self?.recordConnectionFailure(failure)
            if finish(false) {
                log.warning("XPC validation: \(failure.diagnosticDescription, privacy: .public)")
            }
        }) else {
            log.warning("XPC validation: No proxy available")
            recordConnectionFailure(.noConnection)
            completion?(false)
            return
        }

        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + helperReplyTimeout) { [weak self] in
            if finish(false) {
                self?.recordConnectionFailure(.timedOut)
                log.warning("XPC validation: The helper did not answer before the timeout")
            }
        }

        proxy.getVersion(reply: { [weak self] version in
            if version.isEmpty {
                log.warning("XPC validation: Invalid response from helper")
                _ = finish(false)
            } else {
                log.debug("XPC validation: Connection verified successfully")
                self?.recordConnectionFailure(nil)
                self?.helperResponded()
                _ = finish(true)
            }
        })
    }

    var lastConnectionFailure: HelperCommandFailure? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _lastConnectionFailure
    }

    private func recordConnectionFailure(_ failure: HelperCommandFailure?) {
        stateLock.lock()
        _lastConnectionFailure = failure
        stateLock.unlock()
    }

    private func reassertMonitoringStateIfNeeded() {
        // Runs on the same main queue as start/stop.
        dispatchPrecondition(condition: .onQueue(.main))
        guard !defersProtectionReassertion else { return }
        let (shouldReassert, operationID) = withProtectionOperationState()
        guard shouldReassert, LicenseManager.launchGateAllowsProtection else {
            return
        }

        guard let proxy = getHelperProxy() else {
            log.warning("Skipping reassert: helper proxy unavailable")
            return
        }

        log.info("Reasserting AWDL blocking state after XPC reconnect")
        proxy.setAWDLEnabled(false, reply: { [weak self] success in
            guard let monitor = self else { return }
            DispatchQueue.main.async {
                monitor.helperResponded()
                guard monitor.isCurrentProtectionOperation(operationID), monitor.isMonitoring else {
                    log.info("Skipping reassert completion: monitoring was stopped meanwhile")
                    return
                }
                if success {
                    monitor.stateLock.lock()
                    monitor._confirmedMonitoring = true
                    monitor.stateLock.unlock()
                    PingWardenPreferences.shared.effectiveMonitoringEnabled = true
                    PingWardenPreferences.shared.lastKnownState = "down"
                    monitor.notifyStateChange()
                } else {
                    log.error("Failed to reassert AWDL blocking state after reconnect")
                    let interfaceMissing = !monitor.awdlInterfaceExists()
                    if !interfaceMissing {
                        monitor.recordFailure(nil, problem: .protectionReassertFailed, failure: .declined)
                    }
                    monitor.stateLock.lock()
                    monitor._isMonitoring = false
                    monitor._confirmedMonitoring = false
                    monitor._desiredProtectionEnabled = false
                    monitor.stateLock.unlock()
                    PingWardenPreferences.shared.effectiveMonitoringEnabled = false
                    PingWardenPreferences.shared.lastKnownState = "unknown"
                    monitor.notifyStateChange()
                    monitor.reportAutomatedError(interfaceMissing
                        ? ProtectionFailureCopy.message(for: .turnOn, failure: .interfaceMissing)
                        : ProtectionFailureCopy.restoreAfterReconnectFailed)
                }
            }
        })
    }

    private func withProtectionOperationState() -> (Bool, UInt64) {
        stateLock.lock()
        defer { stateLock.unlock() }
        return (_isMonitoring && _desiredProtectionEnabled, _protectionOperationGeneration)
    }

    private func handleXPCInterruption(for connectionID: ObjectIdentifier) {
        handleXPCInvalidation(for: connectionID)
    }

    private func handleXPCInvalidation(for invalidatedConnectionID: ObjectIdentifier? = nil) {
        stateLock.lock()
        // A single helper drop fires both the invalidationHandler and any in-flight proxy error handler.
        if invalidatedConnectionID != nil, _xpcConnection == nil {
            stateLock.unlock()
            log.debug("Ignoring duplicate XPC invalidation; connection already torn down")
            return
        }
        if let invalidatedConnectionID,
           let currentConnection = _xpcConnection,
           ObjectIdentifier(currentConnection) != invalidatedConnectionID {
            stateLock.unlock()
            log.debug("Ignoring stale XPC invalidation from a replaced connection")
            return
        }

        if _isHandlingInvalidation {
            stateLock.unlock()
            log.debug("Already handling XPC invalidation, skipping")
            return
        }
        _isHandlingInvalidation = true
        let abandonedConnection = _xpcConnection
        _xpcConnection = nil
        _confirmedMonitoring = false
        let endedOperationID = _protectionOperationGeneration
        _protectionOperationGeneration &+= 1
        let reconnectOperationID = _protectionOperationGeneration
        _operationEndedByConnectionDrop = (endedOperationID, reconnectOperationID)
        let wasMonitoring = _isMonitoring
        stateLock.unlock()

        // Reached from a proxy error handler, the connection is still live and leaks unless invalidated.
        abandonedConnection?.invalidate()

        if wasMonitoring {
            recordBreadcrumb(.helperConnectionInterrupted)
            PingWardenPreferences.shared.effectiveMonitoringEnabled = false
            notifyStateChange()
        }

        defer {
            stateLock.lock()
            _isHandlingInvalidation = false
            stateLock.unlock()
        }

        if wasMonitoring, isRepairingHelper {
            log.info("Deferring XPC reconnect until the helper repair finishes")
            stateLock.lock()
            _reconnectDeferredForRepair = true
            stateLock.unlock()
        } else if wasMonitoring {
            let currentRetry = incrementXPCRetryCount()
            if currentRetry <= maxXPCRetries {
                let delay = XPCReconnectPolicy.delayForAttempt(currentRetry)
                log.info("Attempting XPC reconnect in \(delay)s (attempt \(currentRetry)/\(self.maxXPCRetries))")
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self,
                          self.isCurrentProtectionOperation(reconnectOperationID),
                          self.isMonitoringRequested,
                          self.xpcConnection == nil else { return }
                    self.connectXPC()
                }
            } else {
                log.error("Max XPC retry attempts exceeded")
                stateLock.lock()
                let connectionFailure = _lastConnectionFailure
                stateLock.unlock()
                let needsApproval = refreshHelperStatus() == .requiresApproval
                if needsApproval {
                    recordBreadcrumb(.helperConnectionLost)
                } else {
                    recordFailure(.helperConnectionLost, problem: .helperConnectionLost, failure: connectionFailure)
                }
                stateLock.lock()
                _isMonitoring = false
                _desiredProtectionEnabled = false
                stateLock.unlock()
                PingWardenPreferences.shared.effectiveMonitoringEnabled = false
                notifyStateChange()
                reportAutomatedError(
                    needsApproval ? ProtectionFailureCopy.setupIncomplete : ProtectionFailureCopy.lostHelperConnection
                )
            }
        } else {
            PingWardenPreferences.shared.effectiveMonitoringEnabled = false
            notifyStateChange()
        }
    }

    private func getHelperProxy(
        logsMissingConnection: Bool = true,
        onError: (@Sendable (Error) -> Void)? = nil
    ) -> PingWardenHelperProtocol? {
        stateLock.lock()
        let currentConnection = _xpcConnection
        stateLock.unlock()

        guard let xpc = currentConnection else {
            if logsMissingConnection {
                log.warning("No XPC connection available")
            }
            return nil
        }

        let xpcID = ObjectIdentifier(xpc)
        return xpc.remoteObjectProxyWithErrorHandler { [weak self] error in
            log.error("XPC proxy error: \(error.localizedDescription)")
            onError?(error)
            let monitor = self
            DispatchQueue.main.async {
                monitor?.handleXPCInvalidation(for: xpcID)
            }
        } as? PingWardenHelperProtocol
    }

    // MARK: - Registration Polling

    private func startPollingForRegistration(
        presentsErrors: Bool,
        opensLoginItemsIfPending: Bool = false,
        failureDetail: String? = nil,
        retriesRefusedRegistration: Bool = false,
        openedLoginItems: Bool = false,
        completion: (@Sendable (Bool) -> Void)?
    ) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.startPollingForRegistration(
                    presentsErrors: presentsErrors,
                    opensLoginItemsIfPending: opensLoginItemsIfPending,
                    failureDetail: failureDetail,
                    retriesRefusedRegistration: retriesRefusedRegistration,
                    openedLoginItems: openedLoginItems,
                    completion: completion
                )
            }
            return
        }

        log.notice("Starting registration polling (timeout: \(self.registrationTimeoutSeconds)s, Login Items handoff: \(opensLoginItemsIfPending, privacy: .public))")

        finishRegistrationPolling(success: false, reason: "superseded by a new registration poll")
        pendingRegistrationCompletion = completion
        pendingRegistrationPresentsErrors = presentsErrors
        registrationPollStartedAt = ProcessInfo.processInfo.systemUptime
        registrationNotRegisteredSince = nil
        registrationLastPolledStatus = nil
        registrationOpensLoginItemsIfPending = opensLoginItemsIfPending
        registrationOpenedLoginItems = openedLoginItems
        registrationFailureDetail = failureDetail
        registrationRetriesRemaining = retriesRefusedRegistration ? refusedRegistrationRetries : 0
        registrationLastRetryAt = nil

        registrationTimeoutTimer = Timer.scheduledTimer(withTimeInterval: registrationTimeoutSeconds, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            log.warning("Registration polling timed out after \(self.registrationTimeoutSeconds)s")
            self.recordFailure(.setupFailed, problem: .registrationApprovalTimedOut)
            self.reportSetupFailure(
                "Ping Warden did not get approval in time. \(SystemSettingsCopy.turnOnInstruction), then try again.",
                title: "Helper Approval Timed Out",
                presentsErrors: self.pendingRegistrationPresentsErrors
            )
            self.finishRegistrationPolling(success: false, reason: "timed out")
        }

        registrationTimer = Timer.scheduledTimer(withTimeInterval: registrationPollInterval, repeats: true) { [weak self] timer in
            guard let self = self else {
                timer.invalidate()
                return
            }
            self.pollRegistrationStatus()
        }
    }

    private func pollRegistrationStatus() {
        dispatchPrecondition(condition: .onQueue(.main))
        let status = refreshHelperStatus()
        let now = ProcessInfo.processInfo.systemUptime
        if status != registrationLastPolledStatus {
            log.notice("Registration status: \(self.statusDescription(status), privacy: .public) after \(String(format: "%.1f", now - self.registrationPollStartedAt), privacy: .public)s")
            registrationLastPolledStatus = status
        }

        switch status {
        case .enabled:
            log.notice("Helper registration approved")
            recordBreadcrumb(.setupSucceeded)
            connectXPC()
            finishRegistrationPolling(success: true, reason: "approved")

        case .notRegistered:
            let since = registrationNotRegisteredSince ?? now
            registrationNotRegisteredSince = since
            if registrationRetriesRemaining > 0,
               now - (registrationLastRetryAt ?? registrationPollStartedAt) >= registrationRetryInterval {
                retryRefusedRegistration(now: now)
                return
            }
            guard registrationRetriesRemaining == 0,
                  now - since >= notRegisteredGraceSeconds else { return }
            log.error("Helper registration did not complete")
            recordFailure(.setupFailed, problem: .registrationIncomplete)
            let detail = registrationFailureDetail.map { " \($0)" } ?? ""
            reportSetupFailure(
                "Ping Warden could not complete helper registration. Try setting up Ping Protection again.\(detail)",
                title: "Helper Setup Failed",
                presentsErrors: pendingRegistrationPresentsErrors
            )
            finishRegistrationPolling(success: false, reason: "not registered")

        case .requiresApproval, .notFound:
            registrationNotRegisteredSince = nil
            if status == .requiresApproval,
               registrationOpensLoginItemsIfPending,
               now - registrationPollStartedAt >= loginItemsHandoffDelay {
                registrationOpensLoginItemsIfPending = false
                registrationOpenedLoginItems = true
                log.notice("Approval still pending - opening System Settings")
                SMAppService.openSystemSettingsLoginItems()
            }

        @unknown default:
            break
        }
    }

    private func retryRefusedRegistration(now: TimeInterval) {
        registrationRetriesRemaining -= 1
        registrationLastRetryAt = now
        do {
            try helperService.register()
            let status = refreshHelperStatus()
            log.notice("Registration retry submitted (status: \(self.statusDescription(status), privacy: .public))")
            registrationNotRegisteredSince = nil
        } catch let error as NSError {
            log.notice("Registration retry refused (domain: \(error.domain, privacy: .public), code: \(error.code), \(self.registrationRetriesRemaining) left)")
            registrationFailureDetail = error.localizedDescription
        }
    }

    private func finishRegistrationPolling(success: Bool, reason: String) {
        dispatchPrecondition(condition: .onQueue(.main))
        registrationTimer?.invalidate()
        registrationTimer = nil
        registrationTimeoutTimer?.invalidate()
        registrationTimeoutTimer = nil

        guard let completion = pendingRegistrationCompletion else { return }
        pendingRegistrationCompletion = nil
        log.notice("Registration polling finished (\(reason, privacy: .public))")
        completion(success)
    }

    // MARK: - Helper Methods

    private func notifyStateChange() {
        invalidateHelperStatus()
        // Deliver outside the registry's lock so observers may add or remove during their callback.
        let observers = stateObservers.snapshot()
        DispatchQueue.main.async {
            observers.forEach { $0() }
            NotificationCenter.default.post(name: .awdlMonitorStateChanged, object: nil)
        }
    }

    private func statusDescription(_ status: SMAppService.Status) -> String {
        switch status {
        case .notRegistered: return "Not Registered"
        case .enabled: return "Enabled"
        case .requiresApproval: return "Requires Approval"
        case .notFound: return "Not Found"
        @unknown default: return "Unknown"
        }
    }

    private func getAWDLInterfaceStatus() -> String {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/sbin/ifconfig")
        task.arguments = ["awdl0"]

        let pipe = Pipe()
        task.standardOutput = pipe
        // Discard stderr so its pipe buffer can never fill up and block ifconfig.
        task.standardError = FileHandle.nullDevice

        do {
            try task.run()
            // Read until EOF before waitUntilExit, or a full pipe buffer deadlocks.
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            let output = String(data: data, encoding: .utf8) ?? ""

            if let flagsLine = output.components(separatedBy: "\n").first(where: { $0.contains("flags=") }) {
                return flagsLine
            }
            return output
        } catch {
            log.error("Error getting AWDL status: \(error.localizedDescription)")
            return "Error: \(error.localizedDescription)"
        }
    }

    private func reportSetupFailureOnMain(_ message: String, title: String, presentsErrors: Bool) {
        if Thread.isMainThread {
            reportSetupFailure(message, title: title, presentsErrors: presentsErrors)
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.reportSetupFailure(message, title: title, presentsErrors: presentsErrors)
            }
        }
    }

    private func reportSetupFailure(_ message: String, title: String, presentsErrors: Bool) {
        lastSetupFailureMessage = message
        if presentsErrors {
            showError(message, title: title)
        } else {
            log.error("Setup failure reported to caller: \(message, privacy: .public)")
        }
    }

    private func showError(_ message: String, title: String) {
        log.error("Showing error: \(message)")
        DispatchQueue.main.async {
            let alert = NSAlert()
            alert.messageText = title
            alert.informativeText = message
            alert.alertStyle = .critical
            alert.addButton(withTitle: "OK")
            alert.runModal()
        }
    }
}
