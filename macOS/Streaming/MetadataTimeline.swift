import Foundation

final class MetadataTimeline: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [(frame: Int64, title: String)] = []
    private var fallbackTitle: String?

    func record(_ title: String, at frame: Int64) {
        lock.lock()
        defer { lock.unlock() }
        guard events.last?.title != title else { return }
        events.append((frame, title))
        if events.count > 256 {
            fallbackTitle = events.removeFirst().title
        }
    }

    func title(at frame: Int64) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return events.last(where: { $0.frame <= frame })?.title ?? fallbackTitle
    }

    func reset() {
        lock.lock()
        events.removeAll()
        fallbackTitle = nil
        lock.unlock()
    }
}
