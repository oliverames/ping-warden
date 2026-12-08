import Foundation

enum WhatsNewPolicy {
    static let releasesPageURL = URL(string: "https://pingwarden.app/docs/releases")!

    static func releaseNotesURL(for version: String) -> URL? {
        let base = version.trimmingCharacters(in: .whitespacesAndNewlines).prefix { $0 != "-" }
        let digits = base.filter { $0.isASCII && $0.isNumber }
        guard !digits.isEmpty else { return nil }
        return URL(string: "\(releasesPageURL.absoluteString)#ping-warden-\(digits)")
    }

    static func shouldOffer(lastSeenVersion: String?, currentVersion: String) -> Bool {
        guard let lastSeenVersion else { return false }
        return lastSeenVersion.trimmingCharacters(in: .whitespacesAndNewlines)
            != currentVersion.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
