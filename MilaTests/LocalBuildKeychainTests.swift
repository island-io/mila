import XCTest
@testable import Mila

/// A build with no Apple team ID keeps its keys through `security`, so that
/// the next build can read them without a keychain prompt. Nothing here
/// touches a real keychain.
final class LocalBuildKeychainTests: XCTestCase {

    private let key = "claudeSetup.oauthToken"

    /// What is on the Mac: shared by every build in a test.
    private final class Mac {
        struct Name: Hashable { let service: String, account: String }
        /// Items `security` can find. The ones the app made have an owner.
        var items: [Name: String] = [:]
        var owners: [Name: String] = [:]
        var calls: [[String]] = []
        var prompts = 0
        /// What the person answers to a prompt.
        var allows = true
        /// Commands that fail, with their exit code; nil is a timeout.
        var failures: [String: Int32?] = [:]

        func security(_ arguments: [String], _ stdin: String?) -> (exitCode: Int32, output: Data)? {
            calls.append(arguments)
            var words = arguments
            if arguments == ["-i"], let stdin {
                words = stdin.trimmingCharacters(in: .newlines).components(separatedBy: " ").map {
                    $0.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                }
            }
            if let failure = failures[words[0]] { return failure.map { ($0, Data()) } }
            func value(_ flag: String) -> String { words[words.firstIndex(of: flag)! + 1] }
            let name = Name(service: value("-s"), account: value("-a"))
            switch words[0] {
            case "add-generic-password":
                items[name] = value("-w")
                return (0, Data())
            case "find-generic-password":
                guard let item = items[name] else { return (44, Data()) }
                return (0, words.contains("-w") ? Data((item + "\n").utf8) : Data())
            case "delete-generic-password":
                owners[name] = nil
                return (items.removeValue(forKey: name) == nil ? 44 : 0, Data())
            default:
                return (2, Data())
            }
        }

        func has(_ service: String, _ account: String) -> Bool {
            items[Name(service: service, account: account)] != nil
        }
    }

    /// `SecItem` as a build with no team ID gets it.
    private struct FakeSystemKeychain: SecretStore {
        let mac: Mac
        let build: String
        func name(_ key: String) -> Mac.Name { .init(service: SystemKeychain.service, account: key) }

        func save(key: String, value: String) {
            guard mac.items[name(key)] == nil || mac.owners[name(key)] == build else { return }
            mac.items[name(key)] = value
            mac.owners[name(key)] = build
        }
        func load(key: String) -> String? {
            guard let value = mac.items[name(key)] else { return nil }
            if mac.owners[name(key)] == build { return value }
            mac.prompts += 1
            return mac.allows ? value : nil
        }
        func delete(key: String) { XCTFail("another build's item can't be deleted this way") }
        func isAbsent(key: String) -> Bool { mac.items[name(key)] == nil }
    }

    private let mac = Mac()

    private func build(_ name: String) -> LocalBuildKeychain {
        LocalBuildKeychain(original: FakeSystemKeychain(mac: mac, build: name), runSecurity: mac.security)
    }

    private func saveOriginal(_ value: String, by name: String = "old") {
        FakeSystemKeychain(mac: mac, build: name).save(key: key, value: value)
    }

    // MARK: - No more prompts

    func test_next_build_reads_the_secret_without_the_system_keychain() {
        struct Untouchable: SecretStore {
            func save(key: String, value: String) { XCTFail("touched the system keychain") }
            func load(key: String) -> String? { XCTFail("touched the system keychain"); return nil }
            func delete(key: String) { XCTFail("touched the system keychain") }
            func isAbsent(key: String) -> Bool { XCTFail("touched the system keychain"); return false }
        }
        build("one").save(key: key, value: "token")

        let next = LocalBuildKeychain(original: Untouchable(), runSecurity: mac.security)
        XCTAssertEqual(next.load(key: key), "token")
        XCTAssertFalse(next.isAbsent(key: key))
    }

    func test_an_older_builds_secret_asks_once_and_then_never_again() {
        saveOriginal("token")
        XCTAssertEqual(build("one").load(key: key), "token")
        XCTAssertEqual(mac.prompts, 1)

        for name in ["one", "two", "three"] { XCTAssertEqual(build(name).load(key: key), "token") }
        XCTAssertEqual(mac.prompts, 1)
        XCTAssertTrue(mac.has(SystemKeychain.service, key), "a released build can still use it")
    }

    func test_saying_no_is_asked_once_per_launch_and_is_not_absent() {
        saveOriginal("token")
        mac.allows = false
        let app = build("one")
        XCTAssertNil(app.load(key: key))
        XCTAssertNil(app.load(key: key))
        XCTAssertEqual(mac.prompts, 1)
        XCTAssertFalse(app.isAbsent(key: key))
    }

