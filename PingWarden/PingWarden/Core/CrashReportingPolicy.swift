import Foundation

enum CrashReportingPolicy {
    static let preferenceKey = "CrashReportingEnabled"

    static func registerDefault(in defaults: UserDefaults) {
        defaults.register(defaults: [preferenceKey: true])
    }

    static func prepareForRemoval(in defaults: UserDefaults) {
        defaults.register(defaults: [preferenceKey: false])
    }
}
