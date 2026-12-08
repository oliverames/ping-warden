import Foundation

enum ControlCenterLaunchHandoff {
    static let key = "ControlCenterPendingLaunch"
    static let lifetime: TimeInterval = 60

    @discardableResult
    static func begin(in defaults: UserDefaults, now: Date = Date()) -> UUID {
        let token = UUID()
        defaults.set(["token": token.uuidString, "createdAt": now], forKey: key)
        return token
    }

    static func cancel(_ token: UUID, in defaults: UserDefaults) {
        guard defaults.dictionary(forKey: key)?["token"] as? String == token.uuidString else { return }
        defaults.removeObject(forKey: key)
    }

    static func consume(in defaults: UserDefaults, now: Date = Date()) -> Bool {
        let marker = defaults.dictionary(forKey: key)
        defaults.removeObject(forKey: key)
        guard let token = marker?["token"] as? String, UUID(uuidString: token) != nil,
              let createdAt = marker?["createdAt"] as? Date else { return false }
        let age = now.timeIntervalSince(createdAt)
        return age >= 0 && age <= lifetime
    }
}
