import Foundation

/// The microphones the menus and Settings offer.
///
/// Read on a thread of its own: Core Audio asks another process about every
/// device, and when that one is busy with a device that doesn't answer, each
/// question takes 30 seconds. On the main thread the whole app stood still for
/// that long when Home came up.
@MainActor
final class InputDeviceList: ObservableObject {
    /// One for all: every menu shows what the last one found right away.
    static let shared = InputDeviceList()

    /// Nil until the first answer.
    @Published private(set) var devices: [AudioDeviceManager.Device]?

    private let read: @Sendable () -> [AudioDeviceManager.Device]
    private var isReading = false
    private var readAgain = false

    init(read: @escaping @Sendable () -> [AudioDeviceManager.Device] = AudioDeviceManager.inputDevices) {
        self.read = read
    }

    /// Never waits. One reading at a time, so a stuck one costs one thread
    /// however often a menu asks. Asked meanwhile, it reads once more: a
    /// microphone may have been plugged in after it had looked.
    func refresh() {
        guard !isReading else {
            readAgain = true
            return
        }
        isReading = true
        BlockingWork.onDedicatedThread(named: "input-devices", qualityOfService: .userInitiated) { [read] in
            let found = read()
            Task { @MainActor in self.finished(found) }
        }
    }

    /// Known, and not connected. Before the first answer nobody can say.
    func isUnplugged(_ uid: String) -> Bool {
        guard let devices else { return false }
        return !devices.contains { $0.uid == uid }
    }

    private func finished(_ found: [AudioDeviceManager.Device]) {
        if devices != found { devices = found }
        isReading = false
        guard readAgain else { return }
        readAgain = false
        refresh()
    }
}
