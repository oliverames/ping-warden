// Copyright (c) 2025-2026 Oliver Ames. All rights reserved.
// Licensed under the MIT License.

import Foundation

enum OnboardingMode: Equatable, Sendable {
    case firstRun
    case finishSetup
    case repair
}

enum OnboardingStep: String, Equatable, Sendable, CaseIterable {
    case welcome
    case protection
    case license
    case approve
    case done
    case freeDashboard
    case repairFailed
}

struct OnboardingNavigator: Equatable, Sendable {
    let mode: OnboardingMode
    private(set) var step: OnboardingStep
    private(set) var history: [OnboardingStep] = []
    let showsLicenseStep: Bool

    init(mode: OnboardingMode, canEnableProtection: Bool) {
        self.mode = mode
        self.showsLicenseStep = mode != .repair && !canEnableProtection
        self.step = Self.entryStep(mode: mode, canEnableProtection: canEnableProtection)
    }

    static func entryStep(mode: OnboardingMode, canEnableProtection: Bool) -> OnboardingStep {
        switch mode {
        case .firstRun: return .welcome
        case .finishSetup: return canEnableProtection ? .approve : .license
        case .repair: return .approve
        }
    }

    static func step(after step: OnboardingStep, canEnableProtection: Bool) -> OnboardingStep {
        switch step {
        case .welcome: return .protection
        case .protection: return canEnableProtection ? .approve : .license
        case .license: return canEnableProtection ? .approve : .freeDashboard
        case .approve: return .done
        case .done, .freeDashboard, .repairFailed: return step
        }
    }

    var pageSteps: [OnboardingStep] {
        switch mode {
        case .repair:
            return []
        case .firstRun:
            return [.protection] + (showsLicenseStep ? [.license] : []) + [.approve, .done]
        case .finishSetup:
            return (showsLicenseStep ? [.license] : []) + [.approve, .done]
        }
    }

    var pageIndex: Int? {
        let steps = pageSteps
        guard !steps.isEmpty else { return nil }
        if step == .freeDashboard { return steps.count - 1 }
        return steps.firstIndex(of: step)
    }

    var canGoBack: Bool {
        guard step != .done, step != .repairFailed else { return false }
        return !history.isEmpty
    }

    mutating func advance(canEnableProtection: Bool) {
        let next = Self.step(after: step, canEnableProtection: canEnableProtection)
        guard next != step else { return }
        history.append(step)
        step = next
    }

    mutating func show(_ target: OnboardingStep) {
        guard target != step else { return }
        if target == .done || target == .repairFailed {
            history.removeAll()
        } else {
            history.append(step)
        }
        step = target
    }

    @discardableResult
    mutating func requireLicenseForApproval(canEnableProtection: Bool) -> Bool {
        guard step == .approve, mode != .repair, !canEnableProtection else { return false }
        show(.license)
        return true
    }

    mutating func goBack() {
        guard canGoBack, let previous = history.popLast() else { return }
        step = previous
    }
}

enum HelperRegistrationState: Equatable, Sendable {
    case notRegistered
    case requiresApproval
    case enabled
    case notFound
}

enum LicenseActivationFollowUp: Equatable, Sendable {
    case none
    case turnProtectionOn
    case openApproval
    case showApprovalInOpenWindow
    case bringOpenWindowForward
    case repairHelper

    struct OpenWindow: Equatable, Sendable {
        let mode: OnboardingMode
        let step: OnboardingStep
    }

    static func decide(
        canEnableProtection: Bool,
        helperStatus: HelperRegistrationState,
        helperResponding: Bool,
        openWindow: OpenWindow?
    ) -> LicenseActivationFollowUp {
        guard canEnableProtection else { return .none }
        let windowIsApprovingOrRepairing = openWindow.map {
            $0.mode == .repair || $0.step == .approve
        } ?? false
        if helperStatus == .enabled {
            if helperResponding { return .turnProtectionOn }
            return windowIsApprovingOrRepairing ? .bringOpenWindowForward : .repairHelper
        }
        guard openWindow != nil else { return .openApproval }
        return windowIsApprovingOrRepairing ? .bringOpenWindowForward : .showApprovalInOpenWindow
    }
}

struct HelperApprovalTracker: Equatable, Sendable {
    static let loginItemsHandoffDelay: TimeInterval = 10
    static let stillWaitingAfter: TimeInterval = 45
    static let timeout: TimeInterval = 60

    enum Phase: Equatable, Sendable {
        case ready
        case waiting
        case confirming
        case timedOut
        case failed(message: String)
    }

    enum Reaction: Equatable, Sendable {
        case none
        case confirmApproval
    }

    enum CardState: Equatable, Sendable {
        case upcoming
        case current
        case complete
    }

    enum PrimaryAction: Equatable, Sendable {
        case approveHelper
        case openSystemSettings
        case tryAgain
        case checking
    }

