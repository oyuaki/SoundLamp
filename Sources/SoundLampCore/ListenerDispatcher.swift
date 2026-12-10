import Foundation

/// Delivers notifications from any thread to handlers on one queue, collapsing bursts:
/// however many times an ID is notified before its handler runs, the handler runs once.
///
/// Core Audio calls listeners on its own threads and often reports one change several
/// times (main volume, each channel, virtual main volume). Collapsing them keeps the
/// main queue from backing up, which would delay updates.
final class ListenerDispatcher {
    static let main = ListenerDispatcher(queue: .main)

    private let queue: DispatchQueue
    private let lock = NSLock()
    private var nextID = 0
    private var handlers: [Int: () -> Void] = [:]
    private var pending = Set<Int>()

    init(queue: DispatchQueue) {
        self.queue = queue
    }

    /// Returns a non-zero ID to pass to `notify`.
    func register(_ handler: @escaping () -> Void) -> Int {
        lock.lock()
        defer { lock.unlock() }
        nextID += 1
        handlers[nextID] = handler
        return nextID
    }

    /// After this, late notifications for `id` are ignored.
    func unregister(_ id: Int) {
        lock.lock()
        defer { lock.unlock() }
        handlers[id] = nil
        pending.remove(id)
    }

    /// Safe to call from any thread.
    func notify(_ id: Int) {
        lock.lock()
        let isNew = handlers[id] != nil && pending.insert(id).inserted
        lock.unlock()
        guard isNew else { return }
        queue.async { [self] in
            lock.lock()
            // Clear before running so changes made during the handler schedule another run.
            let wasPending = pending.remove(id) != nil
            let handler = handlers[id]
            lock.unlock()
            if wasPending { handler?() }
        }
    }
}
