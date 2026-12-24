// Copyright (c) 2025-2026 Oliver Ames. All rights reserved.
// Licensed under the MIT License.

import Foundation

enum HelperCommandFailure: Equatable, Sendable {
    case noConnection
    case timedOut
    case rejected(code: Int)
    case declined
    case interfaceMissing

    var helperDidNotAnswer: Bool {
        switch self {
        case .noConnection, .timedOut, .rejected: return true
        case .declined, .interfaceMissing: return false
        }
    }

    var diagnosticDescription: String {
        switch self {
        case .noConnection:
            return "no connection to the helper could be made"
        case .timedOut:
            return "the helper did not answer (timed out)"
        case .rejected(let code) where code == HelperRecovery.xpcConnectionInterruptedCode:
            return "the connection to the helper was interrupted (XPC error \(code))"
        case .rejected(let code) where code == HelperRecovery.xpcConnectionInvalidCode:
            return "the connection to the helper was invalid (XPC error \(code))"
        case .rejected(let code):
            return "the connection to the helper failed (XPC error \(code))"
        case .declined:
            return "the helper reported a failure"
        case .interfaceMissing:
            return "this Mac has no awdl0 interface right now"
        }
    }
}

enum HelperRecovery {
    static let xpcConnectionInterruptedCode = 4097
    static let xpcConnectionInvalidCode = 4099

    static func interfaceIsUp(flagsLine: String) -> Bool? {
        guard let flagsRange = flagsLine.range(of: "flags="),
              let open = flagsLine[flagsRange.upperBound...].firstIndex(of: "<"),
              let close = flagsLine[open...].firstIndex(of: ">") else {
            return nil
        }
        let flags = flagsLine[flagsLine.index(after: open)..<close]
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        return flags.contains("UP")
    }

    struct InterfaceHealth: Equatable, Sendable {
        let isHealthy: Bool
        let summary: String
    }

    static func interfaceHealth(protectionRequested: Bool, interfaceUp: Bool?) -> InterfaceHealth {
        switch interfaceUp {
        case .some(true) where protectionRequested:
            return InterfaceHealth(
                isHealthy: false,
                summary: "Protection is active, but the wireless interface is still up. The helper may not be working."
            )
        case .some(true):
            return InterfaceHealth(isHealthy: true, summary: "Ping Protection is off.")
        case .some(false):
            return InterfaceHealth(isHealthy: true, summary: "Ping Protection is on.")
        case .none:
            return InterfaceHealth(isHealthy: true, summary: "This Mac has no AWDL interface (awdl0) right now, so there is nothing to block.")
        }
    }

    static func offSatisfiedWithoutHelper(
        wasRequested: Bool,
        wasActive: Bool,
        enablePending: Bool,
        interfaceUp: Bool?
    ) -> Bool {
        guard !wasRequested, !wasActive, !enablePending else { return false }
        return interfaceUp == true
    }
}

enum HelperProbeOutcome: Equatable, Sendable {
    case responding
    case notEnabled
    case silent

    var needsReregistration: Bool { self != .responding }
}
