setvbuf(stdout, nil, _IONBF, 0)

do {
    MainActor.assumeIsolated { resetAll() }
    PingWardenPreferences.shared.lastKnownState = "down"
    HarnessInterface.flagsLine = upLine
    let first = launch { await coordinator.setPersistentProtection(false) }
    let connection = awaitConnection()
    awaitCommands(on: connection)
    check(connection.helper.commands.map(\.0) == [true], "B1: Off must send a stop even when awdl0 reads up")
    take(connection.helper, \.commands).1(true)
    spin(until: { first.withValue { $0 } != nil }, timeout: 2)
    check(first.withValue { $0 } == true, "B1: an answered stop reports success")
    check(PingWardenPreferences.shared.lastKnownState == "up", "B1: the helper's reply records awdl0 up")

    HarnessInterface.flagsLine = downLine
    let second = launch { await coordinator.setPersistentProtection(false) }
    let secondConnection = awaitConnection()
    awaitCommands(on: secondConnection)
    check(secondConnection.helper.commands.map(\.0) == [true],
          "B1: a stored lastKnownState of up must not skip the next stop")
    take(secondConnection.helper, \.commands).1(true)
    spin(until: { second.withValue { $0 } != nil }, timeout: 2)
}

do {
    MainActor.assumeIsolated { resetAll() }
    let connection = MainActor.assumeIsolated { turnOnThroughCoordinator() }
    let echo = launchVoid { await coordinator.handleExternallyAppliedProtectionState(true) }
    spin(until: { echo.withValue { $0 } }, timeout: 1)
    if !connection.helper.states.isEmpty { connection.helper.states.removeFirst()(true) }
    spin()
    check(monitor.isMonitoringActive, "B4: the app's own echo must not demote confirmed protection")
    let before = connection.helper.commands.count
    let off = launch { await coordinator.setPersistentProtection(false) }
    spin()
    let offConnection = monitor.harnessConnection
    let stops = (offConnection === connection)
        ? connection.helper.commands.dropFirst(before).map(\.0)
        : (offConnection?.helper.commands.map(\.0) ?? [])
    check(stops == [true], "B1: Off after an echo must send the helper a stop")
    settle()
    spin(until: { off.withValue { $0 } != nil }, timeout: 2)
}

do {
    MainActor.assumeIsolated { resetAll() }
    PingWardenPreferences.shared.isMonitoringEnabled = true
    PingWardenPreferences.shared.effectiveMonitoringEnabled = true
    PingWardenPreferences.shared.lastKnownState = "unknown"
    HarnessInterface.flagsLine = upLine
    let alerts = NSAlert.messages.count
    let started = Date()
    let off = launch { await coordinator.setPersistentProtection(false) }
    let connection = awaitConnection()
    awaitCommands(on: connection)
    check(connection.helper.commands.map(\.0) == [true], "B1: Off asks the helper first")
    connection.failProxies(code: xpcConnectionInvalid)
    spin(until: { off.withValue { $0 } != nil }, timeout: 3)
    check(off.withValue { $0 } == true, "B1: a rejected stop with awdl0 up and nothing requested reports success")
    check(Date().timeIntervalSince(started) < 2, "B1: an XPC error must end the wait at once")
    check(!PingWardenPreferences.shared.isMonitoringEnabled
          && !PingWardenPreferences.shared.effectiveMonitoringEnabled
          && PingWardenPreferences.shared.lastKnownState == "up",
          "B1: the quiet success records protection off and awdl0 up")
    check(MainActor.assumeIsolated { coordinator.lastError } == nil, "B1: the quiet success shows no error")
    check(NSAlert.messages.count == alerts, "B1: the quiet success raises no alert")
}

do {
    MainActor.assumeIsolated { resetAll() }
    monitor.harnessCommandTimeout(1.0)
    defer { monitor.harnessCommandTimeout(15.0) }
    PingWardenPreferences.shared.isMonitoringEnabled = true
    HarnessInterface.flagsLine = upLine
    let alerts = NSAlert.messages.count
    let off = launch { await coordinator.setPersistentProtection(false) }
    spin(until: { off.withValue { $0 } != nil }, timeout: 6)
    check(off.withValue { $0 } == true, "B1: a timed-out stop with awdl0 up and nothing requested reports success")
    check(NSAlert.messages.count == alerts, "B1: a timed-out stop raises no alert")
    check(!PingWardenPreferences.shared.isMonitoringEnabled, "B1: the quiet success clears the saved intent")
}

do {
    MainActor.assumeIsolated { resetAll() }
    PingWardenPreferences.shared.isMonitoringEnabled = true
    HarnessInterface.flagsLine = downLine
    let off = launch { await coordinator.setPersistentProtection(false) }
    spin()
    monitor.harnessConnection?.failProxies(code: xpcConnectionInvalid)
    spin(until: { off.withValue { $0 } != nil }, timeout: 3)
    let message = MainActor.assumeIsolated { coordinator.lastError } ?? ""
    check(off.withValue { $0 } == false, "B1: a silent stop with awdl0 down still fails")
    check(message.contains("Repair") && !message.contains("Quit"),
          "B14: a silent-helper Off failure points to Repair, not to quitting")
    check(PingWardenPreferences.shared.isMonitoringEnabled, "B1: a failed Off keeps the saved intent")
}

do {
    MainActor.assumeIsolated { resetAll() }
    let connection = MainActor.assumeIsolated { turnOnThroughCoordinator() }
    HarnessInterface.flagsLine = upLine
    let off = launch { await coordinator.setPersistentProtection(false) }
    awaitCommands(on: connection)
    check(connection.helper.commands.map(\.0) == [true], "B1: Off stops confirmed protection")
    connection.failProxies(code: xpcConnectionInvalid)
    spin(until: { off.withValue { $0 } != nil }, timeout: 3)
    check(off.withValue { $0 } == false, "B1: a requested protection's failed stop is never reported as success")
}

do {
    MainActor.assumeIsolated { resetAll() }
    PingWardenPreferences.shared.isMonitoringEnabled = true
    MainActor.assumeIsolated { coordinator.noteHelperNotResponding() }
    let presentation = MainActor.assumeIsolated { coordinator.menuPresentation() }
    let action = MainActor.assumeIsolated { coordinator.toggleAction() }
    check(presentation.protectionTitle == action.menuTitle, "B2: the menu title comes from the toggle decision")
    check(action == .turnOff, "B2: with protection wanted, the toggle turns it off")
    check(presentation.statusTitle == "Status: Not Protected, Helper Not Responding",
          "B2: with no command in flight the status is honest, not Turning On")

    let enable = launch { await coordinator.setPersistentProtection(true) }
    spin()
    check(MainActor.assumeIsolated { coordinator.menuPresentation().statusTitle } == "Status: Turning On Protection",
          "B2: Turning On appears while the command is pending")
    settle()
    spin(until: { enable.withValue { $0 } != nil }, timeout: 2)
    check(MainActor.assumeIsolated { coordinator.toggleAction() } == .turnOff, "B2: protection on means the toggle turns it off")
}

do {
    MainActor.assumeIsolated { resetAll() }
    PingWardenPreferences.shared.isMonitoringEnabled = true
    monitor.startMonitoring(persistUserPreference: false)
    spin()
    check(MainActor.assumeIsolated { coordinator.menuPresentation().statusTitle } == "Status: Turning On Protection",
          "B2: the init restore's pending enable reads as Turning On")
    monitor.harnessConnection?.failProxies(code: xpcConnectionInvalid)
    spin(0.2)
    check(MainActor.assumeIsolated { coordinator.menuPresentation().statusTitle } != "Status: Turning On Protection",
          "B2: once the enable fails, Turning On disappears")
    settle()
}

