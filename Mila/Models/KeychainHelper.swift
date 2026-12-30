import Foundation
import Security

protocol SecretStore {
    func save(key: String, value: String)
    func load(key: String) -> String?
    func delete(key: String)
    func isAbsent(key: String) -> Bool
}

/// Where Mila keeps its keys and tokens.
enum KeychainHelper {

    static func save(key: String, value: String) { store.save(key: key, value: value) }
    static func load(key: String) -> String? { store.load(key: key) }
    static func delete(key: String) { store.delete(key: key) }
    static func isAbsent(key: String) -> Bool { store.isAbsent(key: key) }

    static let store: SecretStore = makeStore(isTestRun: isTestRun, hasTeamID: hasTeamID)

    /// Tests keep to `SystemKeychain`: they must never start the real
    /// `security` on somebody's login keychain.
    static func makeStore(isTestRun: Bool, hasTeamID: () -> Bool) -> SecretStore {
        isTestRun || hasTeamID() ? SystemKeychain() : LocalBuildKeychain()
    }

    private static var isTestRun: Bool {
        CommandLine.arguments.contains { $0 == "--uitests" || $0.hasPrefix("--ui-test") }
            || NSClassFromString("XCTestCase") != nil
            || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    /// Whether the running app is signed by an Apple developer team. True when
    /// that can't be told, so a released app never takes the other way.
    private static func hasTeamID() -> Bool {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation),
                                            &info) == errSecSuccess,
              let info = info as? [String: Any] else { return true }
        return info[kSecCodeInfoTeamIdentifier as String] != nil
    }
}

/// The keychain as the app itself reads it. macOS ties an item to who signed
/// the app that made it.
struct SystemKeychain: SecretStore {

    static let service = "io.island.mila.Mila"

    func save(key: String, value: String) {
        guard let data = value.data(using: .utf8) else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: key,
        ]
        SecItemDelete(query as CFDictionary)
        guard !value.isEmpty else { return }
        var add = query
        add[kSecValueData as String] = data
        SecItemAdd(add as CFDictionary, nil)
    }

    func load(key: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func delete(key: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: key,
        ]
        SecItemDelete(query as CFDictionary)
    }

    /// True only when the keychain positively reports the item absent.
    ///
    /// Not the same question as `load(key:) == nil`: `load` collapses every
    /// non-success status to nil, so a read *error* (a locked keychain, say)
    /// looks identical to "not there". A deletion verified through `load`
    /// could therefore claim success over a credential still sitting in the
    /// keychain. Only `errSecItemNotFound` is proof of absence.
    func isAbsent(key: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: key,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecItemNotFound
    }
}
