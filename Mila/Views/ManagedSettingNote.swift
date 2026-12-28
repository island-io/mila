import SwiftUI

/// The small "Managed by your organization" caption shown beside a Settings
/// control whose value a configuration profile locks (see `ManagedSettings`).
/// The control itself is disabled by its caller; this only explains why.
///
/// Takes the field so each note gets its own accessibility identifier
/// (`managed.<field path>`), so UI tests can tell which control is locked. A
/// lock that isn't a `ManagedField` passes its own path.
struct ManagedSettingNote: View {
    private let path: String

    init(field: ManagedField) { path = field.rawValue }
    init(path: String) { self.path = path }

    var body: some View {
        Label(ManagedSettings.note, systemImage: "building.2")
            .font(.caption)
            .foregroundStyle(.secondary)
            .help("Set by a configuration profile your organization installed. Ask your IT administrator to change it.")
            .accessibilityIdentifier("managed.\(path)")
    }
}
