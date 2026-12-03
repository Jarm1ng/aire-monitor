import Foundation

/// How many times each counted view's body ran, in debug builds only: the
/// soak benchmark and the rendering-cost tests read it to tell what a
/// refresh re-renders. A view counts itself with
/// `let _ = RenderCounter.tick("JobListRowView")` as the first line of its
/// body; in a release build `tick` is empty and compiles away.
@MainActor
enum RenderCounter {
    #if DEBUG
    private(set) static var counts: [String: Int] = [:]
    #endif

    static func tick(_ name: StaticString) {
        #if DEBUG
        counts["\(name)", default: 0] += 1
        #endif
    }

    /// The evaluations of `name` since the last reset (0 in release builds).
    static func count(_ name: String) -> Int {
        #if DEBUG
        return counts[name, default: 0]
        #else
        return 0
        #endif
    }

    /// Every counted view's evaluations since the last reset.
    static var all: [String: Int] {
        #if DEBUG
        return counts
        #else
        return [:]
        #endif
    }

    static func reset() {
        #if DEBUG
        counts = [:]
        #endif
    }
}
