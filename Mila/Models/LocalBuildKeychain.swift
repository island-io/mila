import Foundation
import os

private let localKeychainLog = os.Logger(subsystem: "io.island.whisper.IslandWhisper",
                                         category: "LocalBuildKeychain")

/// The keychain for a Mila built on this Mac.
///
/// macOS ties a keychain item to the developer team that signed the app. A
/// local build has no team, so its items are tied to that one build, and the
/// next one has to ask for the keychain password. Here Apple's own `security`
/// owns the items instead, and it is the same program for every build.
///
/// The price: any program the user runs can start `security` and read these
/// items without a question. That is why released builds never come here.
///
/// An item an earlier version made through `SystemKeychain` is read from there
/// once and copied. It stays for a released build to use, until a new value is
/// saved or it is deleted. `security` then removes it without asking, where
/// `SecItemDelete` refuses an item of another build.
final class LocalBuildKeychain: SecretStore, @unchecked Sendable {

    /// Runs `security`. Nil when it didn't start or didn't finish in time.
    typealias RunSecurity = (_ arguments: [String], _ stdin: String?) -> (exitCode: Int32, output: Data)?

    static let service = SystemKeychain.service + ".local"
    /// `errSecItemNotFound` as an exit code. Any other failure says nothing
    /// about whether the item is there.
    static let notFound: Int32 = 44
    /// `security -i` cuts a longer line in two and runs both halves.
    static let maxLine = 4095

    private let original: SecretStore
    private let runSecurity: RunSecurity
    /// One operation at a time, so a sign-out can't be undone by a copy that
    /// was waiting for the user's answer.
    private let lock = NSLock()
    /// What the original item gave this launch. Asked once: each time can show
    /// a prompt.
    private var originals: [String: String?] = [:]

    init(original: SecretStore = SystemKeychain(), runSecurity: @escaping RunSecurity = LocalBuildKeychain.security) {
        self.original = original
        self.runSecurity = runSecurity
    }

    func load(key: String) -> String? {
        lock.withLock {
            let found = runSecurity(["find-generic-password", "-s", Self.service, "-a", key, "-w"], nil)
            if found?.exitCode == 0, let output = found?.output {
                return Data(base64Encoded: output, options: .ignoreUnknownCharacters)
                    .flatMap { String(data: $0, encoding: .utf8) }
            }
            guard found?.exitCode == Self.notFound else {
                report("read", found?.exitCode)
                return nil
            }
            if let asked = originals[key] { return asked }
            let value = original.load(key: key)
            originals.updateValue(value, forKey: key)
            if let value, !value.isEmpty, let command = Self.addCommand(key: key, value: value) {
                add(command)
            }
            return value
        }
    }

    func save(key: String, value: String) {
        lock.withLock {
            guard !value.isEmpty else {
                remove(key)
                return
            }
            guard let command = Self.addCommand(key: key, value: value) else {
                // Too long for `security`: kept as a released build does.
                guard remove(key) else { return }
                original.save(key: key, value: value)
                originals.updateValue(value, forKey: key)
                return
            }
            guard add(command) else { return }
            remove(key, from: SystemKeychain.service)
            originals.updateValue(nil, forKey: key)
        }
    }

    func delete(key: String) {
        lock.withLock { _ = remove(key) }
    }

    func isAbsent(key: String) -> Bool {
        lock.withLock {
            [Self.service, SystemKeychain.service].allSatisfy {
                // Without -w only the item's name is read, which never asks.
                runSecurity(["find-generic-password", "-s", $0, "-a", key], nil)?.exitCode == Self.notFound
            }
        }
    }

    /// The local item first: if that can't be removed, both stay and the
    /// person is still signed in everywhere.
    @discardableResult
    private func remove(_ key: String) -> Bool {
        guard remove(key, from: Self.service) else { return false }
        originals.updateValue(nil, forKey: key)
        return remove(key, from: SystemKeychain.service)
    }

    @discardableResult
    private func remove(_ key: String, from service: String) -> Bool {
        let code = runSecurity(["delete-generic-password", "-s", service, "-a", key], nil)?.exitCode
        if code == 0 || code == Self.notFound { return true }
        report("delete", code)
        return false
    }

    @discardableResult
    private func add(_ command: String) -> Bool {
        let code = runSecurity(["-i"], command)?.exitCode
        if code != 0 { report("save", code) }
        return code == 0
    }

    private func report(_ action: String, _ code: Int32?) {
        localKeychainLog.error("keychain \(action, privacy: .public) failed: \(code.map(String.init) ?? "no answer", privacy: .public)")
    }

    /// The line for `security -i`, which is how the secret stays out of the
    /// process list. Base64, because `security` prints some values as hex and
    /// doesn't say so. Nil when it can't be one line.
    static func addCommand(key: String, value: String) -> String? {
        let account = key.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let line = "add-generic-password -U -s \"\(service)\" -a \"\(account)\" -w \"\(Data(value.utf8).base64EncodedString())\"\n"
        return line.utf8.count > maxLine || key.contains(where: \.isNewline) ? nil : line
    }

    /// Short, because Settings reads and saves on the main thread. It normally
    /// takes about 20 ms.
    static func security(_ arguments: [String], stdin: String?) -> (exitCode: Int32, output: Data)? {
        // What `security -i` prints can repeat its input, so it isn't read.
        let result = SubprocessRunner.runBlocking(
            executable: URL(fileURLWithPath: "/usr/bin/security"), arguments: arguments,
            stdin: stdin.map { Data($0.utf8) }, stdout: arguments.contains("-w") ? .capture : .discard,
            stderr: .discard, timeout: 5)
        return result.map { ($0.exitCode, $0.stdout) }
    }
}
