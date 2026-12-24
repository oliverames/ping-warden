//
//  PingWardenApp.swift
//  PingWarden
//
//  Copyright (c) 2025-2026 Oliver Ames. All rights reserved.
//  Licensed under the MIT License.
//

import SwiftUI
import Combine
import ServiceManagement
import os.log
import Sparkle
import Network

private let log = Logger(subsystem: "com.amesvt.pingwarden", category: "App")

// MARK: - Backward Compatible onChange

extension View {
    @ViewBuilder
    func onChangeCompat<V: Equatable>(of value: V, perform action: @escaping (V) -> Void) -> some View {
        if #available(macOS 14.0, *) {
            self.onChange(of: value) { _, newValue in
                action(newValue)
            }
        } else {
            self.onChange(of: value) { newValue in
                action(newValue)
            }
        }
    }
}

@main
struct PingWardenApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        Settings {
            // No fixed .frame(): on macOS 26 a 1pt-wide phantom Settings window crashes in a re-entrant Update-Constraints-in-Window loop.
            EmptyView()
        }
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About Ping Warden") {
                    appDelegate.openAbout()
                }
            }
            // Declared here because SwiftUI rebuilds NSApp.mainMenu and drops inserted items.
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") {
                    appDelegate.checkForUpdates()
                }
            }
            PingWardenHelpCommands(appDelegate: appDelegate)
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") {
                    appDelegate.openSettings()
                }
                .keyboardShortcut(",", modifiers: .command)
            }
        }
    }
}

@MainActor
struct PingWardenHelpCommands: Commands {
    @ObservedObject var appDelegate: AppDelegate

    var body: some Commands {
        CommandGroup(replacing: .help) {
            Link("Ping Warden Help", destination: LicenseManager.documentationURL)
            Link("Troubleshooting", destination: LicenseManager.troubleshootingURL)
            Link("Ping Warden Website", destination: LicenseManager.websiteURL)
            Link("Report an Issue…", destination: AboutView.reportIssueURL)
            if let whatsNewVersion = appDelegate.whatsNewVersion {
                Divider()
                Button("What's New in \(whatsNewVersion)…") {
                    appDelegate.openWhatsNew()
                }
            }
        }
    }
}

@MainActor
class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate, SPUUpdaterDelegate, ObservableObject {
    private static let whatsNewMenuItemTag = 180

    private var updaterController: SPUStandardUpdaterController?
    private var updaterStartupError: Error?
    private var updaterHasStarted = false
    
    private var monitoringObserver: NSObjectProtocol?
    private var controlCenterObserver: NSObjectProtocol?
    private var dockIconObserver: NSObjectProtocol?
    private var gameModeObserver: NSObjectProtocol?
    private var menuMetricsObserver: NSObjectProtocol?
    private var windowObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var repairOfferActivationObserver: NSObjectProtocol?
    private var settingsShortcutMonitor: Any?
    private var statusItem: NSStatusItem?
    private var statusMenu: NSMenu?
    private var settingsWindow: NSWindow?
    private var aboutWindow: NSWindow?
    private var welcomeWindow: NSWindow?
    private var setupModel: OnboardingModel?
    private var setupWindowMeasure: ((NSSize) -> NSSize)?
    private var setupWindowObservation: AnyCancellable?
    private var licenseNoticeWindow: NSWindow?
    private var gameModeDetector: GameModeDetector?
    private var monitorStateObserverToken: UUID?
    private var protectionExperienceObservation: AnyCancellable?
    private var lastToggleTime: Date = .distantPast
    private let menuMetricsConsumerID = UUID()
    private var menuMetricsObserverToken: UUID?
    private var menuMetricsTimer: Timer?
    private var menuInterventionFeedToken: UUID?
    private var menuCurrentPingMs: Double?
    private var menuInterventionCount: Int?
    private var isStatusMenuOpen = false
    private let sessionCoordinator = ProtectedSessionCoordinator.shared
    private let protectionExperience = ProtectionExperienceCoordinator.shared
    private let settingsNavigation = SettingsNavigationModel()
    private var isTerminating = false
    private var launchReasonState = LaunchReasonState(signals: LaunchSignals())
    private var launchPresentationGate = LaunchPresentationGate()
    nonisolated private static let updateRelaunchMarkerKey = "UpdaterRelaunchRequestedAt"
    @Published private(set) var whatsNewVersion: String?

    func applicationDidFinishLaunching(_ notification: Notification) {
        log.info("Ping Warden launching...")

        // Read while the launch Apple event is still current.
        let launchEvent = NSAppleEventManager.shared().currentAppleEvent
        launchReasonState = LaunchReasonState(signals: LaunchSignals(
            launchedAsLoginItem: launchEvent?.eventID == kAEOpenApplication
                && launchEvent?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem,
            launchIsDefault: notification.userInfo?[NSApplication.launchIsDefaultUserInfoKey] as? Bool ?? true,
            arguments: ProcessInfo.processInfo.arguments,
            relaunchedByUpdater: consumeUpdateRelaunchMarker(),
            launchedByControlCenter: ControlCenterLaunchHandoff.consume(in: PingWardenPreferences.shared.defaults)
        ))
        log.info("Launch reason: \(String(describing: self.launchReasonState.reason), privacy: .public)")

        OnboardingPresenter.handler = { [weak self] mode in
            self?.showSetupWindow(mode: mode)
        }
        OnboardingPresenter.licenseActivationHandler = { [weak self] in
            self?.continueSetupAfterLicenseActivation()
        }
        sessionCoordinator.onSessionStateChanged = { [weak self] in
            self?.updateQuickActionMenuItems()
        }
        protectionExperience.controlRefreshHandler = { trigger in
            ControlCenterSupport.requestPingProtectionRefresh(trigger)
        }
        ControlCenterSupport.requestPingProtectionRefresh(.appLaunch)
        protectionExperience.repairOfferHandler = { [weak self] problem in
            self?.presentRepairOffer(for: problem) ?? false
        }

        protectionExperienceObservation = protectionExperience.objectWillChange.sink { [weak self] in
            // Published changes arrive before mutation; refresh on the next main-actor turn.
            Task { @MainActor in self?.updateMenuItem() }
        }

        CrashReporter.startIfEnabled()
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--sentry-test-event") {
            CrashReporter.sendDeliveryTestEvent()
        }
#endif

        for key in UserDefaults.standard.dictionaryRepresentation().keys {
            if key.contains("NSWindow Frame") && key.contains("Settings") && !key.contains("PingWardenSettings") {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }

        // Initialize monitoring before Sparkle so first-run UX can be gated on setup state.
        let monitor = PingWardenMonitor.shared
        monitor.telemetryHandler = { signal in CrashReporter.submit(signal) }

        LicenseManager.shared.establishGrandfatheringIfNeeded(helperEnabled: monitor.isHelperRegistered)
        LicenseManager.shared.onReverificationSettled = { [weak self] in
            Task { @MainActor in
                await self?.protectionExperience.handleLicenseReverification()
                self?.presentDueLicenseNotice()
            }
        }
        LicenseManager.shared.startPeriodicReverification()
        LicenseManager.shared.reverifyAtLaunchIfNeeded()

        switch ProtectionExperiencePolicy.launchIntentAction(
            persistentProtectionEnabled: PingWardenPreferences.shared.isMonitoringEnabled,
            licenseAllowsProtection: LicenseManager.shared.canEnableProtection,
            helperRegistered: monitor.isHelperRegistered
        ) {
        case .none:
            break
        case .clearIntentForLicense:
            log.info("Clearing persisted protection intent: license entitlement is gone")
            protectionExperience.noteLaunchLicenseGate()
        case .waitForSetup:
            log.info("Saved protection intent is waiting for helper setup")
            protectionExperience.noteSetupIncomplete()
        }

#if DEBUG
        let debugWindowPrefix = "--show-window="
        let debugWindowTarget = ProcessInfo.processInfo.arguments
            .first(where: { $0.hasPrefix(debugWindowPrefix) })
            .map { String($0.dropFirst(debugWindowPrefix.count)) }
#else
        let debugWindowTarget: String? = nil
#endif
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self else { return }
            self.presentDueLicenseNotice(allowBackground: true)
            if debugWindowTarget == nil {
                self.settleLaunchPresentation(.licenseNotice)
            }
        }

        updaterController = SPUStandardUpdaterController(
            startingUpdater: false,
            updaterDelegate: self,
            userDriverDelegate: nil
        )
        updaterController?.updater.clearFeedURLFromUserDefaults()
        if monitor.isHelperRegistered
            || !welcomePresentation.shouldPresentAutomatically(helperIsRegistered: monitor.isHelperRegistered) {
            _ = startUpdaterIfNeeded()
        } else {
            log.info("Deferring Sparkle updater start until the first-run introduction closes")
        }

        QuarantineHelper.showQuarantineHelpIfNeeded()

        updateDockIconVisibility()

        monitorStateObserverToken = monitor.addStateObserver { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.protectionExperience.refreshFromMonitor()
                self.updateMenuBarIcon()
                self.updateMenuItem()
                if PingWardenMonitor.shared.isHelperRegistered {
                    self.startUpdaterIfNeeded()
                }
            }
        }

        prepareWhatsNewOffer()

        let widgetAvailable = ControlCenterSupport.isAvailableForCurrentApp()
        if !InterfaceVisibilityPolicy.isMenuBarIconHidden(
            mode: PingWardenPreferences.shared.interfaceVisibilityMode,
            controlCenterAvailable: widgetAvailable
        ) {
            setupMenuBar()
        }

        if !monitor.isHelperRegistered {
            log.info("Helper setup is incomplete")
            if debugWindowTarget == nil {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    if self.welcomePresentation.shouldPresentAutomatically(
                        helperIsRegistered: PingWardenMonitor.shared.isHelperRegistered
                    ) {
                        self.showSetupWindow(mode: .firstRun)
                    }
                    self.settleLaunchPresentation(.welcome)
                }
            }
        } else {
            log.info("Helper already registered")
            handleMonitoringStateChange()

            monitor.confirmHelperResponds { [weak self] responds in
                Task { @MainActor in
                    guard let self else { return }
                    if !responds {
                        log.warning("Helper is registered but did not answer at launch")
                        self.protectionExperience.noteHelperNotResponding()
                    }
                    guard debugWindowTarget == nil else { return }
                    if !responds, self.welcomePresentation.shouldPresentAutomatically(helperIsRegistered: false) {
                        self.showSetupWindow(mode: .firstRun)
                    }
                    self.settleLaunchPresentation(.welcome)
                }
            }
        }

#if DEBUG
        if let debugWindowTarget {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                self.showDebugWindow(named: debugWindowTarget)
            }
        }
