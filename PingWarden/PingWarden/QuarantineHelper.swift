//
//  QuarantineHelper.swift
//  PingWarden
//
//  Copyright (c) 2025-2026 Oliver Ames. All rights reserved.
//  Licensed under the MIT License.
//

import Foundation
import AppKit

struct QuarantineHelper {
    
    static func isQuarantined() -> Bool {
        let bundlePath = Bundle.main.bundlePath
        let attrName = "com.apple.quarantine"

        // withCString keeps the C string valid for exactly the duration of the call.
        let size = bundlePath.withCString { path in
            Darwin.getxattr(path, attrName, nil, 0, 0, 0)
        }

        return size > 0
    }
    
    static func isProperlyCodeSigned() -> Bool {
        guard let bundleURL = Bundle.main.bundleURL as CFURL? else { return false }
        
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(bundleURL, [], &staticCode) == errSecSuccess,
              let code = staticCode else { return false }
        
        var requirement: SecRequirement?
        let requirementString = "anchor apple generic and certificate leaf[subject.OU] exists"
        guard SecRequirementCreateWithString(requirementString as CFString, [], &requirement) == errSecSuccess,
              let req = requirement else { return false }
        
        return SecStaticCodeCheckValidity(code, [], req) == errSecSuccess
    }
    
    static func showQuarantineHelpIfNeeded() {
        // SecStaticCodeCheckValidity hashes the whole bundle; keep it off the main thread.
        DispatchQueue.global(qos: .utility).async {
            guard isQuarantined() && !isProperlyCodeSigned() else {
                return
            }
            DispatchQueue.main.async {
                presentQuarantineHelpAlert()
            }
        }
    }

    @MainActor
    private static func presentQuarantineHelpAlert() {
        do {
            let alert = NSAlert()
            alert.messageText = GatekeeperCopy.title
            alert.informativeText = GatekeeperCopy.message(
                osMajorVersion: ProcessInfo.processInfo.operatingSystemVersion.majorVersion
            )
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Open Releases")
            alert.addButton(withTitle: "Cancel")
            
            let response = alert.runModal()
            
            switch response {
            case .alertFirstButtonReturn:
                if let url = URL(string: "https://github.com/oliverames/ping-warden/releases/latest") {
                    NSWorkspace.shared.open(url)
                }
            default:
                break
            }
        }
    }
}
