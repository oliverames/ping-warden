// Copyright (c) 2025-2026 Oliver Ames. All rights reserved.
// Licensed under the MIT License.

import Foundation

enum LicenseActivationProtection: Equatable, Sendable {
    case turnOn
    case notLicensed
    case alreadyOn
    case pauseActive
    case sessionActive
    case changeInFlight

    struct State: Equatable, Sendable {
        let canEnableProtection: Bool
        let protectionOn: Bool
        let savedChoiceOn: Bool
        let pauseActive: Bool
        let sessionActive: Bool
        let changeInFlight: Bool
    }

    static func decide(_ state: State) -> LicenseActivationProtection {
        guard state.canEnableProtection else { return .notLicensed }
        if state.changeInFlight { return .changeInFlight }
        if state.sessionActive { return .sessionActive }
        if state.pauseActive { return .pauseActive }
        if state.protectionOn, state.savedChoiceOn { return .alreadyOn }
        return .turnOn
    }
}
