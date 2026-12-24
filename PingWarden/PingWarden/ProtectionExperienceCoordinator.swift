import Foundation
import os.log

private let protectionExperienceLog = Logger(
    subsystem: "com.amesvt.pingwarden",
    category: "ProtectionExperience"
)

@MainActor
final class ProtectionExperienceCoordinator: ObservableObject {
    static let shared = ProtectionExperienceCoordinator()

    enum Transition: Equatable {
        case idle
        case enablingProtection
        case disablingProtection
    }

    @Published private(set) var pauseUntil: Date?
    @Published private(set) var transition: Transition = .idle
    @Published private(set) var lastError: String?
    @Published private(set) var gameModeActive = false

    private let monitor = PingWardenMonitor.shared
    private let preferences = PingWardenPreferences.shared
    private let session = ProtectedSessionCoordinator.shared
    private let license = LicenseManager.shared
    private var pauseTimer: Timer?
    private var actionGeneration = 0
    private var transitionOwner = 0
    private var gameModeGeneration = 0
    private var requestedSessionTrigger: ProtectedSessionTrigger?
    private var helperSilent = false
    private var silenceMessage: String?
    private var lastAutomaticRetry: Date?
    private(set) var isTerminating = false
    private var terminationCommitted = false
    private var terminationAttempt = 0
    var terminationCancelGrace: TimeInterval = 10
    private var helperRepairTask: Task<HelperTestReport, Never>?
    var controlRefreshHandler: ((ControlCenterRefreshTrigger) -> Void)?
    var repairOfferHandler: ((HelperRepairOffer.Problem) -> Bool)?
    var repairOfferDebounce: TimeInterval = HelperRepairOffer.debounce
    private var repairOfferTracker = HelperRepairOffer.Tracker()
    private var repairOfferCheck: Task<Void, Never>?

    private init() {
        restorePersistedPauseIfActive()
        monitor.automatedErrorHandler = { [weak self] message in
            Task { @MainActor in
                self?.publishAutomatedError(message)
            }
        }
        monitor.helperResponseHandler = { [weak self] in
            Task { @MainActor in
                self?.helperDidRespond()
            }
        }
    }

    var isBusy: Bool {
        transition != .idle || session.isTransitioning
    }

    var isRepairingHelper: Bool {
        helperRepairTask != nil || monitor.isRepairingHelper
    }

    var shouldOfferHelperRepair: Bool {
        isRepairingHelper || (monitor.isHelperRegistered && helperSilent)
    }

    var canRepairHelper: Bool {
        !isTerminating && !isBusy && !isRepairingHelper && !monitor.isHelperSetupInProgress
    }

    func repairHelperConnection() async -> HelperTestReport {
        await performHelperRepair { monitor, done in
            monitor.repairHelperRegistration(presentsErrors: false, completion: done)
        }
    }

    enum RepairCheck: Equatable {
        case finished(HelperTestReport)
        case needsApproval(HelperProbeOutcome)
    }

    func checkHelperForRepair() async -> RepairCheck {
        let outcome = ProbeOutcomeBox()
        let report = await performHelperRepair { monitor, done in
            monitor.probeHelper { result in
                outcome.value = result
                done(result == .responding)
            }
        }
        if let result = outcome.value, result.needsReregistration,
           report.title == RepairResultCopy.failureTitle {
            return .needsApproval(result)
        }
        return .finished(report)
    }

    func reapproveHelper() async -> HelperTestReport {
        await performHelperRepair { monitor, done in
            monitor.reregisterHelper(presentsErrors: false, completion: done)
        }
    }