#endif

        if PingWardenPreferences.shared.gameModeAutoDetect {
            setupGameModeDetector()
        }

        monitoringObserver = DistributedNotificationCenter.default().addObserver(
            forName: .awdlMonitoringStateChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleExternalMonitoringStateChange()
            }
        }

        controlCenterObserver = NotificationCenter.default.addObserver(
            forName: .controlCenterModeChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleControlCenterModeChange()
            }
        }

        dockIconObserver = NotificationCenter.default.addObserver(
            forName: .dockIconVisibilityChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.updateDockIconVisibility()
            }
        }

        gameModeObserver = NotificationCenter.default.addObserver(
            forName: .gameModeAutoDetectChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleGameModeAutoDetectChange()
            }
        }

        menuMetricsObserver = NotificationCenter.default.addObserver(
            forName: .menuDropdownMetricsChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleMenuMetricsPreferenceChange()
            }
        }

        handleMenuMetricsPreferenceChange()
        ensureApplicationMenuItems()
        installSettingsShortcutMonitor()
        installSettingsSectionObserver()

        windowObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.updateDockIconVisibility()
            }
        }

        // Timers do not fire during sleep, and the helper can restart while the Mac sleeps.
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                await self.protectionExperience.handleSystemWake()
                self.updateMenuBarIcon()
                self.updateMenuItem()
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                self.protectionExperience.confirmHelperAfterWake()
            }
        }
        repairOfferActivationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.protectionExperience.retryPendingRepairOffer() }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let waiting = protectionExperience.prepareForTermination {
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return waiting ? .terminateLater : .terminateNow
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            openSettings()
        }
        return true
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        ensureApplicationMenuItems()
        presentDueLicenseNotice()
    }

    func applicationWillTerminate(_ notification: Notification) {
        log.info("Ping Warden terminating...")
        isTerminating = true

        // Recorded on this thread, not through a main-queue hop, so it is stored before the process exits.
        PingWardenMonitor.shared.flushHeldTelemetry { CrashReporter.record($0) }

        gameModeDetector?.stop()
        protectionExperience.finishForTermination()
        protectionExperienceObservation = nil

        if let token = monitorStateObserverToken {
            PingWardenMonitor.shared.removeStateObserver(token)
            monitorStateObserverToken = nil
        }

        if let observer = monitoringObserver {
            DistributedNotificationCenter.default().removeObserver(observer)
        }
        if let observer = controlCenterObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = dockIconObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = gameModeObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = menuMetricsObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = windowObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        if let observer = repairOfferActivationObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let settingsShortcutMonitor {
            NSEvent.removeMonitor(settingsShortcutMonitor)
            self.settingsShortcutMonitor = nil
        }

        menuMetricsTimer?.invalidate()
        menuMetricsTimer = nil
        PingMonitor.shared.stop(consumerID: menuMetricsConsumerID)
        if let menuMetricsObserverToken {
            PingMonitor.shared.removeObserver(menuMetricsObserverToken)
            self.menuMetricsObserverToken = nil
        }
        if let menuInterventionFeedToken {
            InterventionCountFeed.shared.unsubscribe(menuInterventionFeedToken)
            self.menuInterventionFeedToken = nil
        }
    }

    private func updateDockIconVisibility() {
        let settingsVisible = settingsWindow?.isVisible ?? false
        let aboutVisible = aboutWindow?.isVisible ?? false
        let welcomeVisible = welcomeWindow?.isVisible ?? false
        let licenseNoticeVisible = licenseNoticeWindow?.isVisible ?? false

        let dockIconShown = InterfaceVisibilityPolicy.isDockIconShown(
            mode: PingWardenPreferences.shared.interfaceVisibilityMode,
            showDockIconPreference: PingWardenPreferences.shared.showDockIcon,
            controlCenterAvailable: ControlCenterSupport.isAvailableForCurrentApp()
        )

        if dockIconShown || settingsVisible || aboutVisible || welcomeVisible || licenseNoticeVisible {
            NSApp.setActivationPolicy(.regular)
            ensureApplicationMenuItems()
        } else {
            NSApp.setActivationPolicy(.accessory)
        }
    }

    // MARK: - NSWindowDelegate

    func windowDidChangeScreen(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === welcomeWindow else { return }
        fitSetupWindow(animate: false)
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }

        if window === settingsWindow || window === aboutWindow || window === welcomeWindow || window === licenseNoticeWindow {
            if window === settingsWindow {
                settingsWindow = nil
            }
            if window === aboutWindow {
                aboutWindow = nil
            }
            if window === welcomeWindow {
                welcomeWindow = nil
                setupWindowObservation = nil
                setupWindowMeasure = nil
                setupModel?.windowWillClose()
                setupModel = nil
                _ = startUpdaterIfNeeded()
            }
            if window === licenseNoticeWindow {
                licenseNoticeWindow = nil
            }
            DispatchQueue.main.async { [weak self] in
                self?.updateDockIconVisibility()
            }
        }
    }

    private func setupGameModeDetector() {
        gameModeDetector = GameModeDetector()
        gameModeDetector?.onGameModeChange = { [weak self] isActive in
            self?.handleGameModeStateChange(isActive: isActive)
        }
        gameModeDetector?.start()
        log.info("Game Mode detector started")
    }

    private func handleGameModeAutoDetectChange() {
        if PingWardenPreferences.shared.gameModeAutoDetect {
            gameModeDetector?.stop()
            setupGameModeDetector()
        } else {
            gameModeDetector?.stop()
            gameModeDetector = nil
            log.info("Game Mode detector stopped")
        }
    }

    private func handleGameModeStateChange(isActive: Bool) {
        log.info("Game Mode state changed: \(isActive)")
        Task { @MainActor in
            await protectionExperience.setGameModeActive(isActive)
            updateMenuItem()
            if !isActive { protectionExperience.retryPendingRepairOffer() }
        }
    }

    // MARK: - Setup Window

    private var welcomePresentation: WelcomePresentationState {
        WelcomePresentationState(defaults: PingWardenPreferences.shared.defaults)
    }

    private func showSetupWindow(mode: OnboardingMode) {
        if let welcomeWindow, let setupModel {
            if setupModel.mode != mode {
                setupModel.restart(mode: mode)
            }
            NSApp.setActivationPolicy(.regular)
            welcomeWindow.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let model = OnboardingModel(mode: mode)
        model.actions = OnboardingModel.Actions(
            openDashboard: { [weak self] in
                self?.closeSetupWindow()
                self?.openDashboard()
            },
            close: { [weak self] in
                self?.closeSetupWindow()
            },
            bringToFront: { [weak self] in
                guard let window = self?.welcomeWindow else { return }
                window.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
            }
        )
        presentSetupWindow(model: model)
    }

    private func continueSetupAfterLicenseActivation() {
        PingWardenMonitor.shared.refreshHelperStatus()
        let openWindow = setupModel.map {
            LicenseActivationFollowUp.OpenWindow(mode: $0.mode, step: $0.step)
        }
        let followUp = LicenseActivationFollowUp.decide(
            canEnableProtection: LicenseManager.shared.canEnableProtection,
            helperStatus: OnboardingModel.liveStatus(),
            helperResponding: !protectionExperience.shouldOfferHelperRepair,
            openWindow: welcomeWindow == nil ? nil : openWindow
        )
        log.info("License activated; setup follow-up: \(String(describing: followUp), privacy: .public)")
        switch followUp {
        case .none:
            return
        case .turnProtectionOn:
            Task { await turnOnProtectionAfterLicense(repairsSilentHelper: true) }
        case .openApproval:
            showSetupWindow(mode: .finishSetup)
        case .showApprovalInOpenWindow:
            setupModel?.showApprovalAfterLicense()
            bringSetupWindowForward()
        case .bringOpenWindowForward:
            if setupModel?.mode == .repair {
                setupModel?.turnsProtectionOnWhenRepaired = true
            }
            bringSetupWindowForward()
        case .repairHelper:
            Task { await repairHelperAfterLicense() }
        }
    }

    private func turnOnProtectionAfterLicense(repairsSilentHelper: Bool) async {
        let decision = await protectionExperience.turnOnProtectionAfterLicenseActivation()
        updateMenuItem()
        guard decision == .turnOn, repairsSilentHelper,
              !protectionExperience.isTerminating,
              !PingWardenMonitor.shared.isMonitoringActive,
              protectionExperience.shouldOfferHelperRepair,
              OnboardingModel.liveStatus() == .enabled else { return }
        log.info("Protection did not turn on after license activation; the helper is silent, so Repair follows")
        if let setupModel, welcomeWindow != nil,
           setupModel.mode == .repair || setupModel.step == .approve {
            if setupModel.mode == .repair { setupModel.turnsProtectionOnWhenRepaired = true }
            bringSetupWindowForward()
            return
        }
        await repairHelperAfterLicense()
    }

    private func repairHelperAfterLicense() async {
        let check = await protectionExperience.checkHelperForRepair()
        guard !protectionExperience.isTerminating else { return }
        switch check {
        case .needsApproval:
            showSetupWindow(mode: .repair)
            setupModel?.showRepairAfterLicense()
        case .finished(let report):
            if report.title == RepairResultCopy.successTitle {
                await turnOnProtectionAfterLicense(repairsSilentHelper: false)
                return
            }
            updateMenuItem()
            let result = NSAlert()
            result.messageText = report.title
            result.informativeText = report.message
            result.alertStyle = .informational
            result.addButton(withTitle: "OK")
            result.runModal()
        }
    }

    private func bringSetupWindowForward() {
        guard let welcomeWindow else { return }
        NSApp.setActivationPolicy(.regular)
        welcomeWindow.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func presentSetupWindow(model: OnboardingModel) {
        let setupView = OnboardingView(model: model)
#if DEBUG
        var rootView = AnyView(setupView)
        if ProcessInfo.processInfo.arguments.contains("--welcome-large-text") {
            rootView = AnyView(rootView.environment(\.dynamicTypeSize, .accessibility5))
        }
        if ProcessInfo.processInfo.arguments.contains("--welcome-dark") {
            rootView = AnyView(rootView.preferredColorScheme(.dark))
        }
        let hostingController = NSHostingController(rootView: rootView)
#else
        let hostingController = NSHostingController(rootView: setupView)
#endif
        // The window owns its size: following the controller's preferred size crashed on short displays.
        hostingController.sizingOptions = []
        setupWindowMeasure = { [weak hostingController] proposal in
            hostingController?.sizeThatFits(in: proposal) ?? proposal
        }
        let initialSize = NSSize(width: OnboardingView.width, height: OnboardingView.minimumContentHeight)
        hostingController.view.frame = NSRect(origin: .zero, size: initialSize)

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: initialSize),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = hostingController
        window.title = model.mode == .repair ? "Repair Ping Warden's Helper" : "Set Up Ping Warden"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.backgroundColor = .clear
        window.isReleasedWhenClosed = false
        window.delegate = self

        welcomeWindow = window
        setupModel = model
        fitSetupWindow(animate: false)
        window.center()
        // Fit after the change lands, outside any layout pass.
        setupWindowObservation = model.objectWillChange.sink { [weak self] in
            Task { @MainActor in self?.fitSetupWindow(animate: true) }
        }
        CrashReporter.record(.breadcrumb(.setupWindowOpened))

        NSApp.setActivationPolicy(.regular)

        window.makeKeyAndOrderFront(nil)
        welcomePresentation.markPresented()
        NSApp.activate(ignoringOtherApps: true)
        ensureApplicationMenuItems()
    }

    private func fitSetupWindow(animate: Bool) {
        guard let window = welcomeWindow, let measure = setupWindowMeasure,
              let screen = window.screen ?? NSScreen.main else { return }
        let visible = screen.visibleFrame
        let available = window.contentRect(forFrameRect: visible).height
        let fitting = measure(NSSize(width: OnboardingView.width, height: available))
        let contentSize = NSSize(width: OnboardingView.width, height: min(ceil(fitting.height), available))
        var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: contentSize))
        guard frame.size != window.frame.size else { return }
        frame.origin.x = window.frame.minX
        frame.origin.y = window.frame.maxY - frame.height
        frame.origin.y = min(max(frame.minY, visible.minY), visible.maxY - frame.height)
        let animates = animate && window.isVisible
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        window.setFrame(frame, display: true, animate: animates)
    }

    private func closeSetupWindow() {
        setupWindowObservation = nil
        setupWindowMeasure = nil
        welcomeWindow?.close()
        welcomeWindow = nil
        setupModel?.windowWillClose()
        setupModel = nil
        updateDockIconVisibility()
    }

    private func runHelperRepairCheck() async -> HelperTestReport? {
        switch await protectionExperience.checkHelperForRepair() {
        case .finished(let report):
            return report
        case .needsApproval:
            guard !protectionExperience.isTerminating else { return nil }
            showSetupWindow(mode: .repair)
            return nil
        }
    }

    // MARK: - License Transition Notice

    private func presentDueLicenseNotice(allowBackground: Bool = false) {
        let license = LicenseManager.shared
        guard !isTerminating else { return }
        guard license.isGrandfathered else {
            if licenseNoticeWindow != nil { closeLicenseNoticeWindow() }
            return
        }
        guard licenseNoticeWindow == nil, welcomeWindow?.isVisible != true,
              !isStatusMenuOpen, !protectionExperience.gameModeActive,
              sessionCoordinator.phase == .idle, !license.isVerifying,
              license.storedLicenseKey == nil,
              allowBackground || NSApp.isActive else { return }
        let isReminder = license.transitionNoticeShown
        guard !isReminder || license.transitionReminderIsDue else { return }
        showLicenseTransitionNotice(isReminder: isReminder)
    }

    private func showLicenseTransitionNotice(isReminder: Bool) {
        guard licenseNoticeWindow == nil,
              LicenseManager.shared.isGrandfathered else { return }

        let view = LicenseTransitionNoticeView(
            isReminder: isReminder,
            onOpenLicenseSettings: { [weak self] in
                self?.closeLicenseNoticeWindow()
                self?.settingsNavigation.selectedSection = .license
                self?.openSettings()
            },
            onDismiss: { [weak self] in
                self?.closeLicenseNoticeWindow()
            }
        )

        let hostingController = NSHostingController(rootView: view)
        hostingController.sizingOptions = []
        hostingController.view.frame = NSRect(origin: .zero, size: LicenseTransitionNoticeView.contentSize)

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: LicenseTransitionNoticeView.contentSize),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = hostingController
        window.title = isReminder ? "Keep Ping Protection After Your Transition" : "Ping Warden License Transition"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.backgroundColor = .clear
        window.center()
        window.isReleasedWhenClosed = false
        window.delegate = self

        licenseNoticeWindow = window
        LicenseManager.shared.recordTransitionNoticePresented()
        CrashReporter.record(.breadcrumb(.licenseNoticeWindowOpened))

        NSApp.setActivationPolicy(.regular)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        ensureApplicationMenuItems()
    }

    private func closeLicenseNoticeWindow() {
        licenseNoticeWindow?.close()
        licenseNoticeWindow = nil
        updateDockIconVisibility()
    }

#if DEBUG
    private func showDebugWindow(named name: String) {
        switch name {
        case "dashboard":
            settingsNavigation.selectedSection = .dashboard
            openSettings()
        case "general":
            settingsNavigation.selectedSection = .general
            openSettings()
        case "automation":
            settingsNavigation.selectedSection = .automation
            openSettings()
        case "targets":
            settingsNavigation.selectedSection = .targets
            openSettings()
        case "license":
            settingsNavigation.selectedSection = .license
            openSettings()
        case "advanced":
            settingsNavigation.selectedSection = .advanced
            openSettings()
        case "about":
            showAbout()
        case let name where name.hasPrefix("onboarding-"):
            if let model = OnboardingModel.previewModel(named: String(name.dropFirst("onboarding-".count))) {
                model.actions.close = { [weak self] in self?.closeSetupWindow() }
                presentSetupWindow(model: model)
            } else {
                log.error("Unknown onboarding preview: \(name, privacy: .public)")
            }
        default:
            log.error("Unknown debug window target: \(name, privacy: .public)")
        }
    }