do {
    MainActor.assumeIsolated { resetAll() }
    PingWardenPreferences.shared.isMonitoringEnabled = true
    HarnessInterface.flagsLine = upLine
    monitor.startMonitoring(persistUserPreference: false)
    let a = launch { await coordinator.setPersistentProtection(true) }
    let b = launch { await coordinator.setPersistentProtection(true) }
    let connection = awaitConnection()
    awaitCommands(on: connection)
    spin(0.05)
    check(connection.helper.commands.map(\.0) == [false], "B12: launch sends one enable, not three")
    check(MainActor.assumeIsolated { coordinator.isBusy }, "B12: the coordinator stays busy while the shared enable is in flight")
    let off = launch { await coordinator.setPersistentProtection(false) }
    spin()
    check(connection.helper.commands.map(\.0) == [false, true], "B12: Off during a pending enable sends a stop")
    take(connection.helper, \.commands).1(true)
    spin()
    take(connection.helper, \.commands).1(true)
    spin(until: { off.withValue { $0 } != nil && a.withValue { $0 } != nil && b.withValue { $0 } != nil }, timeout: 3)
    check(off.withValue { $0 } == true, "B12: the latest Off succeeds")
    check(!monitor.isMonitoringActive && !monitor.isMonitoringRequested, "B12: the late enable must not turn protection back on")
    check(!PingWardenPreferences.shared.isMonitoringEnabled, "B12: the saved intent ends off")
    check(MainActor.assumeIsolated { coordinator.transition } == .idle, "B12: no transition is left behind")
}

do {
    MainActor.assumeIsolated { resetAll() }
    let connection = MainActor.assumeIsolated { turnOnThroughCoordinator() }
    let off = launch { await coordinator.setPersistentProtection(false) }
    spin()
    let pause = launchVoid { await coordinator.pauseForTenMinutes() }
    spin()
    check(connection.helper.commands.map(\.0) == [true, true], "B12: the Off's stop and the newer pause's stop are queued")
    take(connection.helper, \.commands).1(true)
    spin()
    check(off.withValue { $0 } != nil, "B12: the superseded Off completes")
    check(MainActor.assumeIsolated { coordinator.transition } == .disablingProtection,
          "B12: the superseded Off must not release the newer pause's transition")
    check(MainActor.assumeIsolated { coordinator.isBusy }, "B12: controls stay disabled while the pause's stop is in flight")
    take(connection.helper, \.commands).1(true)
    spin(until: { pause.withValue { $0 } }, timeout: 2)
    check(MainActor.assumeIsolated { coordinator.transition } == .idle, "B12: the owner releases its transition")
    check(MainActor.assumeIsolated { coordinator.isPauseActive }, "B12: the pause holds")
}

do {
    MainActor.assumeIsolated { resetAll() }
    let start = launchVoid { await coordinator.setGameModeActive(true) }
    let connection = awaitConnection()
    awaitCommands(on: connection)
    check(connection.helper.commands.map(\.0) == [false], "B13: Game Mode sends an enable")
    let end = launchVoid { await coordinator.setGameModeActive(false) }
    spin()
    check(connection.helper.commands.map(\.0) == [false, true], "B13: ending Game Mode mid-enable sends a stop")
    take(connection.helper, \.commands).1(true)
    spin()
    take(connection.helper, \.commands).1(true)
    spin(until: { start.withValue { $0 } && end.withValue { $0 } }, timeout: 2)
    check(!monitor.isMonitoringActive && !monitor.isMonitoringRequested, "B13: the late enable must not leave protection on without an owner")
    check(MainActor.assumeIsolated { session.phase } == .idle, "B13: no session starts after Game Mode ended")
}

do {
    MainActor.assumeIsolated { resetAll() }
    monitor.harnessDefaultReplies()
    let token = monitor.addStateObserver { Task { @MainActor in coordinator.refreshFromMonitor() } }
    defer { monitor.removeStateObserver(token) }
    let started = launchVoid { await coordinator.setGameModeActive(true) }
    let first = awaitConnection()
    awaitCommands(on: first)
    take(first.helper, \.commands).1(true)
    spin(until: { started.withValue { $0 } }, timeout: 2)
    check(MainActor.assumeIsolated { session.isActive }, "B3: the Game Mode session starts")
    first.helper.versions.forEach { $0("fixture-helper") }
    first.helper.versions.removeAll()
    spin()
    first.interruptionHandler?()
    spin(0.2)
    check(MainActor.assumeIsolated { session.isActive }, "B3: a helper restart must not end the session")
    check(monitor.isMonitoringRequested, "B3: protection stays requested while reconnecting")
    check(MainActor.assumeIsolated { coordinator.menuPresentation().statusTitle } == "Status: Restoring Protection",
          "B3: the status says protection is being restored")
    let replacement = awaitConnection(replacing: first)
    check(replacement !== first, "B3: the reconnect builds a replacement connection")
    awaitVersionRequests(on: replacement)
    take(replacement.helper, \.versions)("fixture-helper")
    spin()
    check(replacement.helper.commands.map(\.0) == [false], "B3: the replacement reasserts protection")
    take(replacement.helper, \.commands).1(true)
    spin()
    check(monitor.isMonitoringActive && MainActor.assumeIsolated { session.isActive },
          "B3: protection and the session both survive the restart")
    check(MainActor.assumeIsolated { session.interruptionsNoted } >= 1, "B3: the recap records the interruption")
    check(MainActor.assumeIsolated { session.endings }.isEmpty, "B3: the session did not end")
}

do {
    MainActor.assumeIsolated { resetAll() }
    let token = monitor.addStateObserver { Task { @MainActor in coordinator.refreshFromMonitor() } }
    defer { monitor.removeStateObserver(token) }
    let started = launchVoid { await coordinator.setGameModeActive(true) }
    let first = awaitConnection()
    awaitCommands(on: first)
    take(first.helper, \.commands).1(true)
    spin(until: { started.withValue { $0 } }, timeout: 2)
    let alerts = NSAlert.messages.count
    first.interruptionHandler?()
    spin()
    for delay in [1.05, 2.05, 4.05] {
        spin(delay)
        monitor.harnessConnection?.invalidationHandler?()
        spin()
    }
    spin(0.2)
    check(!monitor.isMonitoringRequested, "B3: exhausted retries give the request up")
    check(MainActor.assumeIsolated { session.endings }.first.map { $0.0 == .protectionFailed && $0.1 } == true,
          "B3: the session ends as interrupted once the monitor gives up")
    check(NSAlert.messages.count == alerts, "B8: reconnect exhaustion raises no alert")
    check(MainActor.assumeIsolated { coordinator.lastError }?.contains("click Repair") == true,
          "B8/B14: exhaustion is published where errors show, pointing to Repair")
}

do {
    MainActor.assumeIsolated { resetAll() }
    let connection = MainActor.assumeIsolated { turnOnThroughCoordinator() }
    connection.interruptionHandler?()
    spin(1.1)
    check(monitor.harnessRetries == 1, "B3: the first drop uses one retry")
    spin(0.3)
    check(monitor.harnessRetries == 2, "B3: a silent replacement consumes the next retry")
    settle()
}

do {
    MainActor.assumeIsolated { resetAll() }
    let connection = MainActor.assumeIsolated { turnOnThroughCoordinator() }
    LicenseManager.shared.canEnableProtection = false
    let done = launchVoid { await coordinator.handleLicenseReverification() }
    spin()
    take(connection.helper, \.commands).1(true)
    spin(until: { done.withValue { $0 } }, timeout: 2)
    let before = MainActor.assumeIsolated { coordinator.lastError }
    let echo = launchVoid {
        await coordinator.handleExternallyAppliedProtectionState(PingWardenPreferences.shared.effectiveMonitoringEnabled)
    }
    spin(until: { echo.withValue { $0 } }, timeout: 1)
    let after = MainActor.assumeIsolated { coordinator.lastError }
    check(before?.contains("license") == true && after == before, "B4: the echo must not clear the license message")
    check(connection.helper.states.isEmpty, "B4: the echo must not start an adoption query")
}

do {
    MainActor.assumeIsolated { resetAll() }
    let connection = MainActor.assumeIsolated { turnOnThroughCoordinator() }
    let change = launchVoid { await coordinator.handleExternallyAppliedProtectionState(false) }
    spin(until: { change.withValue { $0 } }, timeout: 1)
    check(!connection.helper.states.isEmpty, "B4: a widget's change is confirmed with the helper")
    connection.helper.states.forEach { $0(true) }
    connection.helper.states.removeAll()
    spin()
    check(!monitor.isMonitoringRequested, "B4: the widget's Off is adopted")
}

