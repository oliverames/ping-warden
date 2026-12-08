import Foundation

enum GameModeActivationPolicy {
    enum PathInterface: Equatable {
        case wifi
        case wired
        case other
        case unknown
    }

    static let transientSystemUIBundleIdentifiers: Set<String> = [
        "com.apple.UserNotificationCenter",
        "com.apple.SecurityAgent",
        "com.apple.notificationcenterui",
        "com.apple.controlcenter",
        "com.apple.systemuiserver",
    ]

    static func shouldTrackActivation(bundleIdentifier: String?) -> Bool {
        guard let bundleIdentifier else { return true }
        return !transientSystemUIBundleIdentifiers.contains(bundleIdentifier)
    }

    static func gamePresent(frontmostIsGame: Bool, fullscreenGamePresent: Bool) -> Bool {
        frontmostIsGame || fullscreenGamePresent
    }

    static func shouldEngage(gamePresent: Bool, pathInterface: PathInterface) -> Bool {
        guard gamePresent else { return false }
        return pathInterface != .wired
    }

    static func shouldEngage(
        frontmostIsGame: Bool,
        fullscreenGamePresent: Bool,
        pathInterface: PathInterface
    ) -> Bool {
        shouldEngage(
            gamePresent: gamePresent(
                frontmostIsGame: frontmostIsGame,
                fullscreenGamePresent: fullscreenGamePresent
            ),
            pathInterface: pathInterface
        )
    }
}