#endif

    // MARK: - Menu Bar

    private func setupMenuBar() {
        log.debug("Setting up menu bar")

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        guard statusItem?.button != nil else {
            log.error("Failed to create status item button")
            return
        }

        updateMenuBarIcon()
        statusMenu = NSMenu()
        statusMenu?.delegate = self
        // With autoenablesItems on, AppKit re-enables any item whose target responds to its action.
        statusMenu?.autoenablesItems = false

        let statusMenuItem = NSMenuItem(title: "Status: Checking…", action: nil, keyEquivalent: "")
        statusMenuItem.tag = 100
        statusMenuItem.isEnabled = false
        statusMenu?.addItem(statusMenuItem)

        let pingMenuItem = NSMenuItem(title: "Current Ping: --", action: nil, keyEquivalent: "")
        pingMenuItem.tag = 101
        pingMenuItem.isEnabled = false
        statusMenu?.addItem(pingMenuItem)

        let interventionsMenuItem = NSMenuItem(title: "Intervention Attempts: --", action: nil, keyEquivalent: "")
        interventionsMenuItem.tag = 102
        interventionsMenuItem.isEnabled = false
        statusMenu?.addItem(interventionsMenuItem)

        let showMetricsItem = NSMenuItem(
            title: "Show Live Metrics in Menu",
            action: #selector(toggleMenuDropdownMetrics),
            keyEquivalent: ""
        )
        showMetricsItem.tag = 160
        showMetricsItem.target = self
        showMetricsItem.image = menuSymbol("speedometer")
        statusMenu?.addItem(showMetricsItem)

        statusMenu?.addItem(NSMenuItem.separator())

        let dashboardItem = NSMenuItem(
            title: "Open Dashboard…",
            action: #selector(openDashboard),
            keyEquivalent: ""
        )
        dashboardItem.target = self
        dashboardItem.image = menuSymbol("chart.xyaxis.line")
        statusMenu?.addItem(dashboardItem)
        statusMenu?.addItem(NSMenuItem.separator())

        let initialPresentation = protectionExperience.menuPresentation()
        let toggleItem = NSMenuItem(
            title: initialPresentation.protectionTitle,
            action: #selector(toggleMonitoring),
            keyEquivalent: ""
        )
        toggleItem.target = self
        toggleItem.tag = 140
        toggleItem.image = protectionMenuImage()
        statusMenu?.addItem(toggleItem)

        let repairItem = NSMenuItem(
            title: "Repair Helper…",
            action: #selector(repairHelperFromMenu),
            keyEquivalent: ""
        )
        repairItem.target = self
        repairItem.tag = 141
        repairItem.image = menuSymbol("wrench.and.screwdriver")
        repairItem.toolTip = RepairResultCopy.accessibilityHint
        statusMenu?.addItem(repairItem)

        let pauseItem = NSMenuItem(
            title: initialPresentation.pauseTitle ?? "Pause for 10 Minutes",
            action: #selector(toggleQuickPause),
            keyEquivalent: ""
        )
        pauseItem.target = self
        pauseItem.image = menuSymbol("pause.circle")
        pauseItem.tag = 150
        statusMenu?.addItem(pauseItem)

        statusMenu?.addItem(NSMenuItem.separator())

        updateStatusMenuItem()
        updateMenuMetricsMenuItems()
        updateQuickActionMenuItems()
        handleMenuMetricsPreferenceChange()

        let settingsItem = NSMenuItem(
            title: "Settings…",
            action: #selector(openSettings),
            keyEquivalent: ","
        )
        settingsItem.target = self
        settingsItem.image = menuSymbol("gearshape")
        statusMenu?.addItem(settingsItem)

        if let whatsNewVersion {
            let whatsNewItem = NSMenuItem(
                title: "What's New in \(whatsNewVersion)…",
                action: #selector(openWhatsNew),
                keyEquivalent: ""
            )
            whatsNewItem.target = self
            whatsNewItem.tag = Self.whatsNewMenuItemTag
            whatsNewItem.image = menuSymbol("sparkles")
            statusMenu?.addItem(whatsNewItem)
        }

        let updateItem = NSMenuItem(
            title: "Check for Updates…",
            action: #selector(checkForUpdates),
            keyEquivalent: ""
        )
        updateItem.target = self
        updateItem.image = menuSymbol("arrow.trianglehead.2.clockwise.rotate.90")
        statusMenu?.addItem(updateItem)

        let helpItem = NSMenuItem(title: "Help and Documentation", action: #selector(openDocumentation), keyEquivalent: "")
        helpItem.target = self
        helpItem.image = menuSymbol("questionmark.circle")
        statusMenu?.addItem(helpItem)

        let aboutItem = NSMenuItem(
            title: "About Ping Warden",
            action: #selector(showAbout),
            keyEquivalent: ""
        )
        aboutItem.target = self
        aboutItem.image = menuSymbol("info.circle")
        statusMenu?.addItem(aboutItem)

        let licenseItem = NSMenuItem(
            title: "Buy a License…",
            action: #selector(openLicenseSettings),
            keyEquivalent: ""
        )
        licenseItem.target = self
        licenseItem.tag = 170
        licenseItem.image = menuSymbol("checkmark.seal")
        licenseItem.isHidden = LicenseManager.shared.hasValidPaidLicense
        statusMenu?.addItem(licenseItem)

        statusMenu?.addItem(NSMenuItem.separator())

        let quitItem = NSMenuItem(
            title: "Quit Ping Warden",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        quitItem.image = menuSymbol("xmark.square")
        statusMenu?.addItem(quitItem)

        self.statusItem?.menu = statusMenu
    }

    private func menuSymbol(_ symbolName: String, accessibilityDescription: String? = nil) -> NSImage? {
        let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: accessibilityDescription)
        image?.isTemplate = true
        return image
    }

    private func protectionMenuImage() -> NSImage? {
        let isMonitoring = PingWardenMonitor.shared.isMonitoringActive
        let symbolName = isMonitoring ? "antenna.radiowaves.left.and.right.slash" : "antenna.radiowaves.left.and.right"
        let description = isMonitoring ? "Turn Off Ping Protection" : "Turn On Ping Protection"
        return menuSymbol(symbolName, accessibilityDescription: description)
    }

    private func removeMenuBar() {
        if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
            statusMenu = nil
        }
        stopMenuMetricsMonitoring()
    }

    func recordLaunchReason(_ reason: LaunchReason) {
        launchReasonState.record(reason)
    }

    private func settleLaunchPresentation(_ step: LaunchPresentationGate.Step) {
        guard launchPresentationGate.settle(step) else { return }
        openSettingsIfNoVisibleEntryPoint()
    }

    private func openSettingsIfNoVisibleEntryPoint() {
        let preferences = PingWardenPreferences.shared
        guard InterfaceVisibilityPolicy.shouldOpenSettingsAtLaunch(
            mode: preferences.interfaceVisibilityMode,
            controlCenterAvailable: ControlCenterSupport.isAvailableForCurrentApp(),
            showDockIconPreference: preferences.showDockIcon,
            launchReason: launchReasonState.reason,
            welcomeVisible: welcomeWindow?.isVisible ?? false,
            licenseNoticeVisible: licenseNoticeWindow?.isVisible ?? false
        ) else { return }
        log.info("Control Center Only has no app icon; opening Settings for a direct launch")
        openSettings()
    }

    private func consumeUpdateRelaunchMarker() -> Bool {
        let defaults = UserDefaults.standard
        let timestamp = defaults.double(forKey: Self.updateRelaunchMarkerKey)
        guard timestamp > 0 else { return false }
        defaults.removeObject(forKey: Self.updateRelaunchMarkerKey)
        return InterfaceVisibilityPolicy.isUpdateRelaunchMarkerFresh(
            markedAt: Date(timeIntervalSince1970: timestamp),
            now: Date()
        )
    }

    @objc func openSettings() {
        log.info("openSettings called")
        NSApp.setActivationPolicy(.regular)
        showSettingsWindow()
        NSApp.activate(ignoringOtherApps: true)
        ensureApplicationMenuItems()
    }

    @objc private func openDashboard() {
        settingsNavigation.selectedSection = .dashboard
        openSettings()
        growSettingsWindowForDashboard()
    }

    private func growSettingsWindowForDashboard() {
        guard let window = settingsWindow, let screen = window.screen ?? NSScreen.main else { return }
        let target: CGFloat = 780
        guard window.frame.height < target else { return }
        let visible = screen.visibleFrame
        var frame = window.frame
        frame.size.height = min(target, visible.height)
        frame.origin.y = max(visible.minY, min(frame.origin.y, visible.maxY - frame.height))
        window.setFrame(frame, display: true, animate: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    @objc func openAbout() {
        showAbout()
    }

    private func installSettingsSectionObserver() {
        NotificationCenter.default.addObserver(
            forName: .pingWardenOpenSettingsSection,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let raw = notification.userInfo?["section"] as? String else { return }
            Task { @MainActor [weak self] in
                guard let self,
                      let section = SettingsSection(rawValue: raw) else { return }
                self.settingsNavigation.selectedSection = section
                self.openSettings()
            }
        }
    }

    private func installSettingsShortcutMonitor() {
        settingsShortcutMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.modifierFlags.intersection(.deviceIndependentFlagsMask).contains(.command),
                  event.charactersIgnoringModifiers == "," else {
                return event
            }

            self?.openSettings()
            return nil
        }
    }

    private func showSettingsWindow() {
        if let settingsWindow {
            if settingsWindow.isMiniaturized {
                settingsWindow.deminiaturize(nil)
            }
            settingsWindow.makeKeyAndOrderFront(nil)
            updateDockIconVisibility()
            return
        }

        let settingsView = SettingsView(
            navigationModel: settingsNavigation,
            onCheckForUpdates: { [weak self] in
                self?.checkForUpdates()
            }
        )
        let hostingController = NSHostingController(rootView: settingsView)
        // With the default .standardBounds the controller re-measured the whole layout on every dashboard sample.
        hostingController.sizingOptions = []
        let defaultSize = NSSize(width: 900, height: 780)
#if DEBUG
        let usesDebugMinimumSize = ProcessInfo.processInfo.arguments.contains("--settings-min-size")
        let initialSize = usesDebugMinimumSize
            ? NSSize(width: 760, height: 520)
            : defaultSize
#else
        let usesDebugMinimumSize = false
        let initialSize = defaultSize
#endif
        hostingController.view.frame = NSRect(origin: .zero, size: initialSize)

        if #available(macOS 14.0, *) {
            hostingController.sceneBridgingOptions = .all
        }

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: initialSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.identifier = NSUserInterfaceItemIdentifier("settings")
        window.title = "Settings"
        window.contentViewController = hostingController
        window.minSize = NSSize(width: 760, height: 520)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.toolbarStyle = .unified
        window.titlebarAppearsTransparent = false
        window.toolbar?.showsBaselineSeparator = false
        // Center first: setFrameAutosaveName restores any saved frame.
        window.center()
        if !usesDebugMinimumSize {
            window.setFrameAutosaveName("PingWardenSettings")
        }

        settingsWindow = window
        CrashReporter.record(.breadcrumb(.settingsWindowOpened))
        window.makeKeyAndOrderFront(nil)
        updateDockIconVisibility()
    }

    @objc private func showAbout() {
        if let window = aboutWindow, window.isVisible {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            ensureApplicationMenuItems()
            return
        }

        let aboutView = AboutView()
        let hostingController = NSHostingController(rootView: aboutView)
        // The window owns its size: taking its frame from the hosting view's constraints raised AppKit's fatal "more Update Constraints in Window passes than there are views".
        hostingController.sizingOptions = []
        let initialSize = NSSize(width: 420, height: 480)
        hostingController.view.frame = NSRect(origin: .zero, size: initialSize)

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: initialSize),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = hostingController
        window.title = "About Ping Warden"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.minSize = NSSize(width: 380, height: 420)
        window.backgroundColor = .clear
        window.center()
        window.isReleasedWhenClosed = false
        window.delegate = self

        aboutWindow = window
        CrashReporter.record(.breadcrumb(.aboutWindowOpened))

        NSApp.setActivationPolicy(.regular)
        
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        ensureApplicationMenuItems()
    }

    @objc private func openDocumentation() {
        NSWorkspace.shared.open(LicenseManager.documentationURL)
    }

    // MARK: - What's New

    private func prepareWhatsNewOffer() {
        guard let currentVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String else {
            log.warning("Bundle has no CFBundleShortVersionString; skipping What's New")
            return
        }
        let preferences = PingWardenPreferences.shared
        guard let lastSeenVersion = preferences.lastSeenWhatsNewVersion else {
            preferences.lastSeenWhatsNewVersion = currentVersion
            return
        }
        guard WhatsNewPolicy.shouldOffer(lastSeenVersion: lastSeenVersion, currentVersion: currentVersion) else {
            return
        }
        log.info("Offering What's New for \(currentVersion, privacy: .public); last seen \(lastSeenVersion, privacy: .public)")
        whatsNewVersion = currentVersion
    }

    @objc func openWhatsNew() {
        guard let version = whatsNewVersion else { return }
        if let url = WhatsNewPolicy.releaseNotesURL(for: version) {
            NSWorkspace.shared.open(url)
        } else {
            log.error("No release notes URL for version \(version, privacy: .public)")
        }
        PingWardenPreferences.shared.lastSeenWhatsNewVersion = version
        whatsNewVersion = nil
        if let menu = statusMenu,
           let item = menu.items.first(where: { $0.tag == Self.whatsNewMenuItemTag }) {
            menu.removeItem(item)
        }
    }

    @objc private func openLicenseSettings() {
        settingsNavigation.selectedSection = .license
        openSettings()
    }

    @objc func checkForUpdates() {
        guard startUpdaterIfNeeded() else {
            presentUpdaterStartFailureAlert()
            return
        }

        if let activeFeedURL = updaterController?.updater.feedURL?.absoluteString {
            log.info("Checking Sparkle updates from feed: \(activeFeedURL, privacy: .public)")
        }
        
        updaterController?.updater.checkForUpdates()
    }

    @discardableResult
    private func startUpdaterIfNeeded() -> Bool {
        guard let updater = updaterController?.updater else {
            return false
        }

        if updaterHasStarted {
            return true
        }

        do {
            try updater.start()
            updaterHasStarted = true
            updaterStartupError = nil
            return true
        } catch {
            updaterStartupError = error
            log.error("Sparkle updater failed to start: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    private func ensureApplicationMenuItems() {
        guard NSApp.activationPolicy() == .regular,
              let mainMenu = NSApp.mainMenu,
              let appMenu = mainMenu.items.first?.submenu else {
            return
        }

        if let aboutItem = appMenu.items.first(where: { $0.title.hasPrefix("About ") }) {
            aboutItem.target = self
            aboutItem.action = #selector(showAbout)
        }

        if let settingsItem = appMenu.items.first(where: { $0.keyEquivalent == "," || $0.title == "Settings…" }) {
            settingsItem.title = "Settings…"
            settingsItem.target = self
            settingsItem.action = #selector(openSettings)
            settingsItem.keyEquivalent = ","
        } else if let aboutIndex = appMenu.items.firstIndex(where: { $0.title.hasPrefix("About ") }) {
            let settingsItem = NSMenuItem(
                title: "Settings…",
                action: #selector(openSettings),
                keyEquivalent: ","
            )
            settingsItem.target = self
            appMenu.insertItem(settingsItem, at: aboutIndex + 1)
        }
    }

    private func presentUpdaterStartFailureAlert() {
        let alert = NSAlert()
        alert.messageText = "Unable to Check for Updates"
        let errorText: String
        if let startupError = updaterStartupError as NSError? {
            errorText = "\(startupError.domain) \(startupError.code): \(startupError.localizedDescription)"
        } else {
            errorText = "The updater did not provide an error message."
        }
        alert.informativeText = "Ping Warden could not start its updater. You can retry, open the latest release in your browser, or copy the error for troubleshooting.\n\n\(errorText)"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Retry")
        alert.addButton(withTitle: "Download Latest Release")
        alert.addButton(withTitle: "Copy Error")
        alert.addButton(withTitle: "Cancel")

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            if startUpdaterIfNeeded() {
                updaterController?.updater.checkForUpdates()
            }
        case .alertSecondButtonReturn:
            if let releasesURL = URL(string: "https://github.com/oliverames/ping-warden/releases/latest") {
                NSWorkspace.shared.open(releasesURL)
            }
        case .alertThirdButtonReturn:
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(errorText, forType: .string)
        default:
            break
        }
    }

    nonisolated func feedURLString(for updater: SPUUpdater) -> String? {
        guard PingWardenPreferences.shared.betaChannelEnabled else {
            return nil
        }
        return "https://oliverames.github.io/ping-warden/appcast-beta.xml"
    }

    nonisolated func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: AppDelegate.updateRelaunchMarkerKey)
    }

    nonisolated func updater(_ updater: SPUUpdater, didAbortWithError error: any Error) {
        let nsError = error as NSError
        log.error("Sparkle update cycle aborted: [\(nsError.domain, privacy: .public):\(nsError.code)] \(nsError.localizedDescription, privacy: .public)")
    }
    
    nonisolated func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        if let error {
            let nsError = error as NSError
            log.error("Sparkle update cycle finished with error for \(String(describing: updateCheck), privacy: .public): [\(nsError.domain, privacy: .public):\(nsError.code)] \(nsError.localizedDescription, privacy: .public)")
        } else {
            log.info("Sparkle update cycle finished successfully for \(String(describing: updateCheck), privacy: .public)")
        }
    }

    private func updateMenuBarIcon() {
        guard let button = statusItem?.button else { return }

        let isMonitoring = PingWardenMonitor.shared.isMonitoringActive
        let symbolName = isMonitoring ? "antenna.radiowaves.left.and.right.slash" : "antenna.radiowaves.left.and.right"
        let accessibilityDesc = isMonitoring ? "Ping Warden: Protected" : "Ping Warden: Not Protected"
        let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: accessibilityDesc)
        image?.isTemplate = true

        button.image = image
        button.toolTip = isMonitoring ? "Ping Protection: Active" : "Ping Protection: Inactive"

        button.setAccessibilityLabel(accessibilityDesc)
        button.setAccessibilityRole(.button)
    }

    private func updateMenuItem() {
        guard let menu = statusMenu else { return }

        let presentation = protectionExperience.menuPresentation()
        if let toggleItem = menu.items.first(where: { $0.tag == 140 }) {
            toggleItem.title = presentation.protectionTitle
            toggleItem.image = protectionMenuImage()
            toggleItem.isEnabled = presentation.protectionActionEnabled
        }

        updateStatusMenuItem()
        updateMenuMetricsMenuItems()
        updateQuickActionMenuItems()
    }

    private func updateMenuMetricsMenuItems() {
        guard let menu = statusMenu else { return }

        let showMetrics = PingWardenPreferences.shared.showMenuDropdownMetrics

        if let toggleItem = menu.items.first(where: { $0.tag == 160 }) {
            toggleItem.state = showMetrics ? .on : .off
        }

        if let pingItem = menu.items.first(where: { $0.tag == 101 }) {
            pingItem.isHidden = !showMetrics
            if let ping = menuCurrentPingMs {
                pingItem.title = String(format: "Current Ping: %.0f ms", ping)
            } else {
                pingItem.title = "Current Ping: --"
            }
        }

        if let interventionsItem = menu.items.first(where: { $0.tag == 102 }) {
            interventionsItem.isHidden = !showMetrics
            if let count = menuInterventionCount {
                interventionsItem.title = "Intervention Attempts: \(count)"
            } else {
                interventionsItem.title = "Intervention Attempts: --"
            }
        }
    }

    private func updateQuickActionMenuItems() {
        guard let menu = statusMenu else { return }

        let presentation = protectionExperience.menuPresentation()
        if let repairItem = menu.items.first(where: { $0.tag == 141 }) {
            repairItem.isHidden = !protectionExperience.shouldOfferHelperRepair
            repairItem.title = protectionExperience.isRepairingHelper ? "Repairing Helper…" : "Repair Helper…"
            repairItem.isEnabled = protectionExperience.canRepairHelper
        }
        if let pauseItem = menu.items.first(where: { $0.tag == 150 }) {
            pauseItem.isHidden = presentation.pauseTitle == nil
            pauseItem.title = presentation.pauseTitle ?? "Pause for 10 Minutes"
            pauseItem.isEnabled = presentation.pauseActionEnabled
            pauseItem.image = menuSymbol(
                presentation.pauseTitle?.hasPrefix("Resume") == true
                    ? "play.circle"
                    : "pause.circle"
            )
        }

    }

    private func updateStatusMenuItem() {
        guard let menu = statusMenu,
              let statusItem = menu.items.first(where: { $0.tag == 100 }) else { return }

        statusItem.title = protectionExperience.menuPresentation().statusTitle
    }

    func menuWillOpen(_ menu: NSMenu) {
        menu.items.first(where: { $0.tag == 170 })?.isHidden = LicenseManager.shared.hasValidPaidLicense
        guard menu === statusMenu else { return }
        isStatusMenuOpen = true
        syncMenuMetricsTargetIfNeeded()
        updateMenuItem()
        if PingWardenPreferences.shared.showMenuDropdownMetrics {
            startMenuMetricsMonitoring()
        }
    }

    func menuDidClose(_ menu: NSMenu) {
        guard menu === statusMenu else { return }
        isStatusMenuOpen = false
        DispatchQueue.main.async { [weak self] in
            self?.presentDueLicenseNotice(allowBackground: true)
        }
        if PingWardenPreferences.shared.showMenuDropdownMetrics {
            stopMenuMetricsMonitoring()
        }
    }

    @objc private func toggleMonitoring() {
        let now = Date()
        guard now.timeIntervalSince(lastToggleTime) > 0.5 else {
            log.debug("Toggle debounced - too soon since last toggle")
            return
        }
        lastToggleTime = now

        let action = protectionExperience.toggleAction()
        guard action != .finishSetup else {
            showSetupWindow(mode: .finishSetup)
            return
        }

        let shouldEnable = action == .turnOn
        Task {
            let succeeded = await protectionExperience.setPersistentProtection(shouldEnable)
            updateMenuItem()
            guard !succeeded else { return }
            if shouldEnable,
               protectionExperience.lastError?.localizedCaseInsensitiveContains("license") == true {
                presentLicenseDeniedAlert()
            } else {
                presentMenuActionFailure(
                    title: shouldEnable
                        ? "Ping Protection Could Not Turn On"
                        : "Ping Protection Could Not Turn Off"
                )
            }
        }
    }

    private func presentMenuActionFailure(title: String) {
        guard let message = protectionExperience.lastError else { return }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        let offersRepair = protectionExperience.shouldOfferHelperRepair
            && protectionExperience.canRepairHelper
        if offersRepair {
            alert.addButton(withTitle: HelperRepairOffer.Copy.repairButton)
            alert.addButton(withTitle: "Cancel")
            protectionExperience.noteRepairOffered()
        } else {
            alert.addButton(withTitle: "OK")
        }
        let response = alert.runModal()
        if offersRepair, response == .alertFirstButtonReturn {
            runRepairAndReport()
        }
    }

    private func presentRepairOffer(for problem: HelperRepairOffer.Problem) -> Bool {
        guard !isTerminating, !protectionExperience.isTerminating else { return false }
        if welcomeWindow != nil { return true }
        if let settingsWindow, settingsWindow.isVisible, settingsWindow.isKeyWindow, NSApp.isActive,
           settingsNavigation.selectedSection == .dashboard || settingsNavigation.selectedSection == .general {
            return true
        }
        guard !isStatusMenuOpen, licenseNoticeWindow == nil,
              NSApp.isActive || !protectionExperience.gameModeActive,
              protectionExperience.canRepairHelper else { return false }
        log.info("Offering Repair for a helper that is \(problem.rawValue, privacy: .public)")
        let alert = NSAlert()
        alert.messageText = HelperRepairOffer.Copy.title(for: problem)
        alert.informativeText = HelperRepairOffer.Copy.message(for: problem)
        alert.alertStyle = .warning
        alert.addButton(withTitle: HelperRepairOffer.Copy.repairButton)
        alert.addButton(withTitle: HelperRepairOffer.Copy.notNowButton)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            NSApp.activate(ignoringOtherApps: true)
            if alert.runModal() == .alertFirstButtonReturn {
                self.runRepairAndReport()
            }
        }
        return true
    }

    private func runRepairAndReport() {
        Task {
            guard let report = await runHelperRepairCheck() else { return }
            guard !protectionExperience.isTerminating else { return }
            updateMenuItem()
            let result = NSAlert()
            result.messageText = report.title
            result.informativeText = report.message
            result.alertStyle = .informational
            result.addButton(withTitle: "OK")
            result.runModal()
        }
    }

    private func presentLicenseDeniedAlert() {
        let alert = NSAlert()
        alert.messageText = "Ping Protection Requires a License"
        alert.informativeText = LicenseCopy.required(
            transitionEnded: LicenseManager.shared.grandfatherWindowExpired
        )
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Buy a License…")
        alert.addButton(withTitle: "Enter License Key…")
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            NSWorkspace.shared.open(LicenseManager.purchaseURL(from: "license-required-alert"))
        case .alertSecondButtonReturn:
            openLicenseSettings()
        default:
            break
        }
    }

    @objc private func toggleMenuDropdownMetrics() {
        PingWardenPreferences.shared.showMenuDropdownMetrics.toggle()
    }

    @objc private func repairHelperFromMenu() {
        guard protectionExperience.canRepairHelper else { return }
        let confirmation = NSAlert()
        confirmation.messageText = RepairResultCopy.confirmationTitle
        confirmation.informativeText = RepairResultCopy.confirmationMessage
        confirmation.alertStyle = .informational
        confirmation.addButton(withTitle: "Repair")
        confirmation.addButton(withTitle: "Cancel")
        guard confirmation.runModal() == .alertFirstButtonReturn else { return }
        runRepairAndReport()
    }

    @objc private func toggleQuickPause() {
        Task {
            if protectionExperience.pauseUntil != nil {
                await protectionExperience.resumeProtection()
                updateMenuItem()
            } else {
                await protectionExperience.pauseForTenMinutes()
                updateMenuItem()
                if protectionExperience.pauseUntil == nil, protectionExperience.lastError != nil {
                    presentMenuActionFailure(title: "Ping Protection Could Not Pause")
                }
            }
        }
    }

    private func handleMenuMetricsPreferenceChange() {
        guard statusItem != nil else {
            stopMenuMetricsMonitoring()
            return
        }

        if PingWardenPreferences.shared.showMenuDropdownMetrics, isStatusMenuOpen {
            startMenuMetricsMonitoring()
        } else {
            stopMenuMetricsMonitoring()
        }
        updateMenuMetricsMenuItems()
    }

    private func startMenuMetricsMonitoring() {
        let target = menuMetricsTarget()

        if menuMetricsObserverToken == nil {
            menuMetricsObserverToken = PingMonitor.shared.addObserver { [weak self] snapshot in
                guard let self else { return }
                let result = snapshot.latestResult
                self.menuCurrentPingMs = result.success ? result.latencyMs : nil
                self.updateMenuMetricsMenuItems()
            }
        }
        PingMonitor.shared.start(
            consumerID: menuMetricsConsumerID,
            server: target.host,
            port: target.port,
            interval: 2,
            priority: 10
        )

        if menuInterventionFeedToken == nil {
            menuInterventionFeedToken = InterventionCountFeed.shared.subscribe { [weak self] count in
                guard let self else { return }
                self.menuInterventionCount = count
                self.updateMenuMetricsMenuItems()
            }
        } else {
            InterventionCountFeed.shared.refreshNow()
        }

        if menuMetricsTimer == nil {
            menuMetricsTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    self?.syncMenuMetricsTargetIfNeeded()
                }
            }
            if let menuMetricsTimer {
                menuMetricsTimer.tolerance = 0.5
                RunLoop.main.add(menuMetricsTimer, forMode: .common)
            }
        }
    }

    private func stopMenuMetricsMonitoring() {
        menuMetricsTimer?.invalidate()
        menuMetricsTimer = nil
        PingMonitor.shared.stop(consumerID: menuMetricsConsumerID)
        if let menuMetricsObserverToken {
            PingMonitor.shared.removeObserver(menuMetricsObserverToken)
            self.menuMetricsObserverToken = nil
        }
        if let menuInterventionFeedToken {
            InterventionCountFeed.shared.unsubscribe(menuInterventionFeedToken)
            self.menuInterventionFeedToken = nil
        }
        menuCurrentPingMs = nil
        menuInterventionCount = nil
    }

    private func syncMenuMetricsTargetIfNeeded() {
        guard PingWardenPreferences.shared.showMenuDropdownMetrics else { return }

        let target = menuMetricsTarget()
        PingMonitor.shared.start(
            consumerID: menuMetricsConsumerID,
            server: target.host,
            port: target.port,
            interval: 2,
            priority: 10
        )
    }

    private func menuMetricsTarget() -> (host: String, port: UInt16) {
        let defaultTarget = ("8.8.8.8", UInt16(53))
        guard let rawTargetID = UserDefaults.standard.string(forKey: "DashboardSelectedPingTargetID"),
              let separatorIndex = rawTargetID.lastIndex(of: ":") else {
            return defaultTarget
        }

        let hostPart = String(rawTargetID[..<separatorIndex])
        let portPart = String(rawTargetID[rawTargetID.index(after: separatorIndex)...])
        guard !hostPart.isEmpty, let port = UInt16(portPart) else {
            return defaultTarget
        }

        return (hostPart, port)
    }

    private func handleMonitoringStateChange() {
        let shouldMonitor = PingWardenPreferences.shared.isMonitoringEnabled
        Task { @MainActor in
            if !protectionExperience.isPauseActive {
                _ = await protectionExperience.setPersistentProtection(shouldMonitor)
            }
            updateMenuBarIcon()
            updateMenuItem()
        }
    }

    private func handleExternalMonitoringStateChange() {
        let effectiveState = PingWardenPreferences.shared.effectiveMonitoringEnabled
        Task { @MainActor in
            await protectionExperience.handleExternallyAppliedProtectionState(effectiveState)
            updateMenuBarIcon()
            updateMenuItem()
        }
    }

    private func handleControlCenterModeChange() {
        let isProperlySignedForControlCenter = ControlCenterSupport.isAvailableForCurrentApp()

        defer { updateDockIconVisibility() }
        if InterfaceVisibilityPolicy.isMenuBarIconHidden(
            mode: PingWardenPreferences.shared.interfaceVisibilityMode,
            controlCenterAvailable: isProperlySignedForControlCenter
        ) {
            removeMenuBar()
        } else {
            if statusItem == nil {
                setupMenuBar()
            }
        }
    }

}