do {
    MainActor.assumeIsolated { resetAll() }
    setFixtureHelperBundle(installed: true)
    defer { setFixtureHelperBundle(installed: false) }
    SMAppService.fixtureAllowsRegistration = true
    let results = LockedValue<[String]>([])
    monitor.repairHelperRegistration(presentsErrors: false) { ok in results.withValue { $0.append("first=\(ok)") } }
    spin(0.05)
    check(monitor.isRepairingHelper && MainActor.assumeIsolated { coordinator.isRepairingHelper },
          "B5: repair in progress is exposed to the UI")
    monitor.repairHelperRegistration(presentsErrors: false) { ok in results.withValue { $0.append("second=\(ok)") } }
    spin(until: { SMAppService.registerCalls >= 1 }, timeout: 4)
    FakeHelper.autoReplyVersion = "fixture-helper"
    spin(until: { results.withValue { $0 }.count == 2 }, timeout: 5)
    check(results.withValue { $0 }.sorted() == ["first=true", "second=true"], "B5: both callers get the shared result")
    check(SMAppService.unregisterCalls == 1 && SMAppService.registerCalls == 1, "B5: overlapping repairs rebuild once")
    check(!monitor.isRepairingHelper, "B5: repair in progress clears when it ends")
}

do {
    MainActor.assumeIsolated { resetAll() }
    setFixtureHelperBundle(installed: true)
    defer { setFixtureHelperBundle(installed: false) }
    let confirmedConnection = MainActor.assumeIsolated { turnOnThroughCoordinator() }
    SMAppService.fixtureAllowsRegistration = true
    SMAppService.statusAfterRegister = .requiresApproval
    NSXPCConnection.invalidateWhenUnregistered = true
    SMAppService.onUnregister = { DispatchQueue.main.async { confirmedConnection.interruptionHandler?() } }
    let alerts = NSAlert.messages.count
    let result = LockedValue<Bool?>(nil)
    monitor.repairHelperRegistration(presentsErrors: false) { ok in result.withValue { $0 = ok } }
    DispatchQueue.main.asyncAfter(deadline: .now() + 8.5) {
        SMAppService.fixtureStatus = .enabled
        FakeHelper.autoReplyVersion = "fixture-helper"
    }
    spin(until: { result.withValue { $0 } != nil }, timeout: 14)
    spin(0.1)
    check(result.withValue { $0 } == true, "B6: the repair succeeds")
    check(NSAlert.messages.count == alerts, "B6: no alert fires during the repair")
    check(automatedErrors.filter { $0.contains("Lost connection") }.isEmpty, "B6: no lost-connection error during the repair")
    check(monitor.harnessRetries == 0, "B6: a successful repair resets the retry count")
    let reasserts = monitor.harnessConnection?.helper.commands.map(\.0) ?? []
    check(reasserts == [false], "B6: the repaired helper is asked to restore protection")
    settle()
    check(monitor.isMonitoringActive, "B6: protection is restored after the repair")
}

do {
    MainActor.assumeIsolated { resetAll() }
    _ = MainActor.assumeIsolated { turnOnThroughCoordinator() }
    monitor.harnessSetRetries(2)
    FakeHelper.autoReplyVersion = "fixture-helper"
    let result = LockedValue<Bool?>(nil)
    monitor.repairHelperRegistration(presentsErrors: false) { ok in result.withValue { $0 = ok } }
    spin(until: { result.withValue { $0 } != nil }, timeout: 3)
    check(result.withValue { $0 } == true, "B6: an answering helper repairs as success")
    check(monitor.harnessRetries == 0, "B6: a successful repair resets the retry count")
    settle()
}

do {
    let action = ProtectionExperiencePolicy.launchIntentAction(
        persistentProtectionEnabled: true,
        licenseAllowsProtection: true,
        helperRegistered: false
    )
    check(action == .waitForSetup, "B7: a saved intent waits for Finish Setup when the helper is not approved")
    MainActor.assumeIsolated { resetAll() }
    SMAppService.fixtureStatus = .requiresApproval
    monitor.refreshHelperStatus()
    PingWardenPreferences.shared.isMonitoringEnabled = true
    MainActor.assumeIsolated { coordinator.noteSetupIncomplete() }
    spin(0.2)
    check(SMAppService.openSettingsCalls == 0, "B7: launch must not open Login Items")
    check(MainActor.assumeIsolated { coordinator.menuPresentation().protectionTitle } == "Finish Setup…",
          "B7: the menu offers Finish Setup")
    check(MainActor.assumeIsolated { coordinator.lastError } == ProtectionFailureCopy.setupIncomplete,
          "B7: the reason protection is off is shown")
}

do {
    MainActor.assumeIsolated { resetAll() }
    let alerts = NSAlert.messages.count
    let start = launchVoid { await coordinator.setGameModeActive(true) }
    spin()
    take(awaitConnection().helper, \.commands).1(false)
    spin(until: { start.withValue { $0 } }, timeout: 2)
    check(NSAlert.messages.count == alerts, "B8: a failed Game Mode enable raises no alert")
    check(MainActor.assumeIsolated { coordinator.lastError }?.contains("latency session did not start") == true,
          "B8: the Game Mode failure is published to the coordinator")
}

do {
    MainActor.assumeIsolated { resetAll() }
    setFixtureHelperBundle(installed: false)
    SMAppService.fixtureStatus = .notRegistered
    let alerts = NSAlert.messages.count
    let result = LockedValue<Bool?>(nil)
    monitor.registerHelper(presentsErrors: false) { ok in result.withValue { $0 = ok } }
    spin()
    check(result.withValue { $0 } == false, "B8: a missing helper bundle fails registration")
    check(NSAlert.messages.count == alerts, "B8: presentsErrors false raises no alert")
    check(monitor.lastSetupFailureMessage?.contains("reinstall") == true, "B8: the specific failure is kept for the caller")
}

do {
    MainActor.assumeIsolated { resetAll() }
    PingWardenPreferences.shared.isMonitoringEnabled = true
    MainActor.assumeIsolated { coordinator.noteHelperNotResponding() }
    check(MainActor.assumeIsolated { coordinator.lastError } == ProtectionFailureCopy.helperNotResponding,
          "B9: setup shows the not-responding message")
    let probe = LockedValue<Bool?>(nil)
    monitor.confirmHelperResponds(attempts: 1) { ok in probe.withValue { $0 = ok } }
    let connection = awaitConnection()
    awaitVersionRequests(on: connection)
    take(connection.helper, \.versions)("fixture-helper")
    spin(0.2)
    check(probe.withValue { $0 } == true, "B9: the probe sees the helper answer")
    check(MainActor.assumeIsolated { coordinator.lastError } == nil, "B9: a helper reply clears the not-responding message")
    check(connection.helper.commands.map(\.0) == [false], "B9: the saved intent is retried once the helper answers")
    settle()
    check(monitor.isMonitoringActive, "B9: the retried intent turns protection on")
}

do {
    MainActor.assumeIsolated { resetAll() }
    PingWardenPreferences.shared.isMonitoringEnabled = true
    let enable = launch { await coordinator.setPersistentProtection(true) }
    spin()
    take(awaitConnection().helper, \.commands).1(false)
    spin(until: { enable.withValue { $0 } != nil }, timeout: 2)
    spin(0.2)
    check(monitor.harnessConnection?.helper.commands.isEmpty == true, "B9: a declining helper is not retried automatically")
}

do {
    MainActor.assumeIsolated { resetAll() }
    let pending = launch { await coordinator.setPersistentProtection(true) }
    let connection = awaitConnection()
    awaitCommands(on: connection)
    let quit = LockedValue(false)
    let waiting = MainActor.assumeIsolated {
        coordinator.prepareForTermination { quit.withValue { $0 = true } }
    }
    check(waiting, "B11: quit waits while an enable is pending")
    check(connection.helper.commands.map(\.0) == [false, true], "B11: quit sends a stop behind the pending enable")
    spin(0.1)
    check(!quit.withValue { $0 }, "B11: quit waits for the stop's reply")
    take(connection.helper, \.commands).1(true)
    take(connection.helper, \.commands).1(true)
    spin(0.1)
    check(quit.withValue { $0 }, "B11: the stop's reply lets quit proceed")
    spin(until: { pending.withValue { $0 } != nil }, timeout: 2)
    check(!monitor.isMonitoringActive, "B11: the late enable does not outlive quit")
    let later = launch { await coordinator.setPersistentProtection(true) }
    spin(until: { later.withValue { $0 } != nil }, timeout: 1)
    check(later.withValue { $0 } == false && monitor.harnessConnection?.helper.commands.isEmpty == true,
          "B11: no new enable starts while quitting")
}

