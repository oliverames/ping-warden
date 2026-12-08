import Foundation

enum ChartTimeAxis {
    static func tickStep(forTimeframeMinutes minutes: Int) -> TimeInterval {
        switch minutes {
        case ...1: return 15
        case ...5: return 60
        case ...30: return 5 * 60
        default: return 10 * 60
        }
    }

    static func labelsIncludeSeconds(forTimeframeMinutes minutes: Int) -> Bool {
        tickStep(forTimeframeMinutes: minutes) < 60
    }

    static func tickDates(windowStart: Date, windowEnd: Date, step: TimeInterval) -> [Date] {
        guard step > 0, windowEnd > windowStart else { return [] }
        let first = (windowStart.timeIntervalSince1970 / step).rounded(.up) * step
        let last = windowEnd.timeIntervalSince1970
        return stride(from: first, through: last, by: step).map(Date.init(timeIntervalSince1970:))
    }

    static func tickDates(windowStart: Date, windowEnd: Date, timeframeMinutes: Int) -> [Date] {
        tickDates(
            windowStart: windowStart,
            windowEnd: windowEnd,
            step: tickStep(forTimeframeMinutes: timeframeMinutes)
        )
    }
}
