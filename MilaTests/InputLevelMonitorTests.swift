import XCTest
@testable import Mila

/// The microphone level in Settings (`InputLevelMonitor`), with a stand-in for
/// the microphone: a test never opens a real one.
@MainActor
final class InputLevelMonitorTests: XCTestCase {
    /// What opening the microphone does, and how often it was opened and closed.
    private final class Microphone: @unchecked Sendable {
        private let lock = NSLock()
        private var _problem: InputLevelMonitor.Problem?
        private var _opened = 0, _closed = 0
        /// The first opening waits for this when it is set.
        let stuck: DispatchSemaphore?

        init(_ problem: InputLevelMonitor.Problem? = nil, stuck: DispatchSemaphore? = nil) {
            _problem = problem
            self.stuck = stuck
        }

        var problem: InputLevelMonitor.Problem? {
            get { lock.withLock { _problem } }
            set { lock.withLock { _problem = newValue } }
        }
        var opened: Int { lock.withLock { _opened } }
        var closed: Int { lock.withLock { _closed } }

        func open() throws -> @Sendable () -> Void {
            let isFirst = lock.withLock { _opened += 1; return _opened == 1 }
            if isFirst { stuck?.wait() }
            if let problem { throw problem }
            return { self.lock.withLock { self._closed += 1 } }
        }
    }

    private func monitor(_ microphone: Microphone, isAllowed: @escaping () -> Bool = { true },
                         patience: Duration = .seconds(60)) -> InputLevelMonitor {
        InputLevelMonitor(bringUp: { _, _ in try microphone.open() }, isAllowed: isAllowed, patience: patience)
    }

    /// The page said "Starting the microphone" forever.
    func test_says_why_it_did_not_start_and_can_try_again() async {
        for problem in [InputLevelMonitor.Problem.noMicrophone, .failed] {
            let microphone = Microphone(problem)
            let monitor = monitor(microphone)
            await monitor.start()
            XCTAssertEqual(monitor.problem, problem)
            XCTAssertFalse(monitor.isRunning)
            microphone.problem = nil
            await monitor.start()
            XCTAssertNil(monitor.problem)
            XCTAssertTrue(monitor.isRunning)
            await monitor.stop()
            XCTAssertEqual(microphone.closed, 1)
        }
    }

    func test_without_permission_it_never_opens_the_microphone() async {
        let microphone = Microphone()
        var isAllowed = false
        let monitor = monitor(microphone, isAllowed: { isAllowed })
        await monitor.start()
        XCTAssertEqual(monitor.problem, .notAllowed)
        XCTAssertEqual(microphone.opened, 0)
        isAllowed = true
        await monitor.start()
        XCTAssertTrue(monitor.isRunning)
        // Taken away again while it runs.
        isAllowed = false
        await monitor.start()
        XCTAssertEqual(monitor.problem, .notAllowed)
        XCTAssertFalse(monitor.isRunning)
        XCTAssertEqual(microphone.closed, 1)
    }

    func test_a_stuck_microphone_is_a_problem_until_it_comes_up() async {
        let stuck = DispatchSemaphore(value: 0)
        let microphone = Microphone(stuck: stuck)
        let monitor = monitor(microphone, patience: .milliseconds(50))
        let start = Task { await monitor.start() }
        for _ in 0..<500 where monitor.problem == nil { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(monitor.problem, .failed)
        await monitor.start()
        XCTAssertEqual(microphone.opened, 1, "one that is still waited for isn't opened twice")
        stuck.signal()
        await start.value
        XCTAssertNil(monitor.problem)
        XCTAssertTrue(monitor.isRunning)
        await monitor.stop()
    }

    /// The warning stayed after the user connected the microphone again.
    func test_connecting_it_again_gives_up_on_a_stuck_one() async {
        let stuck = DispatchSemaphore(value: 0)
        let microphone = Microphone(stuck: stuck)
        let monitor = monitor(microphone, patience: .milliseconds(50))
        await monitor.microphonesChanged()
        XCTAssertEqual(microphone.opened, 0, "no problem, so nothing to try again")
        let start = Task { await monitor.start() }
        for _ in 0..<500 where monitor.problem == nil { try? await Task.sleep(for: .milliseconds(10)) }
        await monitor.microphonesChanged()
        XCTAssertEqual(microphone.opened, 2)
        XCTAssertNil(monitor.problem)
        XCTAssertTrue(monitor.isRunning)
        // The first one comes up after all: closed, and the second goes on.
        stuck.signal()
        await start.value
        XCTAssertEqual(microphone.closed, 1)
        XCTAssertTrue(monitor.isRunning)
        await monitor.stop()
    }

    /// The page was closed while the microphone came up.
    func test_one_that_comes_up_after_stop_is_closed() async {
        let stuck = DispatchSemaphore(value: 0)
        let microphone = Microphone(stuck: stuck)
        let monitor = monitor(microphone)
        let start = Task { await monitor.start() }
        for _ in 0..<500 where microphone.opened == 0 { try? await Task.sleep(for: .milliseconds(10)) }
        await monitor.stop()
        stuck.signal()
        await start.value
        XCTAssertFalse(monitor.isRunning)
        XCTAssertNil(monitor.problem)
        XCTAssertEqual(microphone.closed, 1)
    }
}
