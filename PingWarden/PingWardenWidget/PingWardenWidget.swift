//
//  PingWardenWidget.swift
//  PingWardenWidget
//
//  Copyright (c) 2025-2026 Oliver Ames. All rights reserved.
//  Licensed under the MIT License.
//

import SwiftUI
import WidgetKit
import AppIntents

enum PingWardenControlKind {
    static let pingProtection = "PingWardenWidget"
}

@main
struct PingWardenWidget: ControlWidget {
    static let kind: String = PingWardenControlKind.pingProtection

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: Self.kind, provider: PingProtectionValueProvider()) { isProtected in
            ControlWidgetToggle(isOn: isProtected, action: SetPingProtectionIntent()) {
                Label(
                    "Ping Protection",
                    systemImage: isProtected ? "antenna.radiowaves.left.and.right.slash" : "antenna.radiowaves.left.and.right"
                )
            } valueLabel: { isProtected in
                Text(isProtected ? "Protected" : "Not Protected")
            }
            .tint(.blue)
        }
        .displayName("Ping Protection")
        .description("Reduce wireless interruptions during gaming. AirDrop, AirPlay discovery, and Handoff are unavailable while protected.")
    }
}
