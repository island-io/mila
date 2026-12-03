import XCTest
import Dispatch
import os
@testable import Mila

/// `BlockingWork.run` is how a call that can block for good — an
/// `AVAudioEngine` teardown on a wedged Bluetooth headset (#436) — is awaited
/// without holding a cooperative-pool thread while it blocks.
final class BlockingWorkTests: XCTestCase {

    /// Where the calling code is running, as seen from inside it.
    struct Site: Sendable {
        let threadName: String?
        /// The dispatch queue the thread is serving. A cooperative-pool
        /// thread reports `com.apple.root.<qos>.cooperative`; a thread of our
        /// own does not.
        let queueLabel: String
        let isMainThread: Bool

        var isCooperativePool: Bool { queueLabel.hasSuffix(".cooperative") }

        /// Synchronous on purpose: `Thread.current` is meaningless (and
        /// unavailable) from an async context.
        static func here() -> Site {
            Site(threadName: Thread.current.name,
                 queueLabel: String(cString: __dispatch_queue_get_label(nil)),
                 isMainThread: Thread.isMainThread)
        }
    }

    /// The control for the assertion below: `isCooperativePool` must
    /// recognise a pool thread, or "not on the pool" would pass vacuously.
    func test_a_detached_task_reports_the_cooperative_pool() async {
        let site = await Task.detached { Site.here() }.value
        XCTAssertTrue(site.isCooperativePool, "expected a cooperative-pool label, got \(site.queueLabel)")
    }

    func test_run_executes_the_body_on_a_named_thread_off_the_cooperative_pool() async {
        let (site, qos) = await BlockingWork.run(named: "io.island.mila.test.blocking-work",
                                                 qualityOfService: .userInitiated) {
            (Site.here(), Thread.current.qualityOfService)
        }
        XCTAssertEqual(site.threadName, "io.island.mila.test.blocking-work")
        XCTAssertFalse(site.isCooperativePool, "ran on the cooperative pool: \(site.queueLabel)")
        XCTAssertFalse(site.isMainThread)
        XCTAssertEqual(qos, .userInitiated)
    }

    func test_run_rethrows_what_the_body_throws() async {
        struct Boom: Error, Equatable {}
        do {
            _ = try await BlockingWork.run(named: "io.island.mila.test.blocking-work") { () throws -> Int in
                throw Boom()
            }
            XCTFail("expected the body's error to be rethrown")
        } catch {
            XCTAssertEqual(error as? Boom, Boom())
        }
    }

    /// The property #436 needs: twice as many wedged bodies as the pool has
    /// threads are all blocked at once, and an unrelated task still runs at
    /// once. Run on the pool (`Task.detached` around the blocking call), only
    /// about one per core would ever start and the probe would wait for them.
    ///
    /// Everything is at one QoS on purpose: the pool limits its width per QoS
    /// bucket, so a probe at a lower QoS than the wedged work would get a
    /// thread anyway and pass on the broken pattern too.
    func test_wedged_bodies_do_not_starve_the_cooperative_pool() async throws {
        let count = ProcessInfo.processInfo.activeProcessorCount * 2
        let gate = DispatchSemaphore(value: 0)
        let blocked = OSAllocatedUnfairLock(initialState: 0)
        let waiters = (0..<count).map { _ in
            Task.detached(priority: .userInitiated) {
                await BlockingWork.run(named: "io.island.mila.test.wedged",
                                       qualityOfService: .userInitiated) {
                    blocked.withLock { $0 += 1 }
                    // Bounded, so a failing test cannot leave threads parked
                    // for the rest of the suite.
                    _ = gate.wait(timeout: .now() + 30)
                }
            }
        }

        let deadline = Date().addingTimeInterval(10)
        while blocked.withLock({ $0 }) < count, Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(blocked.withLock { $0 }, count,
                       "every body should be blocked on a thread of its own at the same time")

        // Generous for a loaded runner, and still far below the 30 s the
        // broken pattern would make the probe wait (until the gate times out).
        let probeStart = Date()
        let value = await Task.detached(priority: .userInitiated) { 1 + 1 }.value
        XCTAssertEqual(value, 2)
        XCTAssertLessThan(Date().timeIntervalSince(probeStart), 10.0,
                          "an unrelated task must not queue behind the wedged bodies")

        for _ in 0..<count { gate.signal() }
        for waiter in waiters { await waiter.value }
    }
}
