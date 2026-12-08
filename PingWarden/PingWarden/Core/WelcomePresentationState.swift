// Copyright (c) 2025-2026 Oliver Ames. All rights reserved.
// Licensed under the MIT License.

import Foundation

public struct WelcomePresentationState {
    private let defaults: UserDefaults
    private let presentedKey = "WelcomeHasBeenPresented"

    public init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    public func shouldPresentAutomatically(helperIsRegistered: Bool) -> Bool {
        !helperIsRegistered && !defaults.bool(forKey: presentedKey)
    }

    public func markPresented() {
        defaults.set(true, forKey: presentedKey)
    }
}