// MARK: - License Transition Notice View

struct LicenseTransitionNoticeView: View {
    static let contentSize = CGSize(width: 480, height: 560)

    let isReminder: Bool
    @ObservedObject private var license = LicenseManager.shared
    private var daysRemaining: Int? { license.grandfatherDaysRemaining }
    let onOpenLicenseSettings: () -> Void
    let onDismiss: () -> Void

    @ScaledMetric(relativeTo: .largeTitle) private var heroIconSize: CGFloat = 40

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                Image(systemName: "checkmark.seal")
                    .font(.system(size: heroIconSize, weight: .light))
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
                    .padding(.top, 24)

                VStack(spacing: 10) {
                    Text(isReminder ? "Keep Ping Protection After Your Transition" : "Ping Warden Is Moving to a License")
                        .font(.title2)
                        .fontWeight(.semibold)
                        .multilineTextAlignment(.center)

                    VStack(spacing: 8) {
                        if let daysRemaining {
                            Text("Your transition has \(daysRemaining) \(daysRemaining == 1 ? "day" : "days") remaining.")
                                .fontWeight(.semibold)
                            Text("Buy and activate a one-time $15 license before the transition ends to keep Ping Protection available. Until then, protection continues to work on this Mac.")
                        }
                        Text(LicenseReminderPolicy.followUpMessage(daysRemaining: daysRemaining))
                        Text("Everything else in Ping Warden stays free, and the source code remains open under the MIT License.")
                    }
                    .font(.body)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 380)
                }
                .padding(.top, 16)
                .padding(.horizontal, 24)

                VStack(spacing: 8) {
                    Text("Already supported Ping Warden?")
                        .font(.headline)
                    Text("If you donated through the Buy Me a Coffee link before version 4, email \(LicenseManager.donationConversionEmail) and that support will be honored as a full license.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Email \(LicenseManager.donationConversionEmail)") {
                        NSWorkspace.shared.open(URL(string: "mailto:\(LicenseManager.donationConversionEmail)?subject=Ping%20Warden%20license%20from%20donation")!)
                    }
                    .controlSize(.small)
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
                .padding(.top, 20)
                .padding(.horizontal, 24)

                VStack(spacing: 10) {
                    Button {
                        onDismiss()
                        NSWorkspace.shared.open(LicenseManager.purchaseURL(from: "transition-notice"))
                    } label: {
                        Text("Buy Ping Protection · $15").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    Button {
                        onOpenLicenseSettings()
                    } label: {
                        Text("Enter a License Key")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)

                    Button {
                        onDismiss()
                    } label: {
                        Text("Continue Using Ping Warden")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .keyboardShortcut(.cancelAction)
                }
                .padding(.top, 24)
                .padding(.horizontal, 32)
                .padding(.bottom, 24)
            }
            .frame(maxWidth: .infinity)
        }
        .frame(width: Self.contentSize.width, height: Self.contentSize.height)
        .background(.regularMaterial)
        .accessibilityElement(children: .contain)
    }
}