do {
    MainActor.assumeIsolated { resetAll() }
    _ = MainActor.assumeIsolated { turnOnThroughCoordinator() }
    let quit = LockedValue(false)
    let started = Date()
    let waiting = MainActor.assumeIsolated {
        coordinator.prepareForTermination { quit.withValue { $0 = true } }
    }
    check(waiting, "B11: quit waits while protection is on")
    spin(until: { quit.withValue { $0 } }, timeout: 3)
    let elapsed = Date().timeIntervalSince(started)
    check(quit.withValue { $0 } && elapsed >= 1.4 && elapsed < 2.5, "B11: quit proceeds after about 1.5 seconds without a reply")
    let nothingHeld = MainActor.assumeIsolated {
        coordinator.harnessReset()
        monitor.harnessReset()
        return coordinator.prepareForTermination { }
    }
    check(!nothingHeld, "B11: quit does not wait when nothing is held")
    settle()
}

do {
    MainActor.assumeIsolated { resetAll() }
    let connection = MainActor.assumeIsolated { turnOnThroughCoordinator() }
    MainActor.assumeIsolated { coordinator.terminationCancelGrace = 0.3 }
    let quit = LockedValue(false)
    let waiting = MainActor.assumeIsolated {
        coordinator.prepareForTermination { quit.withValue { $0 = true } }
    }
    check(waiting, "B11-cancel: quit waits while protection is on")
    awaitCommands(on: connection)
    check(connection.helper.commands.map(\.0) == [true], "B11-cancel: quit sends a stop")
    take(connection.helper, \.commands).1(true)
    spin(until: { quit.withValue { $0 } }, timeout: 2)
    check(quit.withValue { $0 }, "B11-cancel: the stop's reply lets quit proceed")
    check(MainActor.assumeIsolated { coordinator.isTerminating }, "B11-cancel: quitting blocks new actions at first")
    spin(until: { !MainActor.assumeIsolated { coordinator.isTerminating } }, timeout: 2)
    check(!MainActor.assumeIsolated { coordinator.isTerminating },
          "B11-cancel: a quit without applicationWillTerminate is treated as cancelled")
    awaitCommands(on: connection)
    check(connection.helper.commands.map(\.0) == [false],
          "B11-cancel: recovery restores the saved protection choice")
    if !connection.helper.commands.isEmpty { take(connection.helper, \.commands).1(true) }
    spin(until: { monitor.isMonitoringActive }, timeout: 2)
    check(monitor.isMonitoringActive && PingWardenPreferences.shared.isMonitoringEnabled,
          "B11-cancel: protection is on again after the cancelled quit")
    settle()
}

do {
    MainActor.assumeIsolated { resetAll() }
    _ = MainActor.assumeIsolated { turnOnThroughCoordinator() }
    MainActor.assumeIsolated { coordinator.terminationCancelGrace = 0.2 }
    let quit = LockedValue(false)
    _ = MainActor.assumeIsolated {
        coordinator.prepareForTermination { quit.withValue { $0 = true } }
    }
    settle()
    spin(until: { quit.withValue { $0 } }, timeout: 2)
    MainActor.assumeIsolated { coordinator.finishForTermination() }
    spin(0.5)
    check(MainActor.assumeIsolated { coordinator.isTerminating },
          "B11-commit: applicationWillTerminate keeps the app quitting")
    let later = launch { await coordinator.setPersistentProtection(true) }
    spin(until: { later.withValue { $0 } != nil }, timeout: 1)
    check(later.withValue { $0 } == false, "B11-commit: no enable starts after a committed quit")
    settle()
}

do {
    MainActor.assumeIsolated { resetAll() }
    MainActor.assumeIsolated { coordinator.terminationCancelGrace = 0.2 }
    let waiting = MainActor.assumeIsolated { coordinator.prepareForTermination { } }
    check(!waiting, "B11-idle: quit does not wait when nothing is held")
    spin(until: { !MainActor.assumeIsolated { coordinator.isTerminating } }, timeout: 2)
    check(!MainActor.assumeIsolated { coordinator.isTerminating },
          "B11-idle: an abandoned immediate quit also recovers")
    settle()
}

do {
    MainActor.assumeIsolated { resetAll() }
    PingWardenPreferences.shared.isMonitoringEnabled = true
    MainActor.assumeIsolated { coordinator.harnessSetPause(until: Date().addingTimeInterval(-5)) }
    let wake = launchVoid { await coordinator.handleSystemWake() }
    let wakeConnection = awaitConnection()
    awaitCommands(on: wakeConnection)
    check(wakeConnection.helper.commands.map(\.0) == [false], "B16: an expired pause resumes protection on wake")
    settle()
    spin(until: { wake.withValue { $0 } }, timeout: 2)
    check(MainActor.assumeIsolated { coordinator.pauseUntil } == nil, "B16: the expired pause is cleared")

    MainActor.assumeIsolated { resetAll() }
    PingWardenPreferences.shared.isMonitoringEnabled = true
    MainActor.assumeIsolated { coordinator.harnessSetPause(until: Date().addingTimeInterval(300)) }
    let wakeDuringPause = launchVoid { await coordinator.handleSystemWake() }
    spin(until: { wakeDuringPause.withValue { $0 } }, timeout: 1)
    check((monitor.harnessConnection?.helper.commands ?? []).isEmpty, "B16: an active pause stays paused on wake")

    MainActor.assumeIsolated { resetAll() }
    PingWardenPreferences.shared.isMonitoringEnabled = true
    let wakeWithIntent = launchVoid { await coordinator.handleSystemWake() }
    let intentConnection = awaitConnection()
    awaitCommands(on: intentConnection)
    check(intentConnection.helper.commands.map(\.0) == [false], "B16: wake reconciles a saved intent")
    settle()
    spin(until: { wakeWithIntent.withValue { $0 } }, timeout: 2)
}

do {
    MainActor.assumeIsolated { resetAll() }
    FakeHelper.answersStatus = false
    monitor.harnessDefaultReplies()
    defer { monitor.harnessFastReplies() }
    let result = LockedValue<(Bool, String)?>(nil)
    let started = Date()
    _ = monitor.harnessConnection
    DispatchQueue.global().async {
        let check = monitor.performHealthCheck()
        result.withValue { $0 = (check.isHealthy, check.message) }
    }
    spin(0.1)
    monitor.harnessConnection?.failProxies(code: xpcConnectionInvalid)
    spin(until: { result.withValue { $0 } != nil }, timeout: 5)
    let outcome = result.withValue { $0 }
    check(outcome?.0 == false, "Cross-lane: a rejected helper fails the test")
    check(outcome?.1.contains("connection to the helper was invalid") == true && outcome?.1.contains("rejected") == false,
          "Cross-lane: the helper test reports an invalid connection without inventing rejection")
    check(Date().timeIntervalSince(started) < 1.5, "Cross-lane: a rejection does not wait out both timeouts")
}

do {
    MainActor.assumeIsolated { resetAll() }
    _ = MainActor.assumeIsolated { turnOnThroughCoordinator() }
    FakeHelper.autoReplyVersion = "fixture-helper"
    HarnessInterface.flagsLine = "ifconfig: interface awdl0 does not exist"
    let result = LockedValue<(Bool, String)?>(nil)
    DispatchQueue.global().async {
        let check = monitor.performHealthCheck()
        result.withValue { $0 = (check.isHealthy, check.message) }
    }
    spin(until: { result.withValue { $0 } != nil }, timeout: 5)
    check(result.withValue { $0 }?.0 == true, "B14: a Mac without awdl0 passes the helper test")
    check(result.withValue { $0 }?.1.contains("still up") == false, "B14: a missing awdl0 is not reported as still up")
}

do {
    MainActor.assumeIsolated { resetAll() }
    monitor.harnessDefaultReplies()
    let result = LockedValue<Bool?>(nil)
    let started = Date()
    monitor.confirmHelperResponds(attempts: 1) { ok in result.withValue { $0 = ok } }
    spin()
    monitor.harnessConnection?.failProxies(code: xpcConnectionInvalid)
    spin(until: { result.withValue { $0 } != nil }, timeout: 3)
    check(result.withValue { $0 } == false, "Cross-lane: a rejected probe reports the helper silent")
    check(Date().timeIntervalSince(started) < 1, "Cross-lane: a rejected probe does not wait out the reply timeout")
    check(monitor.lastConnectionFailure == .rejected(code: xpcConnectionInvalid), "Cross-lane: the rejection is kept for messages")
    monitor.harnessFastReplies()
}