    enum SecondaryAction: Equatable, Sendable {
        case back
        case cancel
        case openSystemSettings
        case none
    }

    enum Tone: Equatable, Sendable {
        case neutral
        case progress
        case success
        case warning
    }

    struct StatusLine: Equatable, Sendable {
        let title: String?
        let detail: String
        let tone: Tone
    }

    private(set) var phase: Phase
    private(set) var status: HelperRegistrationState
    private(set) var startedAt: TimeInterval?
    private(set) var elapsed: TimeInterval = 0
    private(set) var resumedEarlierRequest = false
    private(set) var loginItemsOpened = false
    private(set) var needsNewRegistration: Bool
    let variant: SystemSettingsCopy.Variant

    init(
        status: HelperRegistrationState,
        variant: SystemSettingsCopy.Variant = SystemSettingsCopy.variant,
        needsNewRegistration: Bool = false
    ) {
        self.status = status
        self.variant = variant
        self.needsNewRegistration = needsNewRegistration && status == .enabled
        self.phase = status == .enabled && !self.needsNewRegistration ? .confirming : .ready
    }

    var effectiveStatus: HelperRegistrationState {
        needsNewRegistration && status == .enabled ? .notRegistered : status
    }

    var confirmsOnEntry: Bool { phase == .confirming && startedAt == nil }

    mutating func start(now: TimeInterval) {
        startedAt = now
        elapsed = 0
        if effectiveStatus == .enabled {
            phase = .confirming
            return
        }
        resumedEarlierRequest = effectiveStatus == .requiresApproval
        loginItemsOpened = resumedEarlierRequest
        phase = .waiting
    }

    mutating func cancel() {
        guard phase == .waiting else { return }
        phase = .ready
    }

    @discardableResult
    mutating func update(
        status newStatus: HelperRegistrationState,
        now: TimeInterval,
        monitorOpenedLoginItems: Bool = false
    ) -> Reaction {
        status = newStatus
        if needsNewRegistration {
            if newStatus == .enabled {
                if phase == .waiting, let startedAt {
                    elapsed = max(0, now - startedAt)
                    if elapsed >= Self.timeout { phase = .timedOut }
                }
                return .none
            }
            needsNewRegistration = false
        }
        switch phase {
        case .waiting:
            if let startedAt { elapsed = max(0, now - startedAt) }
            if monitorOpenedLoginItems { loginItemsOpened = true }
            if newStatus == .enabled {
                phase = .confirming
                return .none
            }
            if elapsed >= Self.timeout {
                phase = .timedOut
            }
            return .none
        case .ready, .timedOut, .failed:
            if newStatus == .enabled {
                phase = .confirming
                return .confirmApproval
            }
            return .none
        case .confirming:
            return .none
        }
    }

    mutating func registrationFailed(message: String?) {
        switch phase {
        case .waiting, .confirming:
            if effectiveStatus == .requiresApproval || elapsed >= Self.timeout {
                phase = .timedOut
            } else {
                phase = .failed(message: message ?? "Ping Warden could not register its helper. Try again.")
            }
        case .ready, .timedOut, .failed:
            break
        }
    }

    // MARK: Presentation

    var cards: [CardState] {
        if phase == .confirming || effectiveStatus == .enabled {
            return [.complete, .complete, .complete]
        }
        if effectiveStatus == .requiresApproval {
            return [.complete, .current, .upcoming]
        }
        if phase == .waiting {
            return [.current, .upcoming, .upcoming]
        }
        return [.upcoming, .upcoming, .upcoming]
    }

    var animatesSwitchHint: Bool { cards[1] == .current }

    var primaryAction: PrimaryAction {
        switch phase {
        case .ready: return effectiveStatus == .requiresApproval ? .openSystemSettings : .approveHelper
        case .waiting: return .openSystemSettings
        case .confirming: return .checking
        case .timedOut, .failed: return .tryAgain
        }
    }

    var secondaryAction: SecondaryAction {
        switch phase {
        case .ready, .failed: return .back
        case .waiting: return .cancel
        case .confirming: return .none
        case .timedOut: return .openSystemSettings
        }
    }

