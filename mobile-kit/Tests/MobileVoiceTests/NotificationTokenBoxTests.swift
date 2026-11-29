import Foundation
import Testing
@testable import MobileVoice

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = 0
    var value: Int { lock.withLock { stored } }
    func add(_ amount: Int) { lock.withLock { stored += amount } }
}

@Suite("NotificationTokenBox")
struct NotificationTokenBoxTests {
    @Test func storesAndRemovesEveryObserver() {
        let center = NotificationCenter()
        let name = Notification.Name("NotificationTokenBoxBehavior")
        let count = LockedCounter()
        let box = NotificationTokenBox()

        box.append(center.addObserver(forName: name, object: nil, queue: nil) { _ in count.add(1) })
        box.append(center.addObserver(forName: name, object: nil, queue: nil) { _ in count.add(2) })
        center.post(name: name, object: nil)
        #expect(count.value == 3)

        box.removeAll()
        center.post(name: name, object: nil)
        #expect(count.value == 3)

        box.removeAll()
    }
}