    private final class ProbeOutcomeBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: HelperProbeOutcome?
        var value: HelperProbeOutcome? {
            get { lock.lock(); defer { lock.unlock() }; return stored }
            set { lock.lock(); stored = newValue; lock.unlock() }
        }
    }

    private func performHelperRepair(
        _ step: @escaping @MainActor (PingWardenMonitor, @escaping @Sendable (Bool) -> Void) -> Void
    ) async -> HelperTestReport {
        if let helperRepairTask { return await helperRepairTask.value }
        guard canRepairHelper else {
            return HelperTestReport(
                title: "Helper Repair Could Not Start",
                message: "Wait for the current protection change to finish, then try Repair again."
            )
        }
        let repairGeneration = actionGeneration
        let task = Task { @MainActor in
            monitor.defersProtectionReassertion = true
            defer { monitor.defersProtectionReassertion = false }
            let repaired = await withCheckedContinuation { continuation in
                step(monitor) {
                    continuation.resume(returning: $0)
                }
            }
            guard !isTerminating else {
                return HelperTestReport(title: "Helper Repair Stopped", message: "Ping Warden is quitting. Repair did not finish.")
            }
            guard repaired else {
                return HelperTestReport(
                    title: RepairResultCopy.failureTitle,
                    message: monitor.lastSetupFailureMessage ?? RepairResultCopy.failureMessage
                )
            }
            if actionGeneration == repairGeneration,
               transition == .idle, !monitor.isProtectionCommandInFlight {
                await reconcileProtection()
            }
            guard !isTerminating else {
                return HelperTestReport(title: "Helper Repair Stopped", message: "Ping Warden is quitting. Repair did not finish.")
            }
            if transition != .idle || monitor.isProtectionCommandInFlight {
                return HelperTestReport(
                    title: "Protection Change In Progress",
                    message: "The helper answered. Ping Warden is still applying your current protection change. Check its status when that change finishes."
                )
            }
            let expected = ProtectionExperiencePolicy.shouldEnableProtection(for: policyState, now: Date())
            guard !helperSilent, expected == monitor.isMonitoringActive else {
                return HelperTestReport(
                    title: "Protection Could Not Be Restored",
                    message: lastError ?? RepairResultCopy.restoringFailureMessage
                )
            }
            return HelperTestReport(
                title: RepairResultCopy.successTitle,
                message: RepairResultCopy.successMessage(protectionOn: monitor.isMonitoringActive)
            )
        }
        helperRepairTask = task
        objectWillChange.send()
        let result = await task.value
        helperRepairTask = nil
        let stillFailing = result.title == RepairResultCopy.failureTitle && monitor.isHelperRegistered
        repairOfferTracker.markOffered(
            problem: currentHelperProblem ?? (stillFailing ? .notResponding : nil),
            now: Date()
        )
        objectWillChange.send()
        if !isTerminating {
            controlRefreshHandler?(.repairFinished)
        }
        return result
    }

    var isPauseActive: Bool {
        pauseUntil.map { $0 > Date() } ?? false
    }

    var policyState: ProtectionExperiencePolicy.State {
        ProtectionExperiencePolicy.State(
            helperAvailable: monitor.isHelperRegistered,
            persistentProtectionEnabled: preferences.isMonitoringEnabled,
            effectiveProtectionEnabled: monitor.isMonitoringActive,
            sessionPhase: session.phase,
            sessionTrigger: session.activeTrigger,
            pauseUntil: pauseUntil,
            licenseAllowsProtection: license.canEnableProtection,
            protectionRequested: monitor.isMonitoringRequested,
            commandInFlight: transition != .idle || monitor.isProtectionCommandInFlight,
            helperResponding: !helperSilent,
            interfaceMissing: !monitor.awdlInterfaceExists()
        )
    }

    func toggleAction(now: Date = Date()) -> ProtectionExperiencePolicy.ToggleAction {
        ProtectionExperiencePolicy.toggleAction(for: policyState, now: now)
    }

    func menuPresentation(now: Date = Date()) -> ProtectionExperiencePolicy.MenuPresentation {
        let base = ProtectionExperiencePolicy.presentation(for: policyState, now: now)
        switch transition {
        case .idle:
            return base
        case .enablingProtection:
            return ProtectionExperiencePolicy.MenuPresentation(
                protectionTitle: "Turning On Ping Protection…",
                protectionActionEnabled: false,
                pauseTitle: nil,
                pauseActionEnabled: false,
                statusTitle: "Status: Turning On Protection"
            )
        case .disablingProtection:
            return ProtectionExperiencePolicy.MenuPresentation(
                protectionTitle: "Turning Off Ping Protection…",
                protectionActionEnabled: false,
                pauseTitle: nil,
                pauseActionEnabled: false,
                statusTitle: "Status: Turning Off Protection"
            )
        }
    }

    func refreshFromMonitor() {
        objectWillChange.send()

        guard transition == .idle,
              session.isActive,
              !monitor.isMonitoringActive else {
            return
        }

        if monitor.isMonitoringRequested {
            session.noteProtectionInterrupted()
            return
        }

        Task {
            await endSession(
                reason: .protectionFailed,
                protectionWasInterrupted: true
            )
        }
    }

    func handleLicenseReverification() async {
        objectWillChange.send()

        if license.canEnableProtection {
            if lastError?.localizedCaseInsensitiveContains("license") == true {
                lastError = nil
            }
            return
        }

        guard monitor.isMonitoringActive
                || monitor.isMonitoringRequested
                || monitor.isProtectionDesired
                || preferences.isMonitoringEnabled
                || isBusy else { return }

        actionGeneration += 1
        let generation = actionGeneration
        clearPause()
        if session.phase != .idle {
            requestedSessionTrigger = nil
            await session.stop(
                endReason: .protectionTurnedOff,
                protectionWasInterrupted: true
            )
        }
        guard generation == actionGeneration, !license.canEnableProtection else { return }
        beginTransition(.disablingProtection, for: generation)
        let success = await monitor.setProtectionEnabled(
            false,
            persistUserPreference: true
        )
        endTransition(for: generation)
        guard generation == actionGeneration else { return }
        guard !license.canEnableProtection else {
            lastError = nil
            objectWillChange.send()
            return
        }
        lastError = success
            ? LicenseCopy.revoked
            : "The license for Ping Protection is no longer valid, and it could not turn off cleanly. Quit Ping Warden to restore wireless sharing."
        objectWillChange.send()
    }

    func noteLaunchLicenseGate() {
        preferences.isMonitoringEnabled = false
        lastError = LicenseCopy.stayedOffAtLaunch(transitionEnded: license.grandfatherWindowExpired)
        objectWillChange.send()
    }

    func noteHelperNotResponding() {
        helperSilent = true
        defer { evaluateRepairOffer() }
        guard lastError == nil else {
            objectWillChange.send()
            return
        }
        showSilenceError(ProtectionFailureCopy.helperNotResponding)
    }

    func noteSetupIncomplete() {
        defer { evaluateRepairOffer() }
        guard lastError == nil else { return }
        lastError = ProtectionFailureCopy.setupIncomplete
        objectWillChange.send()
    }

    // MARK: Repair offers

    private var currentHelperProblem: HelperRepairOffer.Problem? {
        if monitor.isHelperRegistered {
            return helperSilent ? .notResponding : nil
        }
        return preferences.isMonitoringEnabled ? .notApproved : nil
    }

    private var protectionNeedsHelper: Bool {
        preferences.isMonitoringEnabled
            || monitor.isMonitoringActive
            || monitor.isMonitoringRequested
            || monitor.isProtectionDesired
            || transition == .enablingProtection
            || session.phase != .idle
            || requestedSessionTrigger != nil
            || gameModeActive
            || pauseUntil != nil
    }

    func evaluateRepairOffer() {
        repairOfferCheck?.cancel()
        repairOfferCheck = nil
        let state = HelperRepairOffer.State(
            problem: currentHelperProblem,
            licenseAllowsProtection: license.canEnableProtection,
            protectionNeeded: protectionNeedsHelper,
            busy: isTerminating || isBusy || isRepairingHelper || monitor.isHelperSetupInProgress
        )
        switch repairOfferTracker.evaluate(state, now: Date(), debounce: repairOfferDebounce) {
        case .none:
            return
        case .wait(let delay):
            let nanoseconds = UInt64(max(0.05, delay) * 1_000_000_000)
            repairOfferCheck = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: nanoseconds)
                guard !Task.isCancelled else { return }
                self?.evaluateRepairOffer()
            }
        case .offer(let problem):
            guard let repairOfferHandler else { return }
            protectionExperienceLog.info("Offering Repair: helper \(problem.rawValue, privacy: .public)")
            if repairOfferHandler(problem) {
                repairOfferTracker.markOffered(problem: problem, now: Date())
            }
        }
    }

    func confirmHelperAfterWake() {
        guard !isTerminating, license.canEnableProtection, protectionNeedsHelper,
              monitor.isHelperRegistered, !helperSilent, !isRepairingHelper else { return }
        monitor.confirmHelperResponds { [weak self] responds in
            Task { @MainActor in
                guard let self, !responds, !self.isTerminating else { return }
                protectionExperienceLog.warning("Helper did not answer after wake")
                self.noteHelperNotResponding()
            }
        }
    }

    func retryPendingRepairOffer() {
        evaluateRepairOffer()
    }

    func noteRepairOffered() {
        repairOfferCheck?.cancel()
        repairOfferCheck = nil
        repairOfferTracker.markOffered(problem: currentHelperProblem, now: Date())
    }

    @discardableResult
    func setPersistentProtection(_ enabled: Bool) async -> Bool {
        if enabled, !license.canEnableProtection {
            lastError = LicenseCopy.required(transitionEnded: license.grandfatherWindowExpired)
            objectWillChange.send()
            return false
        }
        guard !enabled || !isTerminating else { return false }

        actionGeneration += 1
        let generation = actionGeneration
        lastError = nil
        silenceMessage = nil
        clearPause()

        if !enabled, session.phase != .idle {
            requestedSessionTrigger = nil
            await session.stop(
                endReason: .protectionTurnedOff,
                protectionWasInterrupted: false
            )
            guard generation == actionGeneration else { return false }
        }

        if enabled, monitor.isMonitoringActive {
            preferences.isMonitoringEnabled = true
            objectWillChange.send()
            return true
        }

        let wasRequested = monitor.isMonitoringRequested
        let wasActive = monitor.isMonitoringActive
        let enablePending = monitor.isProtectionDesired

        beginTransition(enabled ? .enablingProtection : .disablingProtection, for: generation)
        var success = await monitor.setProtectionEnabled(
            enabled,
            persistUserPreference: true
        )
        guard generation == actionGeneration else {
            endTransition(for: generation)
            objectWillChange.send()
            return success
        }

        let failure = success ? nil : monitor.lastCommandFailure
        if !success, !enabled, failure?.helperDidNotAnswer == true {
            let interfaceUp = await monitor.awdlInterfaceIsUp()
            guard generation == actionGeneration else {
                endTransition(for: generation)
                objectWillChange.send()
                return false
            }
            if HelperRecovery.offSatisfiedWithoutHelper(
                wasRequested: wasRequested,
                wasActive: wasActive,
                enablePending: enablePending,
                interfaceUp: interfaceUp
            ) {
                preferences.isMonitoringEnabled = false
                preferences.effectiveMonitoringEnabled = false
                preferences.lastKnownState = "up"
                success = true
            }
        }

        endTransition(for: generation)
        if !success {
            reportCommandFailure(enabled ? .turnOn : .turnOff, failure: failure)
        } else if failure?.helperDidNotAnswer == true {
            helperSilent = true
        }
        objectWillChange.send()
        return success
    }

    @discardableResult
    func turnOnProtectionAfterLicenseActivation() async -> LicenseActivationProtection {
        let decision = LicenseActivationProtection.decide(LicenseActivationProtection.State(
            canEnableProtection: license.canEnableProtection,
            protectionOn: monitor.isMonitoringActive,
            savedChoiceOn: preferences.isMonitoringEnabled,
            pauseActive: isPauseActive,
            sessionActive: session.phase != .idle,
            changeInFlight: isTerminating || isBusy || isRepairingHelper
                || monitor.isProtectionCommandInFlight
        ))
        protectionExperienceLog.info(
            "License activated; protection follow-up: \(String(describing: decision), privacy: .public)"
        )
        guard decision == .turnOn else { return decision }
        await setPersistentProtection(true)
        return decision
    }

    @discardableResult
    func startManualSession() async -> Bool {
        await startSession(trigger: .manual, gameModeRequest: nil)
    }

    func endManualSession() async {
        await endSession(reason: .endedByUser, protectionWasInterrupted: false)
    }

    func pauseForTenMinutes() async {
        guard monitor.isHelperRegistered else { return }
        actionGeneration += 1
        let generation = actionGeneration
        lastError = nil
        silenceMessage = nil

        if session.phase != .idle {
            requestedSessionTrigger = nil
            await session.stop(
                endReason: .protectionPaused,
                protectionWasInterrupted: false
            )
            guard generation == actionGeneration else { return }
        }

        pauseUntil = Date().addingTimeInterval(10 * 60)
        preferences.protectionPauseUntil = pauseUntil
        schedulePauseTimer()
        beginTransition(.disablingProtection, for: generation)
        let success = await monitor.setProtectionEnabled(
            false,
            persistUserPreference: false
        )
        endTransition(for: generation)
        if generation != actionGeneration {
            objectWillChange.send()
            return
        }
        if !success {
            clearPause()
            reportCommandFailure(.pause, failure: monitor.lastCommandFailure)
        }
        objectWillChange.send()
    }

    func resumeProtection() async {
        clearPause()
        lastError = nil
        silenceMessage = nil

        if gameModeActive, session.phase == .idle {
            _ = await startSession(
                trigger: .gameMode,
                gameModeRequest: gameModeGeneration
            )
            return
        }

        await reconcileProtection()
    }

    func setGameModeActive(_ active: Bool) async {
        gameModeGeneration += 1
        let request = gameModeGeneration
        gameModeActive = active

        if active {
            guard !ProtectionExperiencePolicy.isPaused(policyState, now: Date()),
                  session.phase == .idle else {
                return
            }
            _ = await startSession(trigger: .gameMode, gameModeRequest: request)
            return
        }

        if session.activeTrigger == .gameMode
            || (session.phase == .starting && requestedSessionTrigger == .gameMode) {
            await endSession(reason: .gameModeEnded, protectionWasInterrupted: false)
        } else {
            await reconcileProtection()
        }
    }

    func handleExternallyAppliedProtectionState(_ enabled: Bool) async {
        if isEchoOfInFlightTransition(enabled) { return }
        if enabled == monitor.isMonitoringRequested {
            objectWillChange.send()
            return
        }
        actionGeneration += 1
        if lastError?.localizedCaseInsensitiveContains("license") != true {
            lastError = nil
        }
        clearPause()
        transition = .idle
        transitionOwner = actionGeneration
        monitor.adoptExternallyAppliedMonitoringState(enabled)

        if !enabled, session.phase != .idle {
            requestedSessionTrigger = nil
            await session.stop(
                endReason: .protectionTurnedOff,
                protectionWasInterrupted: true
            )
        }

        objectWillChange.send()
    }

    private func isEchoOfInFlightTransition(_ enabled: Bool) -> Bool {
        switch transition {
        case .idle:
            return false
        case .enablingProtection:
            return enabled
        case .disablingProtection:
            return !enabled
        }
    }

    private var protectionMayBeHeld: Bool {
        monitor.isMonitoringRequested
            || monitor.isMonitoringActive
            || monitor.isProtectionDesired
    }

    func prepareForTermination(completion: @escaping @MainActor @Sendable () -> Void) -> Bool {
        isTerminating = true
        terminationAttempt += 1
        let attempt = terminationAttempt
        clearPause(persistStoredPause: false)
        session.finishForTermination()
        guard protectionMayBeHeld else {
            scheduleTerminationCancelCheck(attempt: attempt)
            return false
        }

        preferences.effectiveMonitoringEnabled = false
        preferences.lastKnownState = "unknown"
        let completeAndWatch: @MainActor @Sendable () -> Void = { [weak self] in
            completion()
            self?.scheduleTerminationCancelCheck(attempt: attempt)
        }
        let finished = LockedValue(false)
        let finish: @Sendable () -> Void = {
            let first = finished.withValue { done -> Bool in
                defer { done = true }
                return !done
            }
            guard first else { return }
            Task { @MainActor in completeAndWatch() }
        }
        monitor.stopMonitoring(persistUserPreference: false) { _ in finish() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { finish() }
        return true
    }

    func finishForTermination() {
        let alreadyPrepared = isTerminating
        isTerminating = true
        terminationCommitted = true
        clearPause(persistStoredPause: false)
        session.finishForTermination()
        guard !alreadyPrepared, protectionMayBeHeld else { return }
        // The app cannot wait for an asynchronous XPC reply while AppKit is terminating.
        preferences.effectiveMonitoringEnabled = false
        preferences.lastKnownState = "unknown"
        monitor.stopMonitoring(persistUserPreference: false)
    }

    private func scheduleTerminationCancelCheck(attempt: Int) {
        let grace = terminationCancelGrace
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0, grace) * 1_000_000_000))
            self?.recoverIfTerminationCancelled(attempt: attempt)
        }
    }

    private func recoverIfTerminationCancelled(attempt: Int) {
        guard isTerminating, !terminationCommitted, attempt == terminationAttempt else { return }
        protectionExperienceLog.notice("Quit was cancelled after protection was stopped; restoring normal operation")
        isTerminating = false
        restorePersistedPauseIfActive()
        objectWillChange.send()
        Task { await reconcileProtection() }
    }

    func handleSystemWake() async {
        objectWillChange.send()
        guard !isTerminating else { return }
        controlRefreshHandler?(.systemWake)
        if let pauseUntil {
            if pauseUntil <= Date() {
                await resumeProtection()
            } else {
                schedulePauseTimer()
            }
            return
        }
        guard transition == .idle,
              !session.isTransitioning,
              !monitor.isProtectionCommandInFlight else { return }
        await reconcileProtection()
    }

    @discardableResult
    private func startSession(
        trigger: ProtectedSessionTrigger,
        gameModeRequest: Int?
    ) async -> Bool {
        guard !isTerminating else { return false }
        if !license.canEnableProtection {
            let refusalReason = license.grandfatherWindowExpired
                ? "transition period ended"
                : "no license"
            protectionExperienceLog.info(
                "Protection session refused for \(String(describing: trigger), privacy: .public): \(refusalReason, privacy: .public)"
            )
            lastError = LicenseCopy.required(transitionEnded: license.grandfatherWindowExpired)
            objectWillChange.send()
            return false
        }

        guard monitor.isHelperRegistered, session.phase == .idle else {
            lastError = monitor.isHelperRegistered
                ? nil
                : "Finish Ping Protection setup before recording a latency session."
            return false
        }

        actionGeneration += 1
        let generation = actionGeneration
        requestedSessionTrigger = trigger
        lastError = nil
        silenceMessage = nil
        clearPause()

        if !monitor.isMonitoringActive {
            beginTransition(.enablingProtection, for: generation)
            let enabled = await monitor.setProtectionEnabled(
                true,
                persistUserPreference: false
            )
            endTransition(for: generation)
            guard generation == actionGeneration else { return false }
            guard enabled else {
                requestedSessionTrigger = nil
                reportCommandFailure(.startSession, failure: monitor.lastCommandFailure)
                return false
            }
        }

        if let gameModeRequest,
           (!gameModeActive || gameModeRequest != gameModeGeneration) {
            requestedSessionTrigger = nil
            await reconcileProtection()
            return false
        }

        await session.start(trigger: trigger)
        guard generation == actionGeneration else {
            objectWillChange.send()
            return session.isActive
        }
        requestedSessionTrigger = nil
        let started = session.isActive
        if !started {
            lastError = session.lastError ?? "The latency session did not start."
            await reconcileProtection()
        }
        objectWillChange.send()
        return started
    }

    private func endSession(
        reason: ProtectedSessionEndReason,
        protectionWasInterrupted: Bool
    ) async {
        actionGeneration += 1
        requestedSessionTrigger = nil
        await session.stop(
            endReason: reason,
            protectionWasInterrupted: protectionWasInterrupted
        )
        await reconcileProtection()
        objectWillChange.send()
    }

    private func reconcileProtection() async {
        guard !isTerminating else { return }
        let shouldEnable = ProtectionExperiencePolicy.shouldEnableProtection(
            for: policyState,
            now: Date()
        )

        let monitorWantsProtection = monitor.isMonitoringRequested || monitor.isProtectionDesired
        if shouldEnable == monitor.isMonitoringActive,
           shouldEnable == monitorWantsProtection {
            return
        }

        actionGeneration += 1
        let generation = actionGeneration
        beginTransition(shouldEnable ? .enablingProtection : .disablingProtection, for: generation)
        let success = await monitor.setProtectionEnabled(
            shouldEnable,
            persistUserPreference: false
        )
        endTransition(for: generation)
        guard generation == actionGeneration else { return }
        if !success {
            reportCommandFailure(shouldEnable ? .turnOn : .turnOff, failure: monitor.lastCommandFailure)
            protectionExperienceLog.error("Could not reconcile protection state to \(shouldEnable)")
        }
    }

    private func beginTransition(_ next: Transition, for generation: Int) {
        transition = next
        transitionOwner = generation
    }

    private func endTransition(for generation: Int) {
        guard transitionOwner == generation else { return }
        transition = .idle
    }

    private func reportCommandFailure(
        _ action: ProtectionFailureCopy.Action,
        failure: HelperCommandFailure?
    ) {
        let message = ProtectionFailureCopy.message(for: action, failure: failure)
        if failure?.helperDidNotAnswer == true {
            helperSilent = true
            showSilenceError(message)
            evaluateRepairOffer()
        } else {
            lastError = message
            silenceMessage = nil
            objectWillChange.send()
        }
    }

    private func showSilenceError(_ message: String) {
        lastError = message
        silenceMessage = message
        objectWillChange.send()
    }

    private func publishAutomatedError(_ message: String) {
        lastError = message
        silenceMessage = nil
        if message == ProtectionFailureCopy.lostHelperConnection {
            helperSilent = true
            silenceMessage = message
        }
        objectWillChange.send()
        evaluateRepairOffer()
    }

    private func helperDidRespond() {
        let wasSilent = helperSilent
        helperSilent = false
        if let silenceMessage, lastError == silenceMessage {
            lastError = nil
        }
        silenceMessage = nil
        objectWillChange.send()
        guard wasSilent else { return }
        evaluateRepairOffer()
        if !isTerminating {
            controlRefreshHandler?(.helperRecovered)
        }
        if let lastAutomaticRetry, Date().timeIntervalSince(lastAutomaticRetry) < 60 {
            return
        }
        guard !isTerminating,
              helperRepairTask == nil,
              transition == .idle,
              !session.isTransitioning,
              !monitor.isMonitoringRequested,
              !monitor.isMonitoringActive,
              !monitor.isProtectionCommandInFlight,
              ProtectionExperiencePolicy.shouldEnableProtection(for: policyState, now: Date()) else {
            return
        }
        lastAutomaticRetry = Date()
        protectionExperienceLog.info("Helper answered again; retrying the saved protection intent")
        Task {
            await reconcileProtection()
        }
    }

    private func schedulePauseTimer() {
        pauseTimer?.invalidate()
        guard let pauseUntil else { return }

        let timer = Timer.scheduledTimer(
            withTimeInterval: max(0, pauseUntil.timeIntervalSinceNow),
            repeats: false
        ) { [weak self] _ in
            Task { @MainActor in
                await self?.resumeProtection()
            }
        }
        timer.tolerance = 1
        RunLoop.main.add(timer, forMode: .common)
        pauseTimer = timer
    }

    private func clearPause(persistStoredPause: Bool = true) {
        pauseTimer?.invalidate()
        pauseTimer = nil
        pauseUntil = nil
        if persistStoredPause {
            preferences.protectionPauseUntil = nil
        }
    }

    private func restorePersistedPauseIfActive() {
        guard let stored = preferences.protectionPauseUntil else { return }
        if stored > Date() {
            protectionExperienceLog.info("Restoring protection pause until \(stored, privacy: .public)")
            pauseUntil = stored
            schedulePauseTimer()
        } else {
            preferences.protectionPauseUntil = nil
        }
    }
}
