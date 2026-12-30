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
    /// When the reading that is going on began.
    private var readingSince: Date?
    private var reading = 0
    private var readAgain = false

    /// Some calls to a stuck device never return. After this long without an
    /// answer the next menu that asks starts over.
    private let patience: TimeInterval

    init(patience: TimeInterval = 300,
         read: @escaping @Sendable () -> [AudioDeviceManager.Device] = AudioDeviceManager.inputDevices) {
        self.patience = patience
        self.read = read
    }

    /// Never waits. One reading at a time, so a stuck one costs one thread
    /// however often a menu asks. Asked meanwhile, it reads once more: a
    /// microphone may have been plugged in after it had looked.
    func refresh() {
        if let since = readingSince, Date().timeIntervalSince(since) < patience {
            readAgain = true
            return
        }
        readingSince = Date()
        readAgain = false
        reading += 1
        let number = reading
        BlockingWork.onDedicatedThread(named: "input-devices", qualityOfService: .userInitiated) { [read] in
            let found = read()
            Task { @MainActor in self.finished(found, reading: number) }
        }
    }

    /// Known, and not connected. Before the first answer nobody can say.
    func isUnplugged(_ uid: String) -> Bool {
        devices != nil && !isListed(uid)
    }

    func isListed(_ uid: String) -> Bool {
        devices?.contains { $0.uid == uid } ?? false
    }

    private func finished(_ found: [AudioDeviceManager.Device], reading number: Int) {
        // A newer one is on its way.
        guard number == reading else { return }
        if devices != found { devices = found }
        readingSince = nil
        guard readAgain else { return }
        readAgain = false
        refresh()
    }
}
