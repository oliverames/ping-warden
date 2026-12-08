import Foundation

final class StateObserverRegistry {
    private let lock = NSLock()
    private var observers: [UUID: @Sendable () -> Void] = [:]

    @discardableResult
    func add(_ observer: @escaping @Sendable () -> Void) -> UUID {
        let token = UUID()
        lock.lock()
        observers[token] = observer
        lock.unlock()
        return token
    }

    func remove(_ token: UUID) {
        lock.lock()
        observers.removeValue(forKey: token)
        lock.unlock()
    }

    func snapshot() -> [@Sendable () -> Void] {
        lock.lock()
        defer { lock.unlock() }
        return Array(observers.values)
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return observers.count
    }
}