do {
    MainActor.assumeIsolated { resetAll() }
    check(!MainActor.assumeIsolated { coordinator.shouldOfferHelperRepair },
          "107: unknown helper health does not offer Repair")
    MainActor.assumeIsolated { coordinator.noteHelperNotResponding() }
    check(MainActor.assumeIsolated { coordinator.shouldOfferHelperRepair && coordinator.canRepairHelper },
          "107: registered silent helper offers an available Repair")
    PingWardenPreferences.shared.isMonitoringEnabled = true
    check(MainActor.assumeIsolated { coordinator.toggleAction() } == .turnOff,
          "107: additive Repair preserves Turn Off for saved intent")
    SMAppService.fixtureStatus = .notRegistered
    monitor.refreshHelperStatus()
    check(!MainActor.assumeIsolated { coordinator.shouldOfferHelperRepair },
          "107: unregistered helper keeps Finish Setup rather than silent-helper Repair")
}

do {
    MainActor.assumeIsolated { resetAll() }
    PingWardenPreferences.shared.isMonitoringEnabled = true
    MainActor.assumeIsolated { coordinator.noteHelperNotResponding() }
    let first = launchRepair()
    let second = launchRepair()
    let connection = awaitConnection()
    awaitVersionRequests(on: connection)
    connection.helper.versions.forEach { $0("fixture-helper") }
    connection.helper.versions.removeAll()
    awaitCommands(on: connection)
    check(MainActor.assumeIsolated { coordinator.isRepairingHelper && coordinator.shouldOfferHelperRepair && !coordinator.canRepairHelper },
          "107: Repair stays visible and busy through protection restoration")
    check(first.withValue { $0 } == nil && second.withValue { $0 } == nil,
          "107: no Repair success before restoration answers")
    check(connection.helper.commands.map(\.0) == [false],
          "107: helper reply and concurrent callers cause only one enable")
    take(connection.helper, \.commands).1(true)
    spin(until: { first.withValue { $0 } != nil && second.withValue { $0 } != nil }, timeout: 2)
    check(first.withValue { $0 } == second.withValue { $0 }
          && first.withValue { $0 }?.title == RepairResultCopy.successTitle,
          "107: concurrent surfaces receive the same successful repair result")
    check(!MainActor.assumeIsolated { coordinator.isRepairingHelper || coordinator.shouldOfferHelperRepair },
          "107: confirmed recovery clears the Repair affordance after completion")
    check(PingWardenPreferences.shared.isMonitoringEnabled && monitor.isMonitoringActive,
          "107: repair restores protection without changing saved intent")
}

do {
    MainActor.assumeIsolated { resetAll() }
    setFixtureHelperBundle(installed: true)
    defer { setFixtureHelperBundle(installed: false) }
    let original = MainActor.assumeIsolated { turnOnThroughCoordinator() }
    SMAppService.fixtureAllowsRegistration = true
    SMAppService.onUnregister = { original.invalidate() }
    let repaired = launchRepair()
    spin(until: { SMAppService.registerCalls == 1 }, timeout: 4)
    let replacement = awaitConnection(replacing: original)
    awaitVersionRequests(on: replacement)
    FakeHelper.autoReplyVersion = "fixture-helper"
    replacement.helper.versions.forEach { $0("fixture-helper") }
    replacement.helper.versions.removeAll()
    awaitCommands(on: replacement)
    check(replacement.helper.commands.map(\.0) == [false]
          && monitor.isProtectionCommandInFlight,
          "107: reconnect validation defers to one tracked Repair restoration")
    check(repaired.withValue { $0 } == nil,
          "107: rebuilt-helper Repair waits for its sole restoration reply")
    take(replacement.helper, \.commands).1(true)
    spin(until: { repaired.withValue { $0 } != nil }, timeout: 2)
    check(repaired.withValue { $0 }?.title == RepairResultCopy.successTitle
          && monitor.isMonitoringActive && replacement.helper.commands.isEmpty,
          "107: rebuilt-helper Repair confirms protection without duplicate enables")
    check(!monitor.defersProtectionReassertion,
          "107: completed Repair releases reconnect reconciliation ownership")
}

for licensed in [true, false] {
    MainActor.assumeIsolated { resetAll() }
    PingWardenPreferences.shared.isMonitoringEnabled = true
    LicenseManager.shared.canEnableProtection = licensed
    let pause = Date().addingTimeInterval(600)
    if licensed {
        PingWardenPreferences.shared.protectionPauseUntil = pause
        MainActor.assumeIsolated { coordinator.harnessSetPause(until: pause) }
    }
    FakeHelper.autoReplyVersion = "fixture-helper"
    let result = launchRepair()
    spin(until: { result.withValue { $0 } != nil }, timeout: 2)
    check(result.withValue { $0 }?.title == RepairResultCopy.successTitle,
          "107: repair of a responding helper completes while paused or unlicensed")
    check(NSXPCConnection.instances.allSatisfy { $0.helper.commands.isEmpty } && !monitor.isMonitoringActive,
          "107: paused or unlicensed repair never sends enable")
    check(PingWardenPreferences.shared.isMonitoringEnabled,
          "107: paused or unlicensed repair preserves saved ongoing intent")
    if licensed {
        check(MainActor.assumeIsolated { coordinator.pauseUntil } == pause
              && PingWardenPreferences.shared.protectionPauseUntil == pause,
              "107: repair preserves the active and persisted pause")
    }
}

do {
    MainActor.assumeIsolated { resetAll() }
    MainActor.assumeIsolated { session.phase = .active; session.activeTrigger = .manual }
    FakeHelper.autoReplyVersion = "fixture-helper"
    let result = launchRepair()
    let connection = awaitConnection()
    awaitCommands(on: connection)
    check(connection.helper.commands.map(\.0) == [false], "107: current session demand restores protection")
    take(connection.helper, \.commands).1(true)
    spin(until: { result.withValue { $0 } != nil }, timeout: 2)
    check(MainActor.assumeIsolated { session.phase == .active && session.endings.isEmpty },
          "107: repair does not end a temporary session")
    check(!PingWardenPreferences.shared.isMonitoringEnabled && monitor.isMonitoringActive,
          "107: session-only protection stays temporary after repair")
}

do {
    MainActor.assumeIsolated { resetAll() }
    monitor.harnessHeldProbeReplies()
    PingWardenPreferences.shared.isMonitoringEnabled = true
    let repaired = launchRepair()
    let connection = awaitConnection()
    awaitVersionRequests(on: connection)
    let off = launch { await coordinator.setPersistentProtection(false) }
    awaitCommands(on: connection)
    check(connection.helper.commands.map(\.0) == [true], "107: Off remains actionable during Repair")
    take(connection.helper, \.commands).1(true)
    spin(until: { off.withValue { $0 } != nil }, timeout: 2)
    check(off.withValue { $0 } == true,
          "107: the newer Off finishes before the held repair probe replies")
    spin(until: {
        connection.helper.versions.forEach { $0("fixture-helper") }
        connection.helper.versions.removeAll()
        return repaired.withValue { $0 } != nil
    }, timeout: 5)
    check(off.withValue { $0 } == true && repaired.withValue { $0 }?.title == RepairResultCopy.successTitle,
          "107: Repair completes after the newer Off (got \(repaired.withValue { $0 }?.title ?? "no report"))")
    check(!PingWardenPreferences.shared.isMonitoringEnabled && !monitor.isMonitoringActive
          && connection.helper.commands.isEmpty,
          "107: Repair never restores a stale on preference")
}

