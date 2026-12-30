import XCTest
@testable import Mila

@MainActor
final class InputDeviceListTests: XCTestCase {
    /// Core Audio can take a minute to answer. Home asked it on the main
    /// thread, and the app stood still until it did.
    func test_a_stuck_audio_system_never_holds_up_the_app() async throws {
        let audio = StuckAudio()
        let list = InputDeviceList(read: audio.read)
        let start = Date()
        for _ in 0..<5 { list.refresh() }
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
        XCTAssertNil(list.devices)
        XCTAssertFalse(list.isUnplugged("usb"), "not known yet")
        XCTAssertFalse(list.isListed("usb"))

        try await waitFor { audio.readings == 1 }
        audio.answer.signal()
        try await waitFor { list.devices != nil }
        XCTAssertTrue(list.isUnplugged("usb"))
        XCTAssertFalse(list.isUnplugged("built-in"))
    }

    /// One thread at a time, and what was plugged in meanwhile still shows up.
    func test_asking_again_while_it_reads_reads_once_more() async throws {
        let audio = StuckAudio()
        let list = InputDeviceList(read: audio.read)
        for _ in 0..<5 { list.refresh() }
        try await waitFor { audio.readings == 1 }
        audio.plugIn("usb")
        audio.answer.signal()
        try await waitFor { audio.readings == 2 }
        audio.answer.signal()
        try await waitFor { list.devices?.count == 2 }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(audio.readings, 2)
    }

    /// Some calls never return. The list came back only after a relaunch.
    func test_a_reading_that_never_ends_doesnt_block_the_next_ones() async throws {
        let audio = StuckAudio()
        let list = InputDeviceList(patience: 0.2, read: audio.read)
        list.refresh()
        try await waitFor { audio.readings == 1 }
        try await Task.sleep(nanoseconds: 300_000_000)
        audio.plugIn("usb")
        let asked = Date()
        list.refresh()
        try await waitFor { audio.readings == 2 }
        XCTAssertLessThan(Date().timeIntervalSince(asked), 3, "it waited for the stuck one")
        // Both answer now. The old one doesn't know the new microphone.
        audio.answer.signal()
        audio.answer.signal()
        try await waitFor { list.devices != nil }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(list.devices?.count, 2)
    }

    private func waitFor(_ condition: () -> Bool, line: UInt = #line) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !condition() {
            guard Date() < deadline else { return XCTFail("timed out", line: line) }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}

/// Looks at the devices when asked, then keeps the answer back.
private final class StuckAudio: @unchecked Sendable {
    let answer = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var uids = ["built-in"]
    private var count = 0

    var readings: Int { lock.withLock { count } }
    func plugIn(_ uid: String) { lock.withLock { uids.append(uid) } }

    func read() -> [AudioDeviceManager.Device] {
        let seen = lock.withLock { () -> [String] in
            count += 1
            return uids
        }
        _ = answer.wait(timeout: .now() + 5)
        return seen.map {
            AudioDeviceManager.Device(id: 1, uid: $0, name: $0, manufacturer: "", isBuiltIn: false, isVirtual: false)
        }
    }
}