// MARK: - Settings View

@MainActor
final class SettingsNavigationModel: ObservableObject {
    @Published var selectedSection: SettingsSection = .general
}

struct SettingsView: View {
    let onCheckForUpdates: () -> Void
    @ObservedObject var navigationModel: SettingsNavigationModel

    init(
        navigationModel: SettingsNavigationModel,
        onCheckForUpdates: @escaping () -> Void = {}
    ) {
        self.navigationModel = navigationModel
        self.onCheckForUpdates = onCheckForUpdates
    }

    var body: some View {
        NavigationSplitView {
            List(selection: $navigationModel.selectedSection) {
                Section {
                    Label(SettingsSection.dashboard.rawValue, systemImage: SettingsSection.dashboard.icon)
                        .tag(SettingsSection.dashboard)
                }
                Section("Settings") {
                    ForEach(SettingsSection.allCases.filter { $0 != .dashboard }) { section in
                        Label(section.rawValue, systemImage: section.icon)
                            .tag(section)
                    }
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 180, ideal: 200, max: 220)
        } detail: {
            SettingsContentView(
                section: navigationModel.selectedSection,
                onCheckForUpdates: onCheckForUpdates
            )
            .navigationTitle(navigationModel.selectedSection.rawValue)
        }
        .navigationSplitViewStyle(.prominentDetail)
        .settingsToolbarMaterial()
        .frame(minWidth: 760, minHeight: 520)
    }
}

private extension View {
    @ViewBuilder
    func settingsToolbarMaterial() -> some View {
        if #available(macOS 15.0, *) {
            self
                .toolbarBackground(.bar, for: .windowToolbar)
                .toolbarBackgroundVisibility(.visible, for: .windowToolbar)
        } else {
            self
                .toolbarBackground(.bar, for: .windowToolbar)
                .toolbarBackground(.visible, for: .windowToolbar)
        }
    }

    @ViewBuilder
    func settingsScrollEdgeTreatment() -> some View {
        if #available(macOS 26.0, *) {
            self.scrollEdgeEffectStyle(.soft, for: .top)
        } else {
            self
        }
    }
}

enum SettingsSection: String, CaseIterable, Identifiable {
    case dashboard = "Dashboard"
    case general = "General"
    case license = "License"
    case targets = "Targets"
    case automation = "Automation"
    case advanced = "Advanced"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .dashboard: return "chart.xyaxis.line"
        case .general: return "gearshape"
        case .license: return "checkmark.seal"
        case .targets: return "server.rack"
        case .automation: return "sparkles"
        case .advanced: return "wrench.and.screwdriver"
        }
    }
}

struct SettingsContentView: View {
    let section: SettingsSection
    let onCheckForUpdates: () -> Void

