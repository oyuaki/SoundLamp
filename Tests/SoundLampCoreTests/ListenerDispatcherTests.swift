import Foundation
@testable import SoundLampCore
import Testing

struct ListenerDispatcherTests {
    /// Runs `body` while `queue` is held up, then waits for the queue to drain.
    private func whileSuspended(_ queue: DispatchQueue, _ body: () -> Void) {
        queue.suspend()
        body()
        queue.resume()
        queue.sync {}
    }

    @Test func burstRunsHandlerOnce() {
        let queue = DispatchQueue(label: "test")
        let dispatcher = ListenerDispatcher(queue: queue)
        var calls = 0
        let id = dispatcher.register { calls += 1 }

        whileSuspended(queue) {
            for _ in 0..<5 { dispatcher.notify(id) }
        }

        #expect(calls == 1)
    }

    @Test func notifyAfterHandlerRanRunsAgain() {
        let queue = DispatchQueue(label: "test")
        let dispatcher = ListenerDispatcher(queue: queue)
        var calls = 0
        let id = dispatcher.register { calls += 1 }

        dispatcher.notify(id)
        queue.sync {}
        dispatcher.notify(id)
        queue.sync {}

        #expect(calls == 2)
    }

    @Test func idsAreCoalescedIndependently() {
        let queue = DispatchQueue(label: "test")
        let dispatcher = ListenerDispatcher(queue: queue)
        var a = 0
        var b = 0
        let idA = dispatcher.register { a += 1 }
        let idB = dispatcher.register { b += 1 }

        whileSuspended(queue) {
            dispatcher.notify(idA)
            dispatcher.notify(idB)
            dispatcher.notify(idA)
        }

        #expect(a == 1)
        #expect(b == 1)
    }

    @Test func unregisteredHandlerIsNotCalled() {
        let queue = DispatchQueue(label: "test")
        let dispatcher = ListenerDispatcher(queue: queue)
        var calls = 0
        let id = dispatcher.register { calls += 1 }

        // A late Core Audio callback can arrive just before or after removal.
        whileSuspended(queue) {
            dispatcher.notify(id)
            dispatcher.unregister(id)
            dispatcher.notify(id)
        }

        #expect(calls == 0)
    }

    @Test func unknownIDIsIgnored() {
        let queue = DispatchQueue(label: "test")
        let dispatcher = ListenerDispatcher(queue: queue)
        dispatcher.notify(0)
        dispatcher.notify(42)
        queue.sync {}
    }

    @Test func idsAreNonZero() {
        let dispatcher = ListenerDispatcher(queue: DispatchQueue(label: "test"))
        #expect(dispatcher.register {} != 0)
    }
}
