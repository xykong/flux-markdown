import Foundation

final class RenderVersionCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var version: Int = 0

    func isCurrent(_ candidate: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return candidate == version
    }

    var current: Int {
        lock.lock()
        defer { lock.unlock() }
        return version
    }

    @discardableResult
    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        version += 1
        return version
    }
}