    var body: some View {
        Group {
            switch section {
            case .dashboard:
                dashboardContent
            case .general:
                GeneralSettingsContent(onCheckForUpdates: onCheckForUpdates)
            case .license:
                LicenseSettingsContent()
            case .targets:
                TargetsSettingsContent()
                    .settingsScrollEdgeTreatment()
            case .automation:
                AutomationSettingsContent()
            case .advanced:
                AdvancedSettingsContent()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var dashboardContent: some View {
        Group {
            ScrollView {
                DashboardSettingsContent()
            }
            .scrollContentBackground(.hidden)
            .settingsScrollEdgeTreatment()
        }
        // No explicit .background: on macOS 26 an opaque one would obscure the scene's Liquid Glass material.
    }
}

// MARK: - Settings Components

private let settingsLog = Logger(subsystem: "com.amesvt.pingwarden", category: "Settings")

struct StatusBadge: View {
    enum Tint {
        case unavailable
        case informational
    }

    let text: String
    let tint: Tint

    var body: some View {
        Text(text)
            .font(.caption2)
            .fontWeight(.semibold)
            .foregroundStyle(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 1.5)
            .background(fillColor, in: Capsule())
            .accessibilityLabel(voiceOverLabel)
    }

    private var fillColor: Color {
        switch tint {
        case .unavailable: return Color(red: 0.40, green: 0.40, blue: 0.40)
        case .informational: return Color(red: 0.24, green: 0.42, blue: 0.62)
        }
    }

    private var voiceOverLabel: String {
        switch tint {
        case .unavailable, .informational: return "\(text)"
        }
    }
}

struct BusyButtonLabel: View {
    let title: String
    let isBusy: Bool

    var body: some View {
        Text(title)
            .opacity(isBusy ? 0 : 1)
            .overlay {
                if isBusy {
                    ProgressView()
                        .controlSize(.small)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(title)
            .accessibilityValue(isBusy ? "In progress" : "")
    }
}

// MARK: - General Settings Content

private struct HelperRepairControl: View {
    var onlyWhenNeeded = false
    @ObservedObject private var experience = ProtectionExperienceCoordinator.shared
    @State private var showingConfirmation = false
    @State private var result: HelperTestReport?
    @State private var awaitingResult = false

    var body: some View {
        Group {
            if !onlyWhenNeeded || experience.shouldOfferHelperRepair || showingConfirmation || awaitingResult || result != nil {
                LabeledContent {
                    Button {
                        showingConfirmation = true
                    } label: {
                        HStack(spacing: 6) {
                            if experience.isRepairingHelper {
                                ProgressView().controlSize(.small)
                            }
                            Text(experience.isRepairingHelper ? "Repairing…" : "Repair…")
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(!experience.canRepairHelper)
                    .accessibilityLabel(experience.isRepairingHelper ? "Repairing Helper Connection" : "Repair Helper Connection")
                    .accessibilityHint(RepairResultCopy.accessibilityHint)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Repair Helper Connection")
                        Text(experience.isRepairingHelper
                            ? "Repairing the helper connection…"
                            : "Reconnect the approved helper without changing your protection preference")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .confirmationDialog(
            RepairResultCopy.confirmationTitle,
            isPresented: $showingConfirmation,
            titleVisibility: .visible
        ) {
            Button("Repair") {
                awaitingResult = true
                Task {
                    switch await experience.checkHelperForRepair() {
                    case .finished(let report):
                        if !experience.isTerminating { result = report }
                    case .needsApproval:
                        if !experience.isTerminating { OnboardingPresenter.present(.repair) }
                    }
                    awaitingResult = false
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(RepairResultCopy.confirmationMessage)
        }
        .alert(
            result?.title ?? "",
            isPresented: Binding(
                get: { result != nil },
                set: { if !$0 { result = nil } }
            )
        ) {
            Button("OK") { result = nil }
        } message: {
            Text(result?.message ?? "")
        }
    }
}

struct GeneralSettingsContent: View {
    let onCheckForUpdates: () -> Void
    @StateObject private var monitorState = MonitoringStateStore()
    @ObservedObject private var protectionExperience = ProtectionExperienceCoordinator.shared
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var showDockIcon = PingWardenPreferences.shared.showDockIcon
    @State private var showMenuDropdownMetrics = PingWardenPreferences.shared.showMenuDropdownMetrics
    @State private var interfaceMode = GeneralSettingsContent.effectiveInterfaceMode()
    @State private var controlCenterAvailability = ControlCenterSupport.availabilityForCurrentApp()
    @State private var showingControlCenterConfirm = false
    @State private var settingsErrorMessage: String?

    init(onCheckForUpdates: @escaping () -> Void = {}) {
        self.onCheckForUpdates = onCheckForUpdates
    }

    private static func effectiveInterfaceMode() -> InterfaceVisibilityMode {
        InterfaceVisibilityPolicy.effectiveMode(
            PingWardenPreferences.shared.interfaceVisibilityMode,
            controlCenterAvailable: ControlCenterSupport.isAvailableForCurrentApp()
        )
    }

    private var dockIconOverride: Bool? {
        InterfaceVisibilityPolicy.dockIconOverride(mode: interfaceMode, controlCenterAvailable: true)
    }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 16) {
                    Image(nsImage: NSApplication.shared.applicationIconImage)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 52, height: 52)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("Ping Warden")
                            .font(.headline)
                        Text("Version \(appVersion)")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }

                    Spacer(minLength: 16)

                    Button("Check for Updates…", action: onCheckForUpdates)
                        .buttonStyle(.bordered)
                }
                .padding(.vertical, 8)
            }

            Section("Protection") {
                if monitorState.isHelperRegistered {
                    Toggle(isOn: Binding(
                        get: { PingWardenPreferences.shared.isMonitoringEnabled },
                        set: { newValue in
                            Task {
                                await protectionExperience.setPersistentProtection(newValue)
                            }
                        }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Keep Ping Protection On")
                            Text("Keep protection active outside Latency Sessions and Game Mode")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .disabled(protectionExperience.isBusy)
                    .accessibilityLabel("Keep Ping Protection On")
                    .accessibilityHint("Controls ongoing protection outside temporary latency sessions and Game Mode")
                } else {
                    LabeledContent {
                        Button {
                            finishSetup()
                        } label: {
                            BusyButtonLabel(title: "Finish Setup…", isBusy: setupInProgress)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(setupInProgress)
                        .accessibilityLabel("Finish Setup…")
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Ping Protection")
                            Text("Approve the helper to finish setup")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                HelperRepairControl(onlyWhenNeeded: true)

                if let error = protectionExperience.lastError {
                    VStack(alignment: .leading, spacing: 4) {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.red)
                        if error.localizedCaseInsensitiveContains("license") {
                            Button("Buy a License…") {
                                NSWorkspace.shared.open(LicenseManager.purchaseURL(from: "settings-general"))
                            }
                            .buttonStyle(.link)
                            .font(.caption)
                        }
                    }
                }

                LabeledContent("Status") {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(statusColor)
                            .frame(width: 8, height: 8)
                            .accessibilityHidden(true)
                        Text(statusText)
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Status")
                .accessibilityValue(statusText)

                if monitorState.isMonitoring && monitorState.interventionCount > 0 {
                    LabeledContent("Intervention Attempts") {
                        HStack(spacing: 8) {
                            Text("\(monitorState.interventionCount)")
                                .font(.headline)
                                .foregroundStyle(.green)
                            Text("recorded")
                                .font(.caption)
                                .foregroundStyle(.secondary)

                            Button {
                                PingWardenMonitor.shared.resetInterventionCount { success in
                                    Task { @MainActor in
                                        if success {
                                            monitorState.refresh()
                                        } else {
                                            settingsErrorMessage = "The helper could not reset the intervention counter. Open Settings → Advanced, click Repair, and try again."
                                        }
                                    }
                                }
                            } label: {
                                Image(systemName: "arrow.counterclockwise")
                                    .font(.caption)
                                    .frame(width: 20, height: 20)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Reset intervention attempt counter")
                            .help("Reset counter")
                        }
                    }
                }
            }

            Section {
                Toggle(isOn: Binding(
                    get: { launchAtLogin },
                    set: { newValue in
                        do {
                            if newValue {
                                try SMAppService.mainApp.register()
                            } else {
                                try SMAppService.mainApp.unregister()
                            }
                            launchAtLogin = newValue
                        } catch {
                            settingsLog.error("Failed to update login item: \(error.localizedDescription)")
                            launchAtLogin = SMAppService.mainApp.status == .enabled
                            settingsErrorMessage = "Launch at Login could not be changed. \(error.localizedDescription)"
                        }
                    }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Launch at Login")
                        Text("Start Ping Warden when you log in")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Toggle(isOn: Binding(
                    get: { dockIconOverride ?? showDockIcon },
                    set: { showDockIcon = $0 }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Show Dock Icon")
                            .foregroundStyle(dockIconOverride != nil ? .tertiary : .primary)
                        Text("Display app icon in the Dock")
                            .font(.caption)
                            .foregroundStyle(dockIconOverride != nil ? .tertiary : .secondary)
                    }
                }
                .disabled(dockIconOverride != nil)
                .onChangeCompat(of: showDockIcon) { newValue in
                    PingWardenPreferences.shared.showDockIcon = newValue
                }

                Toggle(isOn: $showMenuDropdownMetrics) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Show Live Metrics in Menu")
                            .foregroundStyle(interfaceMode != .menuBarIcon ? .tertiary : .primary)
                        Text("Show current ping and intervention attempts in the menu")
                            .font(.caption)
                            .foregroundStyle(interfaceMode != .menuBarIcon ? .tertiary : .secondary)
                    }
                }
                .disabled(interfaceMode != .menuBarIcon)
                .onChangeCompat(of: showMenuDropdownMetrics) { newValue in
                    PingWardenPreferences.shared.showMenuDropdownMetrics = newValue
                }
            } header: {
                Text("App")
            } footer: {
                if let footer = InterfaceVisibilityCopy.generalFooter(mode: interfaceMode) {
                    Text(footer)
                }
            }

            Section {
                Toggle(isOn: Binding(
                    get: { interfaceMode == .controlCenterOnly || showingControlCenterConfirm },
                    set: { newValue in
                        if newValue {
                            showingControlCenterConfirm = true
                        } else {
                            PingWardenPreferences.shared.showMenuBarIcon()
                        }
                    }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 8) {
                            Text(InterfaceVisibilityCopy.controlCenterOnlyTitle)
                                .foregroundStyle(controlCenterAvailability.isAvailable ? .primary : .tertiary)
                            if !controlCenterAvailability.isAvailable {
                                StatusBadge(text: controlCenterAvailability.statusText, tint: .unavailable)
                            }
                        }
                        Text(controlCenterAvailability.detailText)
                            .font(.caption)
                            .foregroundStyle(controlCenterAvailability.isAvailable ? .secondary : .tertiary)
                    }
                }
                .accessibilityLabel(InterfaceVisibilityCopy.controlCenterOnlyTitle)
                .accessibilityHint("Uses the Control Center toggle instead of the menu bar and Dock icons")
                .disabled(!controlCenterAvailability.isAvailable)

                if interfaceMode == .hideMenuBarIcon {
                    HStack(alignment: .center, spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(InterfaceVisibilityCopy.legacyStatusTitle)
                            Text(InterfaceVisibilityCopy.legacyStatusDetail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 8)
                        Button(InterfaceVisibilityCopy.showMenuBarIconButton) {
                            PingWardenPreferences.shared.showMenuBarIcon()
                        }
                    }
                    .accessibilityElement(children: .contain)
                }
            } header: {
                Text("Interface")
            } footer: {
                if !controlCenterAvailability.isAvailable {
                    Text(controlCenterAvailability.footerText)
                } else if let footer = InterfaceVisibilityCopy.interfaceFooter(mode: interfaceMode) {
                    Text(footer)
                } else {
                    EmptyView()
                }
            }

            Section {
                Label("No Password Prompts", systemImage: "checkmark.shield")
                    .font(.subheadline)
                    .fontWeight(.medium)
            } header: {
                Text("How It Works")
            } footer: {
                Text("AWDL (Apple Wireless Direct Link) powers AirDrop, AirPlay, and Handoff. Its radio activity can interrupt latency-sensitive traffic. Ping Warden uses a background helper to block AWDL while protection is active. The helper requires one system approval and runs on demand.")
            }
        }
        .formStyle(.grouped)
        .settingsScrollEdgeTreatment()
        .onAppear {
            monitorState.startObserving()
            refreshInterfaceAvailability()
        }
        .onDisappear {
            monitorState.stopObserving()
        }
        .onReceive(NotificationCenter.default.publisher(for: .controlCenterModeChanged)) { _ in
            interfaceMode = Self.effectiveInterfaceMode()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshInterfaceAvailability()
        }
        .confirmationDialog(
            InterfaceVisibilityCopy.confirmationTitle,
            isPresented: $showingControlCenterConfirm,
            titleVisibility: .visible
        ) {
            Button(InterfaceVisibilityCopy.confirmationButton) {
                PingWardenPreferences.shared.enableControlCenterOnly()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(InterfaceVisibilityCopy.confirmationMessage)
        }
        .alert(
            "Setting Could Not Be Changed",
            isPresented: Binding(
                get: { settingsErrorMessage != nil },
                set: { if !$0 { settingsErrorMessage = nil } }
            )
        ) {
            Button("OK") { settingsErrorMessage = nil }
        } message: {
            Text(settingsErrorMessage ?? "Try again.")
        }
    }

    private func refreshInterfaceAvailability() {
        controlCenterAvailability = ControlCenterSupport.availabilityForCurrentApp()
        interfaceMode = InterfaceVisibilityPolicy.effectiveMode(
            PingWardenPreferences.shared.interfaceVisibilityMode,
            controlCenterAvailable: controlCenterAvailability.isAvailable
        )
    }

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "Unknown"
    }

    private var setupInProgress: Bool {
        protectionExperience.isRepairingHelper
    }

    private func finishSetup() {
        guard !setupInProgress else { return }
        OnboardingPresenter.present(.finishSetup)
    }

    private var statusColor: Color {
        if !monitorState.isHelperRegistered { return .gray }
        return monitorState.isMonitoring ? .green : .orange
    }

    private var statusText: String {
        if !monitorState.isHelperRegistered { return "Not Set Up" }
        guard monitorState.isMonitoring else { return "Not Protected" }
        return protectionExperience.policyState.interfaceMissing
            ? ProtectionExperiencePolicy.interfaceMissingStatus
            : "Protected"
    }
}

// MARK: - License Settings Content

struct LicenseSettingsContent: View {
    @ObservedObject private var license = LicenseManager.shared
    @ObservedObject private var protectionExperience = ProtectionExperienceCoordinator.shared
    @State private var keyField = ""
    @State private var licenseMessage: String?

    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Image(systemName: license.canEnableProtection ? "checkmark.seal.fill" : "seal")
                            .foregroundStyle(license.canEnableProtection ? .green : .secondary)
                            .accessibilityHidden(true)
                        Text(license.hasValidPaidLicense ? "Licensed" : (license.isGrandfathered ? "Free Transition" : "Unlicensed"))
                            .font(.headline)
                    }

                    Text(statusCaption)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } header: {
                Text("Ping Protection License")
            } footer: {
                Text("Ping Warden is open source, and everything except enabling Ping Protection is free. A license keeps Ping Protection available and supports development.")
            }

            if license.isGrandfathered {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        if let days = license.grandfatherDaysRemaining {
                            Text("Ping Warden is moving to a paid model for Ping Protection. As an existing user, this Mac keeps full Ping Protection for \(days) more days, free and with no action needed.")
                                .font(.caption)
                                .fixedSize(horizontal: false, vertical: true)
                        } else {
                            Text("Ping Warden is moving to a paid model for Ping Protection. As an existing user, this Mac keeps full Ping Protection during a 90-day transition, free and with no action needed.")
                                .font(.caption)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Text("After the transition ends, a $15 one-time license keeps Ping Protection available. Everything else in the app stays free, and the source remains open under MIT.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Text("If you donated through the Buy Me a Coffee link before version 4, thank you. Email \(LicenseManager.donationConversionEmail) and that support will be honored as a full license.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Button("Email \(LicenseManager.donationConversionEmail)") {
                            NSWorkspace.shared.open(URL(string: "mailto:\(LicenseManager.donationConversionEmail)?subject=Ping%20Warden%20license%20from%20donation")!)
                        }
                    }
                } header: {
                    Text("Transition Period")
                } footer: {
                    Text("Enter a license key below any time during the transition. Nothing changes until it ends.")
                }

                keyEntrySection
            } else if !license.canEnableProtection {
                keyEntrySection

                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("If you donated through the Buy Me a Coffee link before version 4, thank you. Email \(LicenseManager.donationConversionEmail) and that support will be honored as a full license.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Button("Email \(LicenseManager.donationConversionEmail)") {
                            NSWorkspace.shared.open(URL(string: "mailto:\(LicenseManager.donationConversionEmail)?subject=Ping%20Warden%20license%20from%20donation")!)
                        }
                    }
                } header: {
                    Text("Donated Before?")
                }
            }

            if let error = protectionExperience.lastError,
               error.localizedCaseInsensitiveContains("license") {
                VStack(alignment: .leading, spacing: 4) {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                    Button("Buy a License…") {
                        NSWorkspace.shared.open(LicenseManager.purchaseURL(from: "license-donor"))
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                }
            }
        }
        .formStyle(.grouped)
        .settingsScrollEdgeTreatment()
    }

    private var statusCaption: String {
        if license.hasValidPaidLicense {
            return "License verified. Ping Protection is available on this Mac."
        }
        if license.isGrandfathered {
            return "Full Ping Protection continues free during the transition period."
        }
        if license.canEnableProtection {
            return "Ping Protection is available on this Mac."
        }
        return "Enter a license key to enable Ping Protection."
    }

    private var keyEntrySection: some View {
        Section("Enter License Key") {
            VStack(alignment: .leading, spacing: 6) {
                Text("License Key")
                    .accessibilityHidden(true)
                TextField("License Key", text: $keyField, prompt: Text("Paste your key from the Gumroad receipt"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.leading)
                    .autocorrectionDisabled()
                    .onSubmit { submitLicenseKey() }
            }

            HStack {
                Button {
                    submitLicenseKey()
                } label: {
                    BusyButtonLabel(title: "Verify", isBusy: license.isVerifying)
                }
                .buttonStyle(.borderedProminent)
                .disabled(license.isVerifying || keyField.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                Button("Buy a License…") {
                    NSWorkspace.shared.open(LicenseManager.purchaseURL(from: "license-pane"))
                }
            }
            Text("$15 once, for the Macs you own. Stays valid offline for 14 days between checks.")
                .font(.caption)
                .foregroundStyle(.secondary)

            if let licenseMessage {
                Label(licenseMessage, systemImage: messageIcon)
                    .font(.caption)
                    .foregroundStyle(messageIsError ? .red : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var licenseMessageForLastResult: String {
        Self.message(for: license.lastVerificationResult)
    }

    static func message(for result: LicensePolicy.Verification?) -> String {
        switch result {
        case .revoked:
            return LicenseCopy.keyNotAccepted
        case .invalidKey:
            return "That key does not look like a Gumroad license key. Check it and try again."
        case .unreachable:
            return "Gumroad could not be reached. Connect to the internet and try again."
        case .valid, .none:
            return "The license could not be verified."
        }
    }

    private func submitLicenseKey() {
        guard !license.isVerifying,
              !keyField.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let submittedKey = keyField
        Task {
            // Two Return events may enqueue before the first task starts.
            guard !license.isVerifying else { return }
            let entitled = await license.verify(key: submittedKey)
            licenseMessage = entitled
                ? "License verified. Ping Protection is available."
                : licenseMessageForLastResult
            if entitled, keyField == submittedKey { keyField = "" }
            if entitled { OnboardingPresenter.licenseActivated() }
        }
    }

    private var messageIcon: String {
        if case .valid = license.lastVerificationResult { return "checkmark.circle.fill" }
        return "exclamationmark.triangle.fill"
    }

    private var messageIsError: Bool {
        if case .valid = license.lastVerificationResult { return false }
        return true
    }
}

// MARK: - Automation Settings Content

struct AutomationSettingsContent: View {
    @State private var gameModeAutoDetect = PingWardenPreferences.shared.gameModeAutoDetect
    @State private var screenRecordingPermissionGranted = GameModeDetector.hasScreenRecordingPermission()
    @State private var showingScreenRecordingPermissionAlert = false

    var body: some View {
        Form {
            Section("Game Mode") {
                Toggle(isOn: $gameModeAutoDetect) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 8) {
                            Text("Game Mode Auto-Detect")
                            if gameModeAutoDetect && !screenRecordingPermissionGranted {
                                StatusBadge(text: "Fullscreen Detection Off", tint: .informational)
                            }
                        }
                        Text("Turn on protection and record a latency session while a game is running. Works from the frontmost app with no extra permission.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityLabel("Game Mode Auto-Detect")
                .accessibilityHint("Recognizes a game from the frontmost app. Screen Recording permission adds fullscreen games behind other windows and never captures or saves screen contents")
                .onChangeCompat(of: gameModeAutoDetect) { newValue in
                    screenRecordingPermissionGranted = GameModeDetector.hasScreenRecordingPermission()
                    PingWardenPreferences.shared.gameModeAutoDetect = newValue
                }

                if gameModeAutoDetect && !screenRecordingPermissionGranted {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text("Screen Recording permission also catches a fullscreen game sitting behind other windows. Optional.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        Button("Enable Fullscreen Detection…") {
                            showingScreenRecordingPermissionAlert = true
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .settingsScrollEdgeTreatment()
        .onAppear {
            refreshAvailability()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshAvailability()
        }
        .alert("Enable Fullscreen Detection", isPresented: $showingScreenRecordingPermissionAlert) {
            Button("Open System Settings") {
                GameModeDetector.openScreenRecordingSettings()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Game Mode auto-detect already recognizes a game when it is the frontmost app. Allowing Screen Recording lets it also notice a fullscreen game behind other windows. Ping Warden reads only window metadata and never captures or saves screen contents.")
        }
    }

    private func refreshAvailability() {
        screenRecordingPermissionGranted = GameModeDetector.hasScreenRecordingPermission()
    }
}

// MARK: - Advanced Settings Content

struct AdvancedSettingsContent: View {
    private struct DiagnosticsSheetResult: Identifiable {
        let id = UUID()
        let export: DiagnosticsExporter.ExportResult
    }

    @ObservedObject private var protectionExperience = ProtectionExperienceCoordinator.shared
    @State private var showingRemovalConfirm = false
    @State private var resultAlert: HelperTestReport?
    @State private var diagnosticsResult: DiagnosticsSheetResult?
    @State private var isRunningHelperTest = false
    @State private var isExportingDiagnostics = false
    @State private var maintenanceErrorMessage: String?
    @State private var isPreparingRemoval = false
    @State private var crashReportingRelaunchRequired = CrashReporter.relaunchRequired
    @State private var crashReportingEnabled = PingWardenPreferences.shared.isCrashReportingEnabled
    @State private var betaChannelEnabled = PingWardenPreferences.shared.betaChannelEnabled

    var body: some View {
        Form {
            Section("Privacy") {
                Toggle(isOn: $crashReportingEnabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 8) {
                            Text("Send Crash Reports")
                            if crashReportingRelaunchRequired {
                                StatusBadge(text: "Relaunch Required", tint: .informational)
                            }
                        }
                        Text("Sends anonymous crash reports, helper error codes, and app session counts. It never sends ping targets, IP addresses, host names, network names, or license keys. Turning this off takes effect immediately, after one record that the current session ended. Turning it on takes effect after you relaunch Ping Warden.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityLabel("Send Crash Reports")
                .accessibilityHint(crashReportingRelaunchRequired
                    ? "Relaunch required to start sending anonymous crash and error reports. Ping targets, IP addresses, host names, network names, and license keys are never sent."
                    : "Sends anonymous crash reports, helper error codes, and session counts, never ping targets, IP addresses, host names, network names, or license keys")
                .onChangeCompat(of: crashReportingEnabled) { newValue in
                    PingWardenPreferences.shared.isCrashReportingEnabled = newValue
                    if !newValue { CrashReporter.stop() }
                    crashReportingRelaunchRequired = CrashReporter.relaunchRequired
                }
            }

            Section("Updates") {
                Toggle(isOn: $betaChannelEnabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Receive Beta Updates")
                        Text("Opt in to pre-release builds. Betas may have bugs and are released ahead of the stable channel. Takes effect at the next update check.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityLabel("Receive Beta Updates")
                .accessibilityHint("Switches future update checks between the stable and pre-release channels")
                .onChangeCompat(of: betaChannelEnabled) { newValue in
                    PingWardenPreferences.shared.betaChannelEnabled = newValue
                }
            }

            Section("Diagnostics") {
                LabeledContent {
                    Button {
                        runHelperTest()
                    } label: {
                        BusyButtonLabel(title: "Run Test", isBusy: isRunningHelperTest)
                    }
                        .buttonStyle(.bordered)
                        .disabled(isRunningHelperTest)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Test Helper Connection")
                        Text("Check that the helper is set up and responding")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                LabeledContent {
                    Button("Open Console") { openConsoleApp() }
                        .buttonStyle(.bordered)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("View Logs")
                        Text("Open Console.app to view logs")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                LabeledContent {
                    Button {
                        exportDiagnostics()
                    } label: {
                        BusyButtonLabel(title: "Create Snapshot", isBusy: isExportingDiagnostics)
                    }
                        .buttonStyle(.bordered)
                        .disabled(isExportingDiagnostics)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Diagnostics Snapshot")
                        Text("Create a private local text file for troubleshooting")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section("Maintenance") {
                HelperRepairControl()

                LabeledContent {
                    Button {
                        showingRemovalConfirm = true
                    } label: {
                        HStack(spacing: 6) {
                            if isPreparingRemoval {
                                ProgressView().controlSize(.small)
                            }
                            Text("Prepare to Remove…")
                        }
                    }
                        .buttonStyle(.bordered)
                        .tint(.red)
                        .disabled(isPreparingRemoval)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Remove Ping Warden")
                        Text("Turn off protection, unregister the helper, clear local data, and quit")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .settingsScrollEdgeTreatment()
        .confirmationDialog(
            "Prepare Ping Warden for Removal?",
            isPresented: $showingRemovalConfirm,
            titleVisibility: .visible
        ) {
            Button("Prepare to Remove", role: .destructive) {
                prepareForRemoval()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This turns off Ping Protection, unregisters the helper and Launch at Login, and deletes your settings, custom ping targets, latency session history, this Mac's saved license key, and its license transition status. Keep your Gumroad receipt to enter the key again. Ping Warden then shows the app in Finder and quits, so you can move it to the Trash.")
        }
        .alert(
            resultAlert?.title ?? "",
            isPresented: Binding(
                get: { resultAlert != nil },
                set: { if !$0 { resultAlert = nil } }
            )
        ) {
            Button("OK") { resultAlert = nil }
        } message: {
            Text(resultAlert?.message ?? "")
        }
        .sheet(item: $diagnosticsResult) { result in
            DiagnosticsResultView(result: result.export) {
                diagnosticsResult = nil
            }
        }
        .alert(
            "Maintenance Could Not Finish",
            isPresented: Binding(
                get: { maintenanceErrorMessage != nil },
                set: { if !$0 { maintenanceErrorMessage = nil } }
            )
        ) {
            Button("OK") { maintenanceErrorMessage = nil }
        } message: {
            Text(maintenanceErrorMessage ?? "Try again.")
        }
    }

    private func runHelperTest() {
        guard !isRunningHelperTest else { return }
        isRunningHelperTest = true
        DispatchQueue.global(qos: .userInitiated).async {
            let healthCheck = PingWardenMonitor.shared.performHealthCheck()
            let helperRegistered = PingWardenMonitor.shared.isHelperRegistered

            DispatchQueue.main.async {
                isRunningHelperTest = false
                resultAlert = HelperTestReport.make(
                    helperRegistered: helperRegistered,
                    isHealthy: healthCheck.isHealthy,
                    message: healthCheck.message
                )
            }
        }
    }

    private func openConsoleApp() {
        NSWorkspace.shared.openApplication(
            at: URL(fileURLWithPath: "/System/Applications/Utilities/Console.app"),
            configuration: NSWorkspace.OpenConfiguration()
        ) { _, _ in }
    }

    private func exportDiagnostics() {
        guard !isExportingDiagnostics else { return }
        isExportingDiagnostics = true
        DispatchQueue.global(qos: .utility).async {
            let result = DiagnosticsExporter.exportSnapshot()
            DispatchQueue.main.async {
                isExportingDiagnostics = false
                guard let result else {
                    maintenanceErrorMessage = "The diagnostics snapshot could not be created on the Desktop or in the temporary folder."
                    return
                }

                diagnosticsResult = DiagnosticsSheetResult(export: result)
            }
        }
    }

    private func prepareForRemoval() {
        guard !isPreparingRemoval else {
            settingsLog.info("Ignoring Prepare to Remove while a removal is already running")
            return
        }
        isPreparingRemoval = true
        settingsLog.info("Preparing Ping Warden for removal")
        Task { @MainActor in
            var quitting = false
            defer {
                if !quitting { isPreparingRemoval = false }
            }
            let previousProtectionEnabled = PingWardenPreferences.shared.isMonitoringEnabled
            let launchAtLoginWasEnabled = SMAppService.mainApp.status == .enabled
            let helperService = SMAppService.daemon(
                plistName: "com.amesvt.pingwarden.helper.plist"
            )
            let helperWasEnabled = helperService.status == .enabled

            let stopped = await protectionExperience.setPersistentProtection(false)
            guard stopped else {
                maintenanceErrorMessage = "Ping Protection could not be turned off, so no settings were erased. Quit Ping Warden to restore wireless sharing, then try again."
                return
            }

            do {
                if SMAppService.mainApp.status == .enabled {
                    try await SMAppService.mainApp.unregister()
                }
            } catch {
                settingsLog.error("Launch at Login unregister failed: \(error.localizedDescription)")
                let restored = await restoreRemovalState(
                    protectionEnabled: previousProtectionEnabled,
                    restoreLaunchAtLogin: false,
                    restoreHelper: false
                )
                maintenanceErrorMessage = removalFailureMessage(
                    "Launch at Login could not be unregistered. \(error.localizedDescription)",
                    restored: restored
                )
                return
            }

            do {
                if helperWasEnabled {
                    try await helperService.unregister()
                    settingsLog.info("Helper unregistered successfully")
                }
            } catch {
                settingsLog.error("Helper unregister failed: \(error.localizedDescription)")
                let restored = await restoreRemovalState(
                    protectionEnabled: previousProtectionEnabled,
                    restoreLaunchAtLogin: launchAtLoginWasEnabled,
                    restoreHelper: false
                )
                maintenanceErrorMessage = removalFailureMessage(
                    "The helper could not be unregistered. \(error.localizedDescription)",
                    restored: restored
                )
                return
            }

            do {
                try clearLocalDataForRemoval()
            } catch {
                settingsLog.error("Local data removal failed: \(error.localizedDescription)")
                let restored = await restoreRemovalState(
                    protectionEnabled: previousProtectionEnabled,
                    restoreLaunchAtLogin: launchAtLoginWasEnabled,
                    restoreHelper: helperWasEnabled
                )
                maintenanceErrorMessage = removalFailureMessage(
                    "Ping Warden could not clear its latency session history. \(error.localizedDescription)",
                    restored: restored
                )
                return
            }
            quitting = true
            NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                NSApplication.shared.terminate(nil)
            }
        }
    }

    @MainActor
    private func restoreRemovalState(
        protectionEnabled: Bool,
        restoreLaunchAtLogin: Bool,
        restoreHelper: Bool
    ) async -> Bool {
        var restored = true

        if restoreLaunchAtLogin, SMAppService.mainApp.status != .enabled {
            do {
                try SMAppService.mainApp.register()
            } catch {
                settingsLog.error("Launch at Login rollback failed: \(error.localizedDescription)")
                restored = false
            }
        }

        if restoreHelper {
            let helperService = SMAppService.daemon(
                plistName: "com.amesvt.pingwarden.helper.plist"
            )
            if helperService.status != .enabled {
                do {
                    try helperService.register()
                } catch {
                    settingsLog.error("Helper rollback failed: \(error.localizedDescription)")
                    restored = false
                }
            }

            if helperService.status == .enabled {
                let connected = await withCheckedContinuation { continuation in
                    PingWardenMonitor.shared.registerHelper { success in
                        continuation.resume(returning: success)
                    }
                }
                restored = connected && restored
            } else {
                restored = false
            }
        }

        let protectionRestored = await protectionExperience.setPersistentProtection(
            protectionEnabled
        )
        return protectionRestored && restored
    }

    private func removalFailureMessage(_ cause: String, restored: Bool) -> String {
        if restored {
            return "\(cause) Your previous Ping Warden settings were restored, and no local data was erased."
        }
        return "\(cause) Ping Warden could not fully restore the prior state. Open Settings → Advanced, click Repair, and review Launch at Login before retrying. No local data was erased."
    }

    private func clearLocalDataForRemoval() throws {
        // App Group preferences survive app deletion.
        try ProtectedSessionStore().removeAll()
        LicenseManager.shared.resetForRemoval()
        PingWardenPreferences.shared.isCrashReportingEnabled = false
        CrashReporter.stop()
        PingWardenPreferences.shared.resetForRemoval()
        GeForceNOWDiscovery.clearCache()
        if let bundleID = Bundle.main.bundleIdentifier {
            UserDefaults.standard.removePersistentDomain(forName: bundleID)
        }
    }
}

private struct DiagnosticsResultView: View {
    let result: DiagnosticsExporter.ExportResult
    let onDone: () -> Void
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Diagnostics Snapshot Created")
                    .font(.title2)
                    .fontWeight(.semibold)
                Text(result.fileURL.path)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }

            ScrollView {
                Text(result.contents)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
            .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color(nsColor: .separatorColor)))

            HStack {
                Button(copied ? "Copied" : "Copy Contents") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(result.contents, forType: .string)
                    copied = true
                }
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([result.fileURL])
                }
                Spacer()
                Button("Done", action: onDone)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(minWidth: 560, idealWidth: 680, minHeight: 420, idealHeight: 560)
    }
}

// MARK: - About View

struct AboutView: View {

    @ScaledMetric(relativeTo: .largeTitle) private var heroIconSize: CGFloat = 64

    @ObservedObject private var license = LicenseManager.shared

    private var version: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
    }

    private var build: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                Spacer(minLength: 28)

                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: heroIconSize, height: heroIconSize)
                    .accessibilityHidden(true)

                Text("Ping Warden")
                    .font(.title)
                    .fontWeight(.semibold)
                    .padding(.top, 16)

                Text("Version \(version) (\(build))")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)

                Spacer(minLength: 28)

                Text("Keeps AWDL quiet to reduce Wi‑Fi lag while you cloud game.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Spacer(minLength: 20)

                Divider()

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        aboutLicenseLink
                        aboutWebsiteLink
                        aboutDocumentationLink
                        aboutIssueLink
                    }

                    VStack(spacing: 8) {
                        aboutLicenseLink
                        aboutWebsiteLink
                        aboutDocumentationLink
                        aboutIssueLink
                    }
                }
                .buttonStyle(.link)
                .font(.caption)
                .padding(.top, 20)

                VStack(spacing: 12) {
                    Text("Credits")
                        .font(.caption)
                        .fontWeight(.medium)
                        .foregroundStyle(.secondary)

                    VStack(spacing: 4) {
                        Link("jamestut/awdlkiller", destination: URL(string: "https://github.com/jamestut/awdlkiller") ?? URL(fileURLWithPath: "/"))
                            .font(.caption)

                        Text("AF_ROUTE monitoring concept")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    VStack(spacing: 4) {
                        Link("james-howard/AWDLControl", destination: URL(string: "https://github.com/james-howard/AWDLControl") ?? URL(fileURLWithPath: "/"))
                            .font(.caption)

                        Text("SMAppService + XPC architecture")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 12)

                Text("© 2025-2026 Oliver Ames")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.bottom, 16)
            }
            .frame(maxWidth: .infinity)
        }
        .frame(minWidth: 380, idealWidth: 420, minHeight: 420, idealHeight: 480)
        .background(.regularMaterial)
    }

    @ViewBuilder
    private var aboutLicenseLink: some View {
        if license.hasValidPaidLicense {
            Text("Licensed")
                .foregroundStyle(.secondary)
        } else {
            Button("Buy a License") {
                NSWorkspace.shared.open(LicenseManager.purchaseURL(from: "about"))
            }
        }
    }

    private var aboutWebsiteLink: some View {
        Link("Website", destination: LicenseManager.websiteURL)
    }

    private var aboutDocumentationLink: some View {
        Link(
            "Documentation",
            destination: LicenseManager.documentationURL
        )
    }

    private var aboutIssueLink: some View {
        Link("Report an Issue", destination: Self.reportIssueURL)
    }

    static let reportIssueURL = URL(string: "https://github.com/oliverames/ping-warden/issues/new/choose")!
}

// MARK: - Game Mode Detector

final class GameModeDetector: @unchecked Sendable {
    private let detectionQueue = DispatchQueue(
        label: "com.amesvt.pingwarden.game-mode-detection",
        qos: .utility
    )
    private var timer: DispatchSourceTimer?
    private var timerInterval: TimeInterval?
    private var isRunning = false
    private var isGameModeActive = false
    private let log = Logger(subsystem: "com.amesvt.pingwarden", category: "GameMode")
    private var gameCheckCache: [pid_t: Bool] = [:]
    private var appDidTerminateObserver: NSObjectProtocol?
    private var appDidActivateObserver: NSObjectProtocol?
    private var screenParametersObserver: NSObjectProtocol?
    private var selfDidBecomeActiveObserver: NSObjectProtocol?
    private var screenRecordingGranted = false
    private var inactiveSamples = 0
    private var idleStreakTicks = 0
    private var frontmostPID: pid_t?
    private var pathMonitor: NWPathMonitor?
    private var pathInterface: GameModeActivationPolicy.PathInterface = .unknown
    private var hasPathSample = false

    private static let ignoredFullscreenOwners: Set<String> = [
        "Finder",
        "Dock",
        "Window Server",
        "SystemUIServer",
        "Control Center",
        "Notification Center"
    ]

    var onGameModeChange: ((Bool) -> Void)?

    deinit {
        timer?.cancel()
        if let observer = appDidTerminateObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        if let observer = appDidActivateObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        if let observer = screenParametersObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = selfDidBecomeActiveObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func start() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.start()
            }
            return
        }

        let screenRecordingGranted = Self.hasScreenRecordingPermission()
        if !screenRecordingGranted {
            log.warning("Screen Recording permission not granted - fullscreen game detection unavailable, frontmost-app detection still active")
        }

        let initialFrontmost = NSWorkspace.shared.frontmostApplication
        let initialFrontmostPID = GameModeActivationPolicy.shouldTrackActivation(bundleIdentifier: initialFrontmost?.bundleIdentifier)
            ? initialFrontmost?.processIdentifier : nil
        detectionQueue.async { [weak self] in
            guard let self else { return }
            self.isRunning = true
            self.screenRecordingGranted = screenRecordingGranted
            self.frontmostPID = initialFrontmostPID
            self.startPathMonitor()
            self.scheduleSafetyTimer()
        }

        // macOS reuses PIDs, so entries are evicted when their process terminates.
        if appDidTerminateObserver == nil {
            appDidTerminateObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didTerminateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                guard let pid = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier else {
                    return
                }
                self?.detectionQueue.async { [weak self] in
                    self?.gameCheckCache.removeValue(forKey: pid)
                }
            }
        }

        if appDidActivateObserver == nil {
            appDidActivateObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                guard GameModeActivationPolicy.shouldTrackActivation(bundleIdentifier: app?.bundleIdentifier) else {
                    return
                }
                let pid = app?.processIdentifier
                self?.detectionQueue.async { [weak self] in
                    self?.frontmostPID = pid
                }
                self?.scheduleGameModeStatusCheck()
            }
        }

        if screenParametersObserver == nil {
            screenParametersObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.scheduleGameModeStatusCheck()
            }
        }

        if selfDidBecomeActiveObserver == nil {
            selfDidBecomeActiveObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                let granted = Self.hasScreenRecordingPermission()
                self?.detectionQueue.async { [weak self] in
                    self?.screenRecordingGranted = granted
                }
            }
        }
    }

    func stop() {
        if !Thread.isMainThread {
            DispatchQueue.main.sync { [weak self] in self?.stop() }
            return
        }

        if let observer = appDidTerminateObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            appDidTerminateObserver = nil
        }

        if let observer = appDidActivateObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            appDidActivateObserver = nil
        }

        if let observer = screenParametersObserver {
            NotificationCenter.default.removeObserver(observer)
            screenParametersObserver = nil
        }

        if let observer = selfDidBecomeActiveObserver {
            NotificationCenter.default.removeObserver(observer)
            selfDidBecomeActiveObserver = nil
        }

        detectionQueue.sync {
            isRunning = false
            timer?.cancel()
            timer = nil
            timerInterval = nil
            pathMonitor?.cancel()
            pathMonitor = nil
            pathInterface = .unknown
            hasPathSample = false
            frontmostPID = nil
            gameCheckCache.removeAll()
            inactiveSamples = 0
            idleStreakTicks = 0

            if isGameModeActive {
                isGameModeActive = false
                // Capture the handler, not self: callers release the detector right after stop().
                let handler = onGameModeChange
                DispatchQueue.main.async {
                    handler?(false)
                }
            }
        }
    }

    static func hasScreenRecordingPermission() -> Bool {
        if #available(macOS 10.15, *) {
            return CGPreflightScreenCaptureAccess()
        }
        return true
    }

    static func openScreenRecordingSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") else {
            return
        }
        NSWorkspace.shared.open(url)
    }

    private func scheduleGameModeStatusCheck() {
        detectionQueue.async { [weak self] in
            guard let self, self.isRunning else { return }
            self.idleStreakTicks = 0
            self.checkGameModeStatus()
        }
    }

    private func scheduleSafetyTimer() {
        dispatchPrecondition(condition: .onQueue(detectionQueue))
        timer?.cancel()

        let interval = GameModePollingPolicy.interval(
            isActive: isGameModeActive,
            idleStreakTicks: idleStreakTicks
        )
        timerInterval = interval
        let newTimer = DispatchSource.makeTimerSource(queue: detectionQueue)
        newTimer.schedule(
            deadline: .now() + interval,
            repeating: interval,
            leeway: .milliseconds(Int(interval * 100))
        )
        newTimer.setEventHandler { [weak self] in
            guard let self, self.isRunning else { return }
            self.checkGameModeStatus()
        }
        timer = newTimer
        newTimer.resume()
    }

    private func startPathMonitor() {
        dispatchPrecondition(condition: .onQueue(detectionQueue))
        pathMonitor?.cancel()
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self, self.isRunning else { return }
            let interface = Self.pathInterface(for: path)
            let isFirstSample = !self.hasPathSample
            guard isFirstSample || interface != self.pathInterface else { return }
            self.hasPathSample = true
            self.pathInterface = interface
            self.log.info("Network path is now \(String(describing: interface), privacy: .public)")
            self.checkGameModeStatus()
        }
        monitor.start(queue: detectionQueue)
        pathMonitor = monitor
    }

    private static func pathInterface(for path: NWPath) -> GameModeActivationPolicy.PathInterface {
        guard path.status == .satisfied else { return .unknown }
        if path.usesInterfaceType(.wifi) { return .wifi }
        if path.usesInterfaceType(.wiredEthernet) { return .wired }
        return .other
    }

    private func checkGameModeStatus() {
        dispatchPrecondition(condition: .onQueue(detectionQueue))
        let frontmostIsGame = frontmostPID.map { isAppAGame(pid: $0) } ?? false
        // Without Screen Recording the window list carries no owner info.
        let fullscreenGame = frontmostIsGame ? false
            : (screenRecordingGranted && isAnyAppFullscreen())
        let engage = GameModeActivationPolicy.shouldEngage(
            frontmostIsGame: frontmostIsGame,
            fullscreenGamePresent: fullscreenGame,
            pathInterface: pathInterface
        )

        if engage {
            inactiveSamples = 0
            idleStreakTicks = 0
            if !isGameModeActive {
                isGameModeActive = true
                log.info("Game Mode detected: true")
                scheduleSafetyTimer()
                DispatchQueue.main.async { [weak self] in
                    self?.onGameModeChange?(true)
                }
            }
            return
        }

        guard isGameModeActive else {
            inactiveSamples = 0
            idleStreakTicks += 1
            let tierInterval = GameModePollingPolicy.interval(
                isActive: false,
                idleStreakTicks: idleStreakTicks
            )
            if tierInterval != timerInterval {
                scheduleSafetyTimer()
            }
            return
        }

        inactiveSamples += 1
        idleStreakTicks += 1
        guard inactiveSamples >= 2 else {
            return
        }

        inactiveSamples = 0
        isGameModeActive = false
        log.info("Game Mode detected: false")
        scheduleSafetyTimer()
        DispatchQueue.main.async { [weak self] in
            self?.onGameModeChange?(false)
        }
    }

    private func isAnyAppFullscreen() -> Bool {
        let displayBounds = Self.activeDisplayBounds()
        guard !displayBounds.isEmpty else { return false }

        guard let windowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }

        for window in windowList {
            guard let layer = window[kCGWindowLayer as String] as? Int32,
                  layer == 0 else {
                continue
            }

            guard let boundsDict = window[kCGWindowBounds as String] as? [String: CGFloat],
                  let x = boundsDict["X"],
                  let y = boundsDict["Y"],
                  let width = boundsDict["Width"],
                  let height = boundsDict["Height"] else {
                continue
            }

            let windowFrame = CGRect(x: x, y: y, width: width, height: height)

            if Self.windowFrameCoversAnyDisplay(windowFrame, displayBounds: displayBounds) {
                guard let ownerName = window[kCGWindowOwnerName as String] as? String,
                      let ownerPID = window[kCGWindowOwnerPID as String] as? pid_t else {
                    continue
                }

                guard ownerPID != ProcessInfo.processInfo.processIdentifier else {
                    continue
                }

                if Self.ignoredFullscreenOwners.contains(ownerName) {
                    continue
                }

                if isAppAGame(pid: ownerPID) {
                    log.debug("Fullscreen game detected: \(ownerName)")
                    return true
                } else {
                    log.debug("Fullscreen app '\(ownerName)' is not a game, ignoring")
                }
            }
        }

        return false
    }

    private static func activeDisplayBounds() -> [CGRect] {
        var displayCount: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &displayCount) == .success, displayCount > 0 else { return [] }

        var displays = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        guard CGGetActiveDisplayList(displayCount, &displays, &displayCount) == .success else { return [] }

        return displays.prefix(Int(displayCount)).map { CGDisplayBounds($0) }
    }

    private static func windowFrameCoversAnyDisplay(_ windowFrame: CGRect, displayBounds: [CGRect]) -> Bool {
        displayBounds.contains { displayFrame in
            let intersection = windowFrame.intersection(displayFrame)
            guard !intersection.isNull, !intersection.isEmpty else {
                return false
            }
            return intersection.width >= displayFrame.width * 0.95 &&
                   intersection.height >= displayFrame.height * 0.95
        }
    }

    private func isAppAGame(pid: pid_t) -> Bool {
        if let cached = gameCheckCache[pid] {
            return cached
        }
        let result = isAppAGameUncached(pid: pid)
        gameCheckCache[pid] = result
        return result
    }

    private func isAppAGameUncached(pid: pid_t) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid),
              let bundleURL = app.bundleURL else {
            log.debug("Could not get bundle for PID \(pid)")
            return false
        }

        guard let bundle = Bundle(url: bundleURL),
              let infoPlist = bundle.infoDictionary else {
            log.debug("Could not load Info.plist for bundle: \(bundleURL.lastPathComponent)")
            return false
        }

        // Subcategories such as "public.app-category.action-games" do not share the generic "public.app-category.games" prefix.
        if let categoryType = infoPlist["LSApplicationCategoryType"] as? String {
            let isGameCategory = categoryType == "public.app-category.games" ||
                (categoryType.hasPrefix("public.app-category.") && categoryType.hasSuffix("-games"))
            if isGameCategory {
                log.debug("App \(bundleURL.lastPathComponent) has game category (\(categoryType))")
                return true
            }
        }

        if let supportsGameMode = infoPlist["LSSupportsGameMode"] as? Bool, supportsGameMode {
            log.debug("App \(bundleURL.lastPathComponent) supports Game Mode")
            return true
        }

        return false
    }
}
// MARK: - Previews

#Preview("General Settings") {
    GeneralSettingsContent()
        .frame(width: 450, height: 400)
        .background(.regularMaterial)
}

#Preview("Automation Settings") {
    AutomationSettingsContent()
        .frame(width: 450, height: 300)
        .background(.regularMaterial)
}

#Preview("License Settings") {
    LicenseSettingsContent()
        .frame(width: 450, height: 350)
        .background(.regularMaterial)
}

#Preview("Advanced Settings") {
    AdvancedSettingsContent()
        .frame(width: 450, height: 350)
        .background(.regularMaterial)
}

#Preview("About View") {
    AboutView()
}
