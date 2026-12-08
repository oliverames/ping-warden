import CryptoKit
import Foundation
import IOKit

enum LicenseStateSeal {
    private static let secret = "pingwarden-license-seal-6f2c1a9e4b7d3c85e1f0a2b4c6d8e9f1-3579bdf02468ace1"

    static func seal(_ payload: String) -> String {
        let key = SymmetricKey(data: Data(secret.utf8))
        let mac = HMAC<SHA256>.authenticationCode(for: Data(payload.utf8), using: key)
        return mac.map { String(format: "%02x", $0) }.joined()
    }

    static func matches(_ stored: String?, payload: String) -> Bool {
        guard let stored, stored.count == 64 else { return false }
        let expected = seal(payload)
        var diff: UInt8 = 0
        for (a, b) in zip(Array(stored.utf8), Array(expected.utf8)) {
            diff |= a ^ b
        }
        return diff == 0 && stored.utf8.count == expected.utf8.count
    }

    static func deviceIdentifier() -> String {
        cachedDeviceIdentifierLock.lock()
        defer { cachedDeviceIdentifierLock.unlock() }
        if let cached = cachedDeviceIdentifier {
            return cached
        }
        let resolved = resolveDeviceIdentifier()
        if resolved.isCached {
            cachedDeviceIdentifier = resolved.value
        }
        return resolved.value
    }

    private static let cachedDeviceIdentifierLock = NSLock()
    nonisolated(unsafe) private static var cachedDeviceIdentifier: String?

    private static func resolveDeviceIdentifier() -> (value: String, isCached: Bool) {
        let service = IOServiceGetMatchingService(
            kIOMainPortDefault,
            IOServiceMatching("IOPlatformExpertDevice")
        )
        guard service != 0 else { return ("no-platform-expert", false) }
        defer { IOObjectRelease(service) }
        guard let value = IORegistryEntryCreateCFProperty(
            service,
            "IOPlatformUUID" as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue() as? String, !value.isEmpty else {
            return ("no-platform-uuid", false)
        }
        return (value, true)
    }
}