    var statusLine: StatusLine {
        switch phase {
        case .ready:
            return StatusLine(
                title: nil,
                detail: effectiveStatus == .requiresApproval
                    ? "An earlier request is waiting. It only needs the switch turned on."
                    : "Ready when you are. Nothing changes until you click Approve Helper.",
                tone: .neutral
            )
        case .waiting:
            let detail: String
            if elapsed >= Self.stillWaitingAfter {
                detail = "Still waiting. This stops in a few seconds."
            } else if loginItemsOpened {
                detail = "Opened System Settings for you. Turn on Ping Warden, then confirm."
            } else {
                detail = "Turn on Ping Warden when macOS asks. If approval is still pending after 10 seconds, System Settings opens for you."
            }
            return StatusLine(title: "Waiting for your approval", detail: detail, tone: .progress)
        case .confirming:
            return StatusLine(title: "Approved", detail: "Checking that the helper answers…", tone: .success)
        case .timedOut:
            return StatusLine(
                title: "Approval did not arrive",
                detail: "Turn on Ping Warden under \(variant.backgroundSectionName), then click Try Again. Ping Warden keeps watching in the meantime.",
                tone: .warning
            )
        case .failed(let message):
            return StatusLine(title: "Setup did not finish", detail: message, tone: .warning)
        }
    }
}

enum OnboardingCopy {
    static let welcomeTitle = "Welcome to Ping Warden"
    static let welcomeLine = "Keep your Wi\u{2011}Fi steady while you cloud game on a Mac."
    static let welcomeReassurance = "Setup takes about a minute and needs one approval from macOS."
    static let welcomeUnlicensedLine = "Ping Protection is a one-time $15 purchase. The latency dashboard is free."

    struct Benefit: Equatable, Sendable {
        let symbol: String
        let title: String
        let detail: String
    }

    static let welcomeBenefits = [
        Benefit(
            symbol: "shield.lefthalf.filled",
            title: "Reduce AWDL-related Wi\u{2011}Fi stutter",
            detail: "Ping Protection pauses the wireless sharing interface used by AirDrop while you play. Other sources of lag can still affect your connection."
        ),
        Benefit(
            symbol: "waveform.path.ecg",
            title: "Watch latency live",
            detail: "See your ping, jitter, and probe failures in the free dashboard."
        ),
        Benefit(
            symbol: "airplayaudio",
            title: "Share when you need to",
            detail: "Pause protection to use AirDrop, AirPlay, and Handoff."
        ),
    ]

    static let licenseFieldPrompt = "Paste your license key"

    static let crashReportCaption = "Ping Warden sends anonymous crash and error reports. You can turn this off in Settings → Advanced."

    static let protectionTitle = "What Ping Protection does"
    static let protectionBody = "AirDrop and AirPlay use a wireless interface called AWDL. When it wakes up, your Wi\u{2011}Fi can stutter. Ping Protection keeps it paused while you play."
    static let protectionCaption = "Illustration. Other causes of lag can still affect your connection. Pause protection any time to use AirDrop, AirPlay, and Handoff."

    static let licenseTitle = "Add your license"
    static let licenseBody = "Ping Protection is a one-time $15 purchase. The latency dashboard stays free."
    static let licenseDonorNote = "Donated before version 4? Email \(LicenseCopy.supportEmail)."

    static func approveTitle(mode: OnboardingMode) -> String {
        mode == .repair ? "Approve the helper again" : "Approve the helper"
    }

    static func approveSubtitle(mode: OnboardingMode) -> String {
        mode == .repair
            ? "macOS needs your approval again. Your settings and history stay as they are."
            : "Ping Warden needs your approval once. Here is what macOS will show."
    }

    static let cardCaptions = [
        "macOS announces the helper",
        "Turn on Ping Warden",
        "Confirm with Touch ID or password",
    ]

    static let trustLine = "The helper only switches awdl0 off and on. It never reads your traffic or connects to the internet."

    static let helperFacts = [
        "Lowers awdl0 while Ping Protection is on, and raises it again when you pause or quit.",
        "Accepts requests only from Ping Warden.",
        "Never reads your traffic.",
        "Never connects to the internet.",
    ]

    struct Done: Equatable, Sendable {
        let title: String
        let body: String
        let isComplete: Bool
    }

    static func done(mode: OnboardingMode, protectionOn: Bool, canEnableProtection: Bool) -> Done {
        if mode == .repair {
            return Done(
                title: "Helper repaired",
                body: RepairResultCopy.successMessage(protectionOn: protectionOn)
                    + " Your settings and history stay as they are.",
                isComplete: true
            )
        }
        if protectionOn {
            return Done(
                title: "Ping Protection is on",
                body: "Ping Warden lives in your menu bar. Click its icon to pause protection or open the dashboard.",
                isComplete: true
            )
        }
        if canEnableProtection {
            return Done(
                title: "Helper is ready",
                body: "Ping Protection is off. Turn it on from the menu bar icon or the dashboard.",
                isComplete: true
            )
        }
        return Done(
            title: "Helper is ready",
            body: "Ping Protection turns on once you add a license. Until then, the dashboard shows your latency for free.",
            isComplete: false
        )
    }

    static let freeDashboardTitle = "You are set up for the free dashboard"
    static let freeDashboardBody = "To turn on Ping Protection, add a license in Settings → License, then choose Finish Setup to approve the helper."

    static let repairFailedTitle = "Helper still not responding"
}