for desiredState in [false, true] {
    MainActor.assumeIsolated { resetAll() }
    monitor.harnessHeldProbeReplies()
    PingWardenPreferences.shared.isMonitoringEnabled = !desiredState
    let repaired = launchRepair()
    let connection = awaitConnection()
    awaitVersionRequests(on: connection)
    let change = launch { await coordinator.setPersistentProtection(desiredState) }
    awaitCommands(on: connection)
    connection.helper.versions.forEach { $0("fixture-helper") }
    connection.helper.versions.removeAll()
    spin(until: { repaired.withValue { $0 } != nil }, timeout: 2)
    check(connection.helper.commands.map(\.0) == [!desiredState],
          "107: repair never adds a competing command while newer \(desiredState ? "On" : "Off") waits")
    check(repaired.withValue { $0 }?.title == "Protection Change In Progress",
          "107: repair reports pending change rather than final protection success")
    take(connection.helper, \.commands).1(true)
    spin(until: { change.withValue { $0 } != nil }, timeout: 2)
    check(change.withValue { $0 } == true
          && PingWardenPreferences.shared.isMonitoringEnabled == desiredState
          && monitor.isMonitoringActive == desiredState,
          "107: newer held \(desiredState ? "On" : "Off") remains authoritative")
}

for change in ["license", "pause"] {
    MainActor.assumeIsolated { resetAll() }
    monitor.harnessHeldProbeReplies()
    PingWardenPreferences.shared.isMonitoringEnabled = true
    let repaired = launchRepair()
    let connection = awaitConnection()
    awaitVersionRequests(on: connection)
    if change == "license" { LicenseManager.shared.canEnableProtection = false }
    let changed = launchVoid {
        if change == "license" { await coordinator.handleLicenseReverification() }
        else { await coordinator.pauseForTenMinutes() }
    }
    awaitCommands(on: connection)
    connection.helper.versions.forEach { $0("fixture-helper") }
    connection.helper.versions.removeAll()
    spin(until: { repaired.withValue { $0 } != nil }, timeout: 2)
    check(connection.helper.commands.map(\.0) == [true]
          && repaired.withValue { $0 }?.title == "Protection Change In Progress",
          "107: Repair does not supersede the pending \(change) stop")
    take(connection.helper, \.commands).1(true)
    spin(until: { changed.withValue { $0 } }, timeout: 2)
    check(!monitor.isMonitoringActive
          && PingWardenPreferences.shared.isMonitoringEnabled == (change == "pause"),
          "107: pending \(change) persists its intended outcome after Repair")
    if change == "license" {
        check(MainActor.assumeIsolated { coordinator.lastError } == LicenseCopy.revoked,
              "107: Repair does not suppress license revocation feedback")
    }
}

for change in ["license", "pause"] {
    MainActor.assumeIsolated { resetAll() }
    monitor.harnessHeldProbeReplies()
    PingWardenPreferences.shared.isMonitoringEnabled = true
    let repaired = launchRepair()
    let connection = awaitConnection()
    awaitVersionRequests(on: connection)
    if change == "license" {
        LicenseManager.shared.canEnableProtection = false
    } else {
        let paused = launchVoid { await coordinator.pauseForTenMinutes() }
        awaitCommands(on: connection)
        check(connection.helper.commands.map(\.0) == [true], "107: new pause sends only a stop during Repair")
        take(connection.helper, \.commands).1(true)
        spin(until: { paused.withValue { $0 } }, timeout: 2)
    }
    connection.helper.versions.forEach { $0("fixture-helper") }
    connection.helper.versions.removeAll()
    spin(until: { repaired.withValue { $0 } != nil }, timeout: 2)
    check(repaired.withValue { $0 }?.title == RepairResultCopy.successTitle
          && !monitor.isMonitoringActive && connection.helper.commands.isEmpty,
          "107: newer \(change) wins during repair reconciliation")
    check(PingWardenPreferences.shared.isMonitoringEnabled,
          "107: \(change) repair reconciliation does not rewrite saved intent")
}

do {
    MainActor.assumeIsolated { resetAll() }
    PingWardenPreferences.shared.isMonitoringEnabled = true
    let repaired = launchRepair()
    let connection = awaitConnection()
    awaitVersionRequests(on: connection)
    _ = MainActor.assumeIsolated { coordinator.prepareForTermination {} }
    connection.helper.versions.forEach { $0("fixture-helper") }
    connection.helper.versions.removeAll()
    spin(until: { repaired.withValue { $0 } != nil }, timeout: 2)
    check(repaired.withValue { $0 }?.title == "Helper Repair Stopped"
          && connection.helper.commands.isEmpty && !monitor.isMonitoringActive,
          "107: termination stops Repair without a late enable or success")
}

do {
    MainActor.assumeIsolated { resetAll() }
    PingWardenPreferences.shared.isMonitoringEnabled = true
    FakeHelper.autoReplyVersion = "fixture-helper"
    let repaired = launchRepair()
    let connection = awaitConnection()
    awaitCommands(on: connection)
    connection.failProxies(code: xpcConnectionInvalid)
    spin(until: { repaired.withValue { $0 } != nil }, timeout: 3)
    check(repaired.withValue { $0 }?.title == "Protection Could Not Be Restored",
          "107: renewed helper silence cannot report Repair success")
    check(MainActor.assumeIsolated { coordinator.shouldOfferHelperRepair }
          && PingWardenPreferences.shared.isMonitoringEnabled,
          "107: failed restoration retains Repair and saved intent")
}

do {
    MainActor.assumeIsolated { resetAll() }
    let result = launchRepair()
    let connection = awaitConnection()
    awaitVersionRequests(on: connection)
    connection.failProxies(code: xpcConnectionInvalid)
    spin(until: { result.withValue { $0 } != nil }, timeout: 3)
    check(result.withValue { $0 }?.title == RepairResultCopy.failureTitle
          && result.withValue { $0 }?.message == monitor.lastSetupFailureMessage,
          "107: Repair reports the specific invalid-bundle cause")
    check(!MainActor.assumeIsolated { coordinator.isRepairingHelper }, "107: failed Repair releases shared busy state")
}

func launchRepairCheck() -> LockedValue<ProtectionExperienceCoordinator.RepairCheck?> {
    let result = LockedValue<ProtectionExperienceCoordinator.RepairCheck?>(nil)
    Task { @MainActor in
        let check = await coordinator.checkHelperForRepair()
        result.withValue { $0 = check }
    }
    return result
}
func launchReapproval() -> LockedValue<HelperTestReport?> {
    let result = LockedValue<HelperTestReport?>(nil)
    Task { @MainActor in
        let report = await coordinator.reapproveHelper()
        result.withValue { $0 = report }
    }
    return result
}

do {
    MainActor.assumeIsolated { resetAll() }
    _ = MainActor.assumeIsolated { turnOnThroughCoordinator() }
    FakeHelper.autoReplyVersion = "fixture-helper"
    let result = launchRepairCheck()
    spin(until: { result.withValue { $0 } != nil }, timeout: 3)
    settle()
    check(result.withValue { $0 } == .finished(HelperTestReport(
        title: RepairResultCopy.successTitle,
        message: RepairResultCopy.successMessage(protectionOn: true)
    )), "R1: an answering helper reports Helper Is Responding with protection on")
    check(SMAppService.registerCalls == 0 && SMAppService.unregisterCalls == 0 && SMAppService.openSettingsCalls == 0,
          "R1: the check never registers, unregisters, or opens System Settings")
    check(!MainActor.assumeIsolated { coordinator.isRepairingHelper }, "R1: the check releases busy state")
}

do {
    MainActor.assumeIsolated { resetAll() }
    setFixtureHelperBundle(installed: true)
    defer { setFixtureHelperBundle(installed: false) }
    _ = MainActor.assumeIsolated { turnOnThroughCoordinator() }
    let result = launchRepairCheck()
    spin(until: { result.withValue { $0 } != nil }, timeout: 4)
    check(result.withValue { $0 } == .needsApproval(.silent), "R2: a silent helper needs approval again")
    check(SMAppService.registerCalls == 0 && SMAppService.unregisterCalls == 0 && SMAppService.openSettingsCalls == 0,
          "R2: nothing reaches macOS before Approve Helper")
    check(!MainActor.assumeIsolated { coordinator.isRepairingHelper } && !monitor.isRepairingHelper,
          "R2: the check releases busy state so Approve Helper can start")
    check(automatedErrors.filter { $0.contains("Lost connection") }.isEmpty, "R2: the check raises no lost-connection error")
    check(PingWardenPreferences.shared.isMonitoringEnabled, "R2: the saved protection choice is untouched")

    SMAppService.fixtureAllowsRegistration = true
    FakeHelper.autoReplyVersion = "fixture-helper"
    let report = launchReapproval()
    let deadline = Date().addingTimeInterval(8)
    while report.withValue({ $0 }) == nil && Date() < deadline {
        for connection in NSXPCConnection.instances {
            while !connection.helper.commands.isEmpty { connection.helper.commands.removeFirst().1(true) }
        }
        spin(0.02)
    }
    settle()
    check(SMAppService.unregisterCalls == 1 && SMAppService.registerCalls == 1,
          "R2: Approve Helper rebuilds the silent registration once")
    check(report.withValue { $0 }?.title == RepairResultCopy.successTitle,
          "R2: re-approval reports the helper responding (got \(String(describing: report.withValue { $0 })))")
    check(monitor.isMonitoringActive, "R2: protection follows the saved choice after re-approval")
}

