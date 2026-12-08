// Copyright (c) 2025-2026 Oliver Ames. All rights reserved.
// Licensed under the MIT License.

import SwiftUI
import ServiceManagement

@MainActor
enum OnboardingPresenter {
    static var handler: ((OnboardingMode) -> Void)?
    static var licenseActivationHandler: (() -> Void)?

    static func present(_ mode: OnboardingMode) {
        handler?(mode)
    }

    static func licenseActivated() {
        licenseActivationHandler?()
    }
}

@MainActor
final class OnboardingModel: ObservableObject {
    struct Actions {
        var openDashboard: @MainActor () -> Void = {}
        var close: @MainActor () -> Void = {}
        var bringToFront: @MainActor () -> Void = {}
    }

    @Published private(set) var navigator: OnboardingNavigator
    @Published private(set) var tracker: HelperApprovalTracker
    @Published var licenseKey = ""
    @Published private(set) var licenseMessage: String?
    @Published private(set) var licenseMessageIsError = false
    @Published private(set) var repairReport: HelperTestReport?
    @Published private(set) var protectionOnAtDone = false
    @Published var showsHelperInfo = false
    @Published var showsProtectionIllustration = false
    var turnsProtectionOnWhenRepaired = false

    var actions: Actions
    private var pollTimer: Timer?
    private var chartTimer: Timer?
    private var operationInFlight = false
    private let isPreview: Bool
    private let previewCanEnableProtection: Bool?

    var canEnableProtection: Bool {
        previewCanEnableProtection ?? LicenseManager.shared.canEnableProtection
    }

    var mode: OnboardingMode { navigator.mode }
    var step: OnboardingStep { navigator.step }

    init(mode: OnboardingMode, actions: Actions = Actions()) {
        self.actions = actions
        self.isPreview = false
        self.previewCanEnableProtection = nil
        self.navigator = OnboardingNavigator(mode: mode, canEnableProtection: LicenseManager.shared.canEnableProtection)
        self.tracker = Self.freshTracker(mode: mode)
        stepDidChange()
    }

    init(preview mode: OnboardingMode, step: OnboardingStep, tracker: HelperApprovalTracker,
         canEnableProtection: Bool, protectionOn: Bool = false, repairReport: HelperTestReport? = nil) {
        self.actions = Actions()
        self.isPreview = true
        self.previewCanEnableProtection = canEnableProtection
        var navigator = OnboardingNavigator(mode: mode, canEnableProtection: canEnableProtection)
        navigator.show(step)
        self.navigator = navigator
        self.tracker = tracker
        self.protectionOnAtDone = protectionOn
        self.repairReport = repairReport
    }

    func restart(mode: OnboardingMode) {
        guard !isPreview else { return }
        stopTimers()
        navigator = OnboardingNavigator(mode: mode, canEnableProtection: LicenseManager.shared.canEnableProtection)
        if !operationInFlight {
            tracker = Self.freshTracker(mode: mode)
        }
        repairReport = nil
        turnsProtectionOnWhenRepaired = false
        stepDidChange()
    }

    func showRepairAfterLicense() {
        guard !isPreview else { return }
        if mode != .repair {
            restart(mode: .repair)
        }
        turnsProtectionOnWhenRepaired = true
    }

    func showApprovalAfterLicense() {
        guard !isPreview, mode != .repair, step != .approve else { return }
        restart(mode: .finishSetup)
    }

    func windowWillClose() {
        stopTimers()
    }

    // MARK: Navigation

    func continueTapped() {
        guard !isPreview else { return }
        navigator.advance(canEnableProtection: LicenseManager.shared.canEnableProtection)
        stepDidChange()
    }

    func backTapped() {
        guard !isPreview else { return }
        if navigator.canGoBack {
            navigator.goBack()
            stepDidChange()
        } else {
            actions.close()
        }
    }

    func openDashboardTapped() {
        guard !isPreview else { return }
        actions.openDashboard()
    }

    func closeTapped() {
        guard !isPreview else { return }
        actions.close()
    }

    func openLoginItems() {
        guard !isPreview else { return }
        SMAppService.openSystemSettingsLoginItems()
    }

    func buyLicense() {
        guard !isPreview else { return }
        NSWorkspace.shared.open(LicenseManager.purchaseURL(from: "onboarding"))
    }

    func selectIllustration(showsProtection: Bool) {
        chartTimer?.invalidate()
        chartTimer = nil
        showsProtectionIllustration = showsProtection
    }

