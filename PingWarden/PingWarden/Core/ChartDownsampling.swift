import Foundation

enum ChartDownsampling {
    static let maximumBuckets = 360

    static func bucketSeconds(forTimeframeMinutes minutes: Int, maximumBuckets: Int = maximumBuckets) -> TimeInterval {
        guard minutes > 0, maximumBuckets > 0 else { return 0 }
        return TimeInterval(minutes * 60) / TimeInterval(maximumBuckets)
    }

    static func isRefreshDue(now: Date, lastRefresh: Date?, bucketSeconds: TimeInterval) -> Bool {
        guard let lastRefresh else { return true }
        return now.timeIntervalSince(lastRefresh) >= bucketSeconds * 0.9
    }

    static func firstIndex<T>(in items: [T], after cutoff: Date, timestamp: (T) -> Date) -> Int {
        var low = 0
        var high = items.count
        while low < high {
            let middle = (low + high) / 2
            if timestamp(items[middle]) > cutoff {
                high = middle
            } else {
                low = middle + 1
            }
        }
        return low
    }

    static func bucketed<T>(
        _ items: ArraySlice<T>,
        bucketSeconds: TimeInterval,
        timestamp: (T) -> Date,
        latencyMs: (T) -> Double,
        success: (T) -> Bool
    ) -> [T] {
        guard bucketSeconds > 0 else { return Array(items) }
        var kept: [T] = []
        kept.reserveCapacity(min(items.count, maximumBuckets * 2))

        var currentBucket: Int64?
        var slowest: T?
        var firstFailure: T?

        func flush() {
            switch (slowest, firstFailure) {
            case let (success?, failure?):
                if timestamp(failure) < timestamp(success) {
                    kept.append(failure)
                    kept.append(success)
                } else {
                    kept.append(success)
                    kept.append(failure)
                }
            case let (success?, nil):
                kept.append(success)
            case let (nil, failure?):
                kept.append(failure)
            case (nil, nil):
                break
            }
            slowest = nil
            firstFailure = nil
        }

        for item in items {
            let bucket = Int64((timestamp(item).timeIntervalSince1970 / bucketSeconds).rounded(.down))
            if bucket != currentBucket {
                flush()
                currentBucket = bucket
            }
            if success(item) {
                if let current = slowest, latencyMs(current) >= latencyMs(item) {
                    continue
                }
                slowest = item
            } else if firstFailure == nil {
                firstFailure = item
            }
        }
        flush()
        return kept
    }

    static func mergedEvents<T, Kind: Hashable>(
        _ events: [T],
        minimumSpacing: TimeInterval,
        timestamp: (T) -> Date,
        kind: (T) -> Kind
    ) -> [T] {
        guard minimumSpacing > 0 else { return events }
        var lastKept: [Kind: Date] = [:]
        var kept: [T] = []
        for event in events {
            let eventKind = kind(event)
            let time = timestamp(event)
            if let previous = lastKept[eventKind], time.timeIntervalSince(previous) < minimumSpacing {
                continue
            }
            lastKept[eventKind] = time
            kept.append(event)
        }
        return kept
    }
}
