import Foundation

enum PresentationVisibility {
    static func isVisible(windowOnScreen: Bool, isMiniaturized: Bool, appIsHidden: Bool) -> Bool {
        windowOnScreen && !isMiniaturized && !appIsHidden
    }
}

struct DeferredRefreshGate: Equatable {
    private(set) var isVisible = true
    private(set) var hasDeferredChanges = false

    mutating func noteChange() -> Bool {
        guard isVisible else {
            hasDeferredChanges = true
            return false
        }
        return true
    }

    mutating func setVisible(_ visible: Bool) -> Bool {
        defer { isVisible = visible }
        guard visible, !isVisible else { return false }
        let needsRefresh = hasDeferredChanges
        hasDeferredChanges = false
        return needsRefresh
    }

    mutating func reset() {
        self = DeferredRefreshGate()
    }
}