do {
    MainActor.assumeIsolated { resetAll() }
    setFixtureHelperBundle(installed: true)
    defer { setFixtureHelperBundle(installed: false) }
    PingWardenPreferences.shared.isMonitoringEnabled = true
    MainActor.assumeIsolated { coordinator.harnessSetPause(until: Date().addingTimeInterval(600)) }
    SMAppService.fixtureStatus = .requiresApproval
    monitor.refreshHelperStatus()
    let result = launchRepairCheck()
    spin(until: { result.withValue { $0 } != nil }, timeout: 3)
    check(result.withValue { $0 } == .needsApproval(.notEnabled), "R3: an unapproved helper needs approval")
    check(SMAppService.registerCalls == 0 && SMAppService.openSettingsCalls == 0,
          "R3: the check opens nothing for a pending approval")

    SMAppService.fixtureAllowsRegistration = true
    let report = launchReapproval()
    spin(until: { SMAppService.openSettingsCalls == 1 }, timeout: 2)
    check(SMAppService.openSettingsCalls == 1 && SMAppService.registerCalls == 0,
          "R3: Approve Helper resumes the earlier request in Login Items")
    SMAppService.fixtureStatus = .enabled
    FakeHelper.autoReplyVersion = "fixture-helper"
    spin(until: { report.withValue { $0 } != nil }, timeout: 6)
    settle()
    check(report.withValue { $0 }?.title == RepairResultCopy.successTitle, "R3: approval then a reply succeeds")
    check(!monitor.isMonitoringActive, "R3: a pause still wins over the saved choice")
}

do {
    MainActor.assumeIsolated { resetAll() }
    let refreshes = LockedValue<[ControlCenterRefreshTrigger]>([])
    MainActor.assumeIsolated {
        coordinator.controlRefreshHandler = { trigger in refreshes.withValue { $0.append(trigger) } }
    }
    FakeHelper.autoReplyVersion = "fixture-helper"
    let firstProbe = LockedValue<Bool?>(nil)
    monitor.confirmHelperResponds(attempts: 1) { ok in firstProbe.withValue { $0 = ok } }
    spin(until: { firstProbe.withValue { $0 } != nil }, timeout: 3)
    spin(0.1)
    check(firstProbe.withValue { $0 } == true && refreshes.withValue { $0 }.isEmpty,
          "101: an ordinary helper reply does not reload the control")

    MainActor.assumeIsolated { coordinator.noteHelperNotResponding() }
    let secondProbe = LockedValue<Bool?>(nil)
    monitor.confirmHelperResponds(attempts: 1) { ok in secondProbe.withValue { $0 = ok } }
    spin(until: { secondProbe.withValue { $0 } != nil && !refreshes.withValue { $0 }.isEmpty }, timeout: 3)
    check(refreshes.withValue { $0 } == [.helperRecovered],
          "101: the helper answering after silence reloads the control once")
    settle()

    MainActor.assumeIsolated { resetAll() }
    refreshes.withValue { $0 = [] }
    MainActor.assumeIsolated { coordinator.harnessSetPause(until: Date().addingTimeInterval(300)) }
    let wake = launchVoid { await coordinator.handleSystemWake() }
    spin(until: { wake.withValue { $0 } }, timeout: 1)
    check(refreshes.withValue { $0 } == [.systemWake], "101: wake reloads the control")

    MainActor.assumeIsolated { resetAll() }
    refreshes.withValue { $0 = [] }
    let repair = launchRepair()
    let connection = awaitConnection()
    awaitVersionRequests(on: connection)
    connection.failProxies(code: xpcConnectionInvalid)
    spin(until: { repair.withValue { $0 } != nil }, timeout: 3)
    spin(0.05)
    check(repair.withValue { $0 }?.title == RepairResultCopy.failureTitle
          && refreshes.withValue { $0 }.last == .repairFinished,
          "101: Repair reloads the control even when it fails")

    MainActor.assumeIsolated { resetAll() }
    refreshes.withValue { $0 = [] }
    MainActor.assumeIsolated { coordinator.noteHelperNotResponding() }
    _ = MainActor.assumeIsolated { coordinator.prepareForTermination {} }
    FakeHelper.autoReplyVersion = "fixture-helper"
    let quittingProbe = LockedValue<Bool?>(nil)
    monitor.confirmHelperResponds(attempts: 1) { ok in quittingProbe.withValue { $0 = ok } }
    spin(until: { quittingProbe.withValue { $0 } != nil }, timeout: 3)
    spin(0.1)
    check(refreshes.withValue { $0 }.isEmpty, "101: a quitting app does not reload the control")
    settle()
    MainActor.assumeIsolated { coordinator.controlRefreshHandler = nil }
}

func launchLicenseFollowUp() -> LockedValue<LicenseActivationProtection?> {
    let result = LockedValue<LicenseActivationProtection?>(nil)
    Task { @MainActor in
        let decision = await coordinator.turnOnProtectionAfterLicenseActivation()
        result.withValue { $0 = decision }
    }
    return result
}

do {
    MainActor.assumeIsolated { resetAll() }
    let result = launchLicenseFollowUp()
    let connection = awaitConnection()
    awaitCommands(on: connection)
    connection.helper.versions.forEach { $0("fixture-helper") }
    connection.helper.versions.removeAll()
    take(connection.helper, \.commands).1(true)
    spin(until: { result.withValue { $0 } != nil }, timeout: 2)
    settle()
    check(result.withValue { $0 } == .turnOn, "L1: a ready helper turns protection on")
    check(monitor.isMonitoringActive && PingWardenPreferences.shared.isMonitoringEnabled,
          "L1: protection is on and saved as the person's choice")
    let again = launchLicenseFollowUp()
    spin(until: { again.withValue { $0 } != nil }, timeout: 2)
    check(again.withValue { $0 } == .alreadyOn && connection.helper.commands.isEmpty,
          "L1: protection already on sends no second command")
}

do {
    MainActor.assumeIsolated { resetAll() }
    PingWardenPreferences.shared.isMonitoringEnabled = true
    MainActor.assumeIsolated { coordinator.harnessSetPause(until: Date().addingTimeInterval(600)) }
    let result = launchLicenseFollowUp()
    spin(until: { result.withValue { $0 } != nil }, timeout: 2)
    check(result.withValue { $0 } == .pauseActive, "L2: an active pause is reported")
    check(MainActor.assumeIsolated { coordinator.isPauseActive } && !monitor.isMonitoringActive
          && monitor.harnessConnection == nil,
          "L2: the pause continues and no command is sent")
}

do {
    MainActor.assumeIsolated { resetAll() }
    MainActor.assumeIsolated { session.phase = .active; session.activeTrigger = .gameMode }
    let result = launchLicenseFollowUp()
    spin(until: { result.withValue { $0 } != nil }, timeout: 2)
    check(result.withValue { $0 } == .sessionActive
          && !PingWardenPreferences.shared.isMonitoringEnabled
          && MainActor.assumeIsolated { session.endings.isEmpty }
          && monitor.harnessConnection == nil,
          "L3: a session keeps protection and the saved choice is unchanged")
}

do {
    MainActor.assumeIsolated { resetAll() }
    LicenseManager.shared.canEnableProtection = false
    let result = launchLicenseFollowUp()
    spin(until: { result.withValue { $0 } != nil }, timeout: 2)
    check(result.withValue { $0 } == .notLicensed
          && !PingWardenPreferences.shared.isMonitoringEnabled
          && monitor.harnessConnection == nil,
          "L4: unlicensed activation changes nothing")
}

