import Foundation
import CoreFoundation

enum LicensePolicy {

    enum Verification: Equatable {
        case valid
        case revoked
        case invalidKey
        case unreachable
    }

    static func canEnableProtection(
        cachedLicenseValid: Bool,
        lastVerifiedAt: Date?,
        now: Date,
        offlineGraceInterval: TimeInterval = offlineGraceInterval,
        grandfatherDeadline: Date?
    ) -> Bool {
        if cachedLicenseValid,
           let lastVerifiedAt,
           now.timeIntervalSince(lastVerifiedAt) <= offlineGraceInterval {
            return true
        }

        if let grandfatherDeadline, now < grandfatherDeadline {
            return true
        }

        return false
    }

    static let offlineGraceInterval: TimeInterval = 14 * 24 * 3600

    static func clockIsPlausible(
        now: Date,
        lastVerifiedAt: Date?,
        lastSeenAt: Date?
    ) -> Bool {
        if let lastVerifiedAt, lastVerifiedAt.timeIntervalSince(now) > 3600 {
            return false
        }
        if let lastSeenAt, lastSeenAt.timeIntervalSince(now) > 24 * 3600 {
            return false
        }
        return true
    }

    static func sealPayload(
        cachedLicenseValid: Bool,
        lastVerifiedAt: Date?,
        grandfatherDeadline: Date?,
        lastSeenAt: Date?,
        deviceIdentifier: String
    ) -> String {
        func stamp(_ date: Date?) -> String {
            guard let date else { return "0" }
            return String(Int(date.timeIntervalSince1970.rounded(.down)))
        }
        return [
            "pwlic1",
            "valid=\(cachedLicenseValid ? "1" : "0")",
            "verified=\(stamp(lastVerifiedAt))",
            "grandfather=\(stamp(grandfatherDeadline))",
            "seen=\(stamp(lastSeenAt))",
            "device=\(deviceIdentifier)",
        ].joined(separator: "|")
    }

    static let grandfatherInterval: TimeInterval = 90 * 24 * 3600

    static func legacyGrandfatherDeadline(
        timestamp: Double,
        previouslyChecked: Bool,
        helperEnabled: Bool,
        now: Date
    ) -> Date? {
        guard previouslyChecked, helperEnabled, timestamp.isFinite, timestamp > 0,
              timestamp <= now.addingTimeInterval(grandfatherInterval).timeIntervalSince1970 else {
            return nil
        }
        return Date(timeIntervalSince1970: timestamp)
    }

    static func verifyResponse(_ data: Data) -> Verification? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        guard let success = json["success"] as? NSNumber,
              CFGetTypeID(success) == CFBooleanGetTypeID() else {
            return nil
        }
        guard success.boolValue else {
            return .revoked
        }

        if let purchase = json["purchase"] as? [String: Any] {
            if purchase["refunded"] as? Bool == true
                || purchase["chargebacked"] as? Bool == true {
                return .revoked
            }
            let ended = purchase["subscription_ended_at"] as? String
            let cancelled = purchase["subscription_cancelled_at"] as? String
            if ended != nil || cancelled != nil {
                return .revoked
            }
        }

        return .valid
    }

    static func normalizeKey(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
        guard !trimmed.isEmpty else { return nil }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-")
        guard trimmed.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            return nil
        }
        return trimmed
    }

    static func verifyRequest(
        licenseKey: String,
        productID: String
    ) -> Data? {
        let fields: [String: String] = [
            "product_id": productID,
            "license_key": licenseKey,
            "increment_uses_count": "false",
        ]
        return fields
            .map { "\($0.key)=\(percentEncode($0.value))" }
            .sorted()
            .joined(separator: "&")
            .data(using: .utf8)
    }

    private static func percentEncode(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-_.~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}