    private func stepDidChange() {
        guard !isPreview else { return }
        chartTimer?.invalidate()
        chartTimer = nil
        switch step {
        case .approve:
            if navigator.requireLicenseForApproval(canEnableProtection: LicenseManager.shared.canEnableProtection) {
                stepDidChange()
                return
            }
            enterApproveStep()
        case .protection:
            stopPolling()
            showsProtectionIllustration = false
            chartTimer = Timer.scheduledTimer(withTimeInterval: 2.6, repeats: false) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.step == .protection else { return }
                    withAnimation(.easeInOut(duration: 0.36)) {
                        self.showsProtectionIllustration = true
                    }
                }
            }
        default:
            stopPolling()
        }
    }

    // MARK: Approve step

    private func enterApproveStep() {
        if !operationInFlight {
            tracker = Self.freshTracker(mode: mode)
        }
        startPolling()
        if tracker.confirmsOnEntry {
            runRegistration(rebuild: false)
        }
    }

    func approvePrimaryTapped() {
        guard !isPreview else { return }
        switch tracker.primaryAction {
        case .approveHelper, .tryAgain:
            beginApproval()
        case .openSystemSettings:
            if tracker.phase == .ready {
                beginApproval()
            } else {
                SMAppService.openSystemSettingsLoginItems()
            }
        case .checking:
            break
        }
    }

    func approveSecondaryTapped() {
        guard !isPreview else { return }
        switch tracker.secondaryAction {
        case .back:
            backTapped()
        case .cancel:
            if mode == .repair {
                actions.close()
            } else {
                tracker.cancel()
            }
        case .openSystemSettings:
            SMAppService.openSystemSettingsLoginItems()
        case .none:
            break
        }
    }

    private func beginApproval() {
        tracker.start(now: Self.now)
        guard !operationInFlight else { return }
        runRegistration(rebuild: true)
    }

    private func runRegistration(rebuild: Bool) {
        guard !operationInFlight else { return }
        operationInFlight = true
        let experience = ProtectionExperienceCoordinator.shared
        if mode == .repair {
            Task { @MainActor in
                let report = rebuild
                    ? await experience.reapproveHelper()
                    : await experience.repairHelperConnection()
                operationInFlight = false
                await handleRepairReport(report)
            }
        } else {
            PingWardenMonitor.shared.repairHelperRegistration(presentsErrors: false) { [weak self] registered in
                Task { @MainActor in
                    await self?.finishSetup(registered: registered)
                }
            }
        }
    }

    private func finishSetup(registered: Bool) async {
        if registered {
            if LicenseManager.shared.canEnableProtection {
                _ = await ProtectionExperienceCoordinator.shared.setPersistentProtection(true)
            }
            operationInFlight = false
            showDone()
            return
        }
        operationInFlight = false
        let monitor = PingWardenMonitor.shared
        let message: String?
        if Self.liveStatus() == .enabled {
            message = "The helper was approved but is not responding. Restart your Mac, then open Settings → Advanced and click Repair."
        } else {
            message = monitor.lastSetupFailureMessage
        }
        tracker.registrationFailed(message: message)
    }

    private func handleRepairReport(_ report: HelperTestReport) async {
        var report = report
        if report.title == RepairResultCopy.successTitle,
           mode == .repair, turnsProtectionOnWhenRepaired {
            turnsProtectionOnWhenRepaired = false
            let decision = await ProtectionExperienceCoordinator.shared.turnOnProtectionAfterLicenseActivation()
            if decision == .turnOn {
                report = HelperTestReport(
                    title: report.title,
                    message: RepairResultCopy.successMessage(
                        protectionOn: PingWardenMonitor.shared.isMonitoringActive
                    )
                )
            }
        }
        if report.title == RepairResultCopy.failureTitle {
            if Self.liveStatus() == .enabled {
                repairReport = report
                stopPolling()
                navigator.show(.repairFailed)
                actions.bringToFront()
            } else {
                tracker.registrationFailed(message: report.message)
            }
            return
        }
        repairReport = report
        showDone()
    }

    private func showDone() {
        protectionOnAtDone = PingWardenMonitor.shared.isMonitoringActive
        stopPolling()
        navigator.show(.done)
        actions.bringToFront()
    }

    private func pollStatus() {
        let reaction = tracker.update(
            status: Self.liveStatus(),
            now: Self.now,
            monitorOpenedLoginItems: PingWardenMonitor.shared.registrationOpenedLoginItems
        )
        if reaction == .confirmApproval {
            runRegistration(rebuild: false)
        }
    }

    private func startPolling() {
        guard pollTimer == nil else { return }
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.pollStatus() }
        }
    }

    private func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    private func stopTimers() {
        stopPolling()
        chartTimer?.invalidate()
        chartTimer = nil
    }

    // MARK: License step

    func activateLicense() {
        guard !isPreview else { return }
        let license = LicenseManager.shared
        let key = licenseKey
        guard !license.isVerifying, !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        licenseMessage = nil
        Task { @MainActor in
            let entitled = await license.verify(key: key)
            if entitled {
                licenseMessage = "License verified. Ping Protection is available."
                licenseMessageIsError = false
                if licenseKey == key { licenseKey = "" }
                guard step == .license, mode != .repair else { return }
                PingWardenMonitor.shared.refreshHelperStatus()
                let followUp = LicenseActivationFollowUp.decide(
                    canEnableProtection: LicenseManager.shared.canEnableProtection,
                    helperStatus: Self.liveStatus(),
                    helperResponding: !ProtectionExperienceCoordinator.shared.shouldOfferHelperRepair,
                    openWindow: LicenseActivationFollowUp.OpenWindow(mode: mode, step: step)
                )
                if followUp == .repairHelper {
                    await repairAfterLicense()
                } else {
                    continueTapped()
                }
            } else {
                licenseMessage = LicenseSettingsContent.message(for: license.lastVerificationResult)
                licenseMessageIsError = true
            }
        }
    }

    private func repairAfterLicense() async {
        licenseMessage = "License verified. Checking Ping Warden's helper…"
        licenseMessageIsError = false
        let check = await ProtectionExperienceCoordinator.shared.checkHelperForRepair()
        guard !ProtectionExperienceCoordinator.shared.isTerminating,
              step == .license, mode != .repair else { return }
        licenseMessage = "License verified. Ping Protection is available."
        switch check {
        case .needsApproval:
            showRepairAfterLicense()
            actions.bringToFront()
        case .finished:
            continueTapped()
        }
    }

    // MARK: Live status

    private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    private static func freshTracker(mode: OnboardingMode) -> HelperApprovalTracker {
        HelperApprovalTracker(status: liveStatus(), needsNewRegistration: mode == .repair)
    }

    static func liveStatus() -> HelperRegistrationState {
        switch PingWardenMonitor.shared.registrationStatus {
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        case .notFound: return .notFound
        case .notRegistered: return .notRegistered
        @unknown default: return .notRegistered
        }
    }
}
