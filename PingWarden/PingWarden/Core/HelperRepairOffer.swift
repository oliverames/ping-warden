// Copyright (c) 2025-2026 Oliver Ames. All rights reserved.
// Licensed under the MIT License.

import Foundation

enum HelperRepairOffer {
    enum Problem: String, Equatable, Sendable {
        case notResponding
        case notApproved
    }

    enum Copy {
        static let repairButton = "Repair…"
        static let notNowButton = "Not Now"

        static func title(for problem: Problem) -> String {
            switch problem {
            case .notResponding: return "Ping Warden's Helper Isn't Responding"
            case .notApproved: return "Ping Warden's Helper Needs Approval"
            }
        }

        static func message(for problem: Problem) -> String {
            switch problem {
            case .notResponding:
                return "Ping Protection needs the helper, but it hasn't answered, so protection may not be working. Repair checks the helper first and only asks you to approve it again if it has to. Your protection setting stays as it is."
            case .notApproved:
                return "Ping Protection is set to turn on, but the helper isn't allowed to run, for example because it was turned off in System Settings. Repair walks you through approving it again. Nothing changes until you click Approve Helper."
            }
        }
    }

    static let debounce: TimeInterval = 10

    struct State: Equatable, Sendable {
        let problem: Problem?
        let licenseAllowsProtection: Bool
        let protectionNeeded: Bool
        let busy: Bool
    }

    enum Decision: Equatable, Sendable {
        case none
        /// Ask again after this many seconds.
        case wait(TimeInterval)
        case offer(Problem)
    }

    struct Episode: Equatable, Sendable {
        var problem: Problem
        let since: Date
        var offered: Bool
    }

    struct Tracker: Equatable, Sendable {
        private(set) var episode: Episode?

        init() {}

        mutating func evaluate(
            _ state: State,
            now: Date,
            debounce: TimeInterval = HelperRepairOffer.debounce
        ) -> Decision {
            guard let problem = state.problem else {
                episode = nil
                return .none
            }
            if episode == nil {
                episode = Episode(problem: problem, since: now, offered: false)
            } else {
                episode?.problem = problem
            }
            guard let episode, !episode.offered,
                  state.licenseAllowsProtection, state.protectionNeeded else {
                return .none
            }
            if state.busy { return .wait(debounce) }
            let elapsed = now.timeIntervalSince(episode.since)
            if elapsed < debounce {
                return .wait(debounce - elapsed)
            }
            return .offer(problem)
        }

        mutating func markOffered(problem: Problem?, now: Date) {
            guard let problem else {
                episode = nil
                return
            }
            if episode == nil {
                episode = Episode(problem: problem, since: now, offered: true)
            } else {
                episode?.problem = problem
                episode?.offered = true
            }
        }
    }
}
