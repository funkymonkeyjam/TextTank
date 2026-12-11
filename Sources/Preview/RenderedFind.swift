// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit

struct RenderedFindCount {
    let matches: Int
    let partial: Bool
}

enum RenderedFindAvailability {
    case waiting
    case available
    case unavailable
}

/// One open Preview Find scope in the active document tab.
@MainActor final class RenderedFindSession {
    static let queryLimit = 256
    weak var returnView: NSView?
    var request = UUID()
    var pending: Task<Void, Never>?
    var result: RenderedFindCount?
    var match: Int?

    init(returnView: NSView) {
        self.returnView = returnView
    }

    func clear() {
        request = UUID()
        pending?.cancel()
        pending = nil
        result = nil
        match = nil
    }
}
