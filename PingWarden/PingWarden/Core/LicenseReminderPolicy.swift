import Foundation

enum LicenseReminderPolicy {
    static let remainingDayThresholds: [Double] = [30, 7]

    static func followUpMessage(daysRemaining: Int?) -> String {
        let activation = "Buying and activating your license stops these reminders."
        guard let daysRemaining, daysRemaining > 7 else {
            return "This is your final transition reminder."
        }
        if daysRemaining > 30 {
            return "We’ll remind you when 30 days and 7 days remain. " + activation
        }
        return "We’ll remind you again when 7 days remain. " + activation
    }

    static func isDue(
        now: Date,
        deadline: Date?,
        eligible: Bool,
        lastPresentedAt: Date?
    ) -> Bool {
        guard eligible, let deadline, now < deadline else { return false }
        let start = deadline.addingTimeInterval(-LicensePolicy.grandfatherInterval)
        guard now >= start else { return false }
        let baseline = max(start, lastPresentedAt ?? start)
        return remainingDayThresholds.contains { threshold in
            let fireAt = deadline.addingTimeInterval(-threshold * 86400)
            return now >= fireAt && baseline < fireAt
        }
    }
}