    func test_a_copy_that_fails_does_not_ask_again_in_the_same_launch() {
        saveOriginal("token")
        mac.failures["add-generic-password"] = 1
        let app = build("one")
        XCTAssertEqual(app.load(key: key), "token")
        XCTAssertEqual(app.load(key: key), "token")
        XCTAssertEqual(mac.prompts, 1)
    }

    // MARK: - Nothing old comes back

    func test_saving_removes_the_original() {
        saveOriginal("old token")
        let app = build("one")
        app.save(key: key, value: "new token")
        XCTAssertEqual(app.load(key: key), "new token")
        XCTAssertFalse(mac.has(SystemKeychain.service, key))
        XCTAssertEqual(mac.prompts, 0)
    }

    func test_a_save_that_fails_keeps_what_was_there() {
        saveOriginal("old token")
        mac.failures["add-generic-password"] = 1
        build("one").save(key: key, value: "new token")
        XCTAssertTrue(mac.has(SystemKeychain.service, key))
    }

    func test_deleting_removes_both() {
        saveOriginal("token")
        let app = build("one")
        XCTAssertEqual(app.load(key: key), "token")
        app.delete(key: key)
        XCTAssertTrue(app.isAbsent(key: key))
        XCTAssertNil(app.load(key: key))
        XCTAssertTrue(mac.items.isEmpty)
        XCTAssertNil(build("two").load(key: key))
    }

    func test_saving_nothing_deletes() {
        let app = build("one")
        app.save(key: key, value: "token")
        app.save(key: key, value: "")
        XCTAssertTrue(app.isAbsent(key: key))
    }

    // MARK: - Failures are not "absent"

    func test_a_failed_or_late_read_is_not_absent_and_does_not_ask() {
        saveOriginal("old token")
        let app = build("one")
        app.save(key: key, value: "token")
        for failure in [Int32?.none, 1, 36] {
            mac.failures = ["find-generic-password": failure]
            XCTAssertNil(app.load(key: key))
            XCTAssertFalse(app.isAbsent(key: key))
        }
        XCTAssertEqual(mac.prompts, 0)
        mac.failures = [:]
        XCTAssertEqual(app.load(key: key), "token")
    }

    func test_a_failed_delete_keeps_both_and_says_so() {
        saveOriginal("token")
        let app = build("one")
        _ = app.load(key: key)
        mac.failures["delete-generic-password"] = Int32?.none
        app.delete(key: key)
        XCTAssertFalse(app.isAbsent(key: key))
        XCTAssertEqual(mac.items.count, 2)
    }

    // MARK: - The secret itself

    func test_every_kind_of_character_survives_and_stays_out_of_the_arguments() throws {
        let app = build("one")
        for value in ["plain", "with \"quotes\" 'and' \\ $x `y`", "line\nbreak\r\t\0", "שלום é 🎙", " spaces ", "deadbeef"] {
            app.save(key: key, value: value)
            XCTAssertEqual(app.load(key: key), value)
            let line = try XCTUnwrap(LocalBuildKeychain.addCommand(key: key, value: value))
            XCTAssertFalse(line.contains(value))
            XCTAssertEqual(line.filter(\.isNewline).count, 1)
            let stored = Data(value.utf8).base64EncodedString()
            for argument in mac.calls.joined() {
                XCTAssertFalse(argument.contains(value) || argument.contains(stored))
            }
        }
    }

    func test_account_name_is_quoted() throws {
        let line = try XCTUnwrap(LocalBuildKeychain.addCommand(key: #"a"b\c"#, value: "v"))
        XCTAssertTrue(line.contains(#"-a "a\"b\\c" -w"#), line)
        XCTAssertNil(LocalBuildKeychain.addCommand(key: "a\nb", value: "v"))
    }

    /// `security -i` cuts a line at 4095 characters and would run the rest,
    /// a piece of the secret, as a command.
    func test_a_value_too_long_for_security_is_kept_as_before() {
        let long = String(repeating: "x", count: 5000)
        let app = build("one")
        app.save(key: key, value: "short")
        app.save(key: key, value: long)
        XCTAssertEqual(app.load(key: key), long)
        XCTAssertFalse(mac.has(LocalBuildKeychain.service, key))
        XCTAssertEqual(mac.items[.init(service: SystemKeychain.service, account: key)], long)
        app.save(key: key, value: "short")
        XCTAssertEqual(app.load(key: key), "short")
        XCTAssertFalse(mac.has(SystemKeychain.service, key))
    }

    // MARK: - Who uses it

    func test_only_a_build_with_no_team_uses_security_and_never_a_test() {
        XCTAssertTrue(KeychainHelper.makeStore(isTestRun: false, hasTeamID: { false }) is LocalBuildKeychain)
        XCTAssertTrue(KeychainHelper.makeStore(isTestRun: false, hasTeamID: { true }) is SystemKeychain)
        XCTAssertTrue(KeychainHelper.makeStore(isTestRun: true, hasTeamID: { false }) is SystemKeychain)
        XCTAssertTrue(KeychainHelper.store is SystemKeychain, "a test must not start the real security")
    }
}
