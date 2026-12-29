import Foundation
import Combine
import Carbon.HIToolbox

/// Persists user-customized hotkey bindings (one per `HotkeyAction`) to
/// `UserDefaults` and re-publishes them so the Settings UI can observe edits.
///
/// Bindings are encoded as JSON under the key `hotkey.<action.rawValue>`. If
/// no binding has been saved (fresh install) the action's `defaults` value is
/// used.
@MainActor
final class HotkeySettings: ObservableObject {
    @Published private(set) var bindings: [HotkeyAction: HotkeyBinding] = [:]

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        var initial: [HotkeyAction: HotkeyBinding] = [:]
        for action in HotkeyAction.allCases {
            if let stored = Self.load(action: action, from: defaults) {
                initial[action] = stored
            } else if let fallback = HotkeyAction.defaults[action] {
                initial[action] = fallback
            }
        }
        self.bindings = initial
    }

    func binding(for action: HotkeyAction) -> HotkeyBinding {
        bindings[action] ?? HotkeyAction.defaults[action] ?? HotkeyBinding(
            keyCode: UInt32(kVK_ANSI_2), modifiers: UInt32(cmdKey)
        )
    }

    /// Atomically update a single action's binding and persist it.
    func setBinding(_ binding: HotkeyBinding, for action: HotkeyAction) {
        bindings[action] = binding
        Self.save(binding, action: action, into: defaults)
    }

    /// The other action that has this shortcut. Two with the same one would
    /// leave one of them dead.
    func action(using binding: HotkeyBinding, besides action: HotkeyAction) -> HotkeyAction? {
        HotkeyAction.allCases.first { $0 != action && self.binding(for: $0) == binding }
    }

    /// Restore the action to its compiled-in default. False, and nothing
    /// changes, when the other action uses that one now.
    @discardableResult
    func resetToDefault(_ action: HotkeyAction) -> Bool {
        if let fallback = HotkeyAction.defaults[action] {
            guard self.action(using: fallback, besides: action) == nil else { return false }
            setBinding(fallback, for: action)
        }
        defaults.removeObject(forKey: Self.key(action: action))
        return true
    }

    // MARK: - Storage

    private static func key(action: HotkeyAction) -> String {
        "hotkey.\(action.rawValue)"
    }

    private static func load(action: HotkeyAction, from defaults: UserDefaults) -> HotkeyBinding? {
        guard let data = defaults.data(forKey: key(action: action)) else { return nil }
        return try? JSONDecoder().decode(HotkeyBinding.self, from: data)
    }

    private static func save(_ binding: HotkeyBinding,
                             action: HotkeyAction,
                             into defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(binding) {
            defaults.set(data, forKey: key(action: action))
        }
    }
}