do {
    MainActor.assumeIsolated { resetAll() }
    let result = launchLicenseFollowUp()
    let connection = awaitConnection()
    connection.failProxies(code: xpcConnectionInvalid)
    spin(until: { result.withValue { $0 } != nil }, timeout: 6)
    let offersRepair = MainActor.assumeIsolated { coordinator.shouldOfferHelperRepair }
    check(result.withValue { $0 } == .turnOn && !monitor.isMonitoringActive,
          "L5: protection stays off when the helper does not answer")
    check(offersRepair, "L5: the silent helper is offered Repair")
    settle()
}

let offers = LockedValue<[HelperRepairOffer.Problem]>([])
@MainActor func installOfferRecorder(presents: Bool = true, debounce: TimeInterval = 0.3) {
    offers.withValue { $0 = [] }
    coordinator.repairOfferDebounce = debounce
    coordinator.repairOfferHandler = { problem in
        offers.withValue { $0.append(problem) }
        return presents
    }
}

do {
    MainActor.assumeIsolated { resetAll(); installOfferRecorder() }
    PingWardenPreferences.shared.isMonitoringEnabled = true
    MainActor.assumeIsolated { coordinator.noteHelperNotResponding() }
    spin(0.1)
    check(offers.withValue { $0 }.isEmpty, "O1: nothing is offered before the debounce")
    spin(until: { !offers.withValue { $0 }.isEmpty }, timeout: 2)
    check(offers.withValue { $0 } == [.notResponding], "O1: Repair is offered once the problem lasts")
    MainActor.assumeIsolated { coordinator.noteHelperNotResponding() }
    spin(0.6)
    MainActor.assumeIsolated { coordinator.retryPendingRepairOffer() }
    spin(0.1)
    check(offers.withValue { $0 }.count == 1, "O1: one offer per failure episode")
    check(SMAppService.registerCalls == 0 && SMAppService.unregisterCalls == 0
          && SMAppService.openSettingsCalls == 0 && monitor.harnessConnection == nil,
          "O1: an offer repairs nothing by itself")
}

do {
    MainActor.assumeIsolated { resetAll(); installOfferRecorder() }
    MainActor.assumeIsolated { coordinator.harnessSetPause(until: Date().addingTimeInterval(600)) }
    MainActor.assumeIsolated { coordinator.noteHelperNotResponding() }
    spin(0.1)
    monitor.helperResponseHandler?()
    spin(0.6)
    check(offers.withValue { $0 }.isEmpty, "O2: a helper that answers again within the debounce is not offered Repair")
    MainActor.assumeIsolated { coordinator.noteHelperNotResponding() }
    spin(until: { !offers.withValue { $0 }.isEmpty }, timeout: 2)
    check(offers.withValue { $0 } == [.notResponding], "O2: a new failure episode is offered")
    monitor.helperResponseHandler?()
    spin(0.05)
    MainActor.assumeIsolated { coordinator.noteHelperNotResponding() }
    spin(until: { offers.withValue { $0 }.count == 2 }, timeout: 2)
    check(offers.withValue { $0 }.count == 2, "O2: recovery ends the episode, so the next failure is offered again")
    settle()
}

do {
    MainActor.assumeIsolated { resetAll(); installOfferRecorder() }
    LicenseManager.shared.canEnableProtection = false
    MainActor.assumeIsolated { coordinator.noteHelperNotResponding() }
    spin(0.6)
    MainActor.assumeIsolated { coordinator.retryPendingRepairOffer() }
    check(offers.withValue { $0 }.isEmpty, "O3: an unlicensed person on the free dashboard is not offered Repair")

    MainActor.assumeIsolated { resetAll(); installOfferRecorder() }
    MainActor.assumeIsolated { coordinator.noteHelperNotResponding() }
    spin(0.6)
    MainActor.assumeIsolated { coordinator.retryPendingRepairOffer() }
    check(offers.withValue { $0 }.isEmpty, "O3: protection off means no offer")
}

do {
    MainActor.assumeIsolated { resetAll(); installOfferRecorder(presents: false) }
    PingWardenPreferences.shared.isMonitoringEnabled = true
    MainActor.assumeIsolated { coordinator.noteHelperNotResponding() }
    spin(until: { !offers.withValue { $0 }.isEmpty }, timeout: 2)
    check(offers.withValue { $0 }.count == 1, "O4: the offer was due")
    MainActor.assumeIsolated {
        coordinator.repairOfferHandler = { problem in
            offers.withValue { $0.append(problem) }
            return true
        }
        coordinator.retryPendingRepairOffer()
    }
    check(offers.withValue { $0 }.count == 2, "O4: a held-back offer is shown when the app asks again")
    MainActor.assumeIsolated { coordinator.retryPendingRepairOffer() }
    check(offers.withValue { $0 }.count == 2, "O4: once shown, it is not repeated")
}

do {
    MainActor.assumeIsolated { resetAll(); installOfferRecorder() }
    SMAppService.fixtureStatus = .requiresApproval
    monitor.refreshHelperStatus()
    PingWardenPreferences.shared.isMonitoringEnabled = true
    MainActor.assumeIsolated { coordinator.noteSetupIncomplete() }
    spin(until: { !offers.withValue { $0 }.isEmpty }, timeout: 2)
    check(offers.withValue { $0 } == [.notApproved], "O5: an unapproved helper with protection saved on is offered Repair")
    check(SMAppService.registerCalls == 0 && SMAppService.openSettingsCalls == 0,
          "O5: nothing is registered and System Settings stays closed")
}

do {
    MainActor.assumeIsolated { resetAll(); installOfferRecorder() }
    PingWardenPreferences.shared.isMonitoringEnabled = true
    monitor.automatedErrorHandler?(ProtectionFailureCopy.lostHelperConnection)
    spin(until: { MainActor.assumeIsolated { coordinator.shouldOfferHelperRepair } }, timeout: 1)
    check(MainActor.assumeIsolated { coordinator.shouldOfferHelperRepair },
          "O6: a lost connection shows Repair in the menu and Dashboard")
    spin(until: { !offers.withValue { $0 }.isEmpty }, timeout: 2)
    check(offers.withValue { $0 } == [.notResponding], "O6: a lost connection is offered Repair")
}

do {
    MainActor.assumeIsolated { resetAll(); installOfferRecorder() }
    PingWardenPreferences.shared.isMonitoringEnabled = true
    let repaired = launchRepair()
    let connection = awaitConnection()
    awaitVersionRequests(on: connection)
    connection.failProxies(code: xpcConnectionInvalid)
    spin(until: { repaired.withValue { $0 } != nil }, timeout: 3)
    MainActor.assumeIsolated { coordinator.noteHelperNotResponding() }
    spin(0.6)
    MainActor.assumeIsolated { coordinator.retryPendingRepairOffer() }
    check(offers.withValue { $0 }.isEmpty, "O7: no automatic offer right after the person's own Repair")
    settle()
}

do {
    MainActor.assumeIsolated { resetAll(); installOfferRecorder() }
    PingWardenPreferences.shared.isMonitoringEnabled = true
    FakeHelper.autoReplyVersion = "fixture-helper"
    MainActor.assumeIsolated { coordinator.confirmHelperAfterWake() }
    spin(1)
    check(offers.withValue { $0 }.isEmpty && !MainActor.assumeIsolated { coordinator.shouldOfferHelperRepair },
          "O8: an answering helper after wake is left alone")
    settle()

    MainActor.assumeIsolated { resetAll(); installOfferRecorder() }
    PingWardenPreferences.shared.isMonitoringEnabled = true
    MainActor.assumeIsolated { coordinator.confirmHelperAfterWake() }
    let connection = awaitConnection()
    connection.failProxies(code: xpcConnectionInvalid)
    spin(until: { !offers.withValue { $0 }.isEmpty }, timeout: 8)
    check(offers.withValue { $0 } == [.notResponding], "O8: a silent helper after wake is offered Repair")
    check(SMAppService.registerCalls == 0 && SMAppService.unregisterCalls == 0,
          "O8: the wake check never touches the registration")
    settle()

    MainActor.assumeIsolated { resetAll(); installOfferRecorder() }
    MainActor.assumeIsolated { coordinator.confirmHelperAfterWake() }
    spin(0.2)
    check(monitor.harnessConnection == nil, "O8: with protection off, wake asks the helper nothing")
}

MainActor.assumeIsolated { resetAll() }
print("Coordinator checks complete. Checks: \(checks). Failures: \(failures.count)")
exit(failures.isEmpty ? 0 : 1)
