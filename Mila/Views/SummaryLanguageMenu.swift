import SwiftUI

/// The "Summary language" submenu: Default (the global Settings → AI
/// → Output language value) plus the languages in the user's menus, with a ✓ on
/// whichever is in force for this recording. Picking an entry persists the
/// choice on the recording AND regenerates its summary + action items right
/// away; picking the ✓'d entry again does nothing. Every host's `onPick`
/// routes to `RecordingSummarizer.setSummaryLanguage(_:for:)`, which owns
/// both rules.
///
/// Offered on the summary itself, on the recording's page
/// (`AIOverviewSection`).
///
/// ✓-prefixed `Button`s rather than a `Picker`: the selection is OPTIONAL
/// (nil = Default), which a `Picker` over a non-optional enum doesn't model.
struct SummaryLanguageMenu: View {
    /// The recording's current override; nil = following the global setting.
    let current: RecordingLanguage?
    /// The global output language, shown in the Default entry's label so the
    /// user can see what "Default" will actually produce.
    let global: LiveAISettings.OutputLanguage
    let languages: [RecordingLanguage]
    /// Greys the entries out — while a summary is already in flight (the
    /// summarizer would discard and re-run anyway, but a disabled menu is
    /// clearer than a spinner that restarts), or while the recording is
    /// transcribing / has no transcript to summarise.
    var isDisabled: Bool = false
    /// nil clears the override; a language sets it.
    let onPick: (RecordingLanguage?) -> Void

    var body: some View {
        Menu("Summary language") {
            Button(label("Default (\(global.displayName))", selected: current == nil)) {
                onPick(nil)
            }
            .accessibilityIdentifier("summaryLanguage.default")
            Divider()
            ForEach(languages) { lang in
                Button(label("\(lang.displayName)", selected: current == lang)) {
                    onPick(lang)
                }
                .accessibilityIdentifier("summaryLanguage.\(lang.rawValue)")
            }
            Divider()
            MoreLanguagesButton()
        }
        .disabled(isDisabled)
        .accessibilityIdentifier("summaryLanguage.menu")
    }

    private func label(_ text: String, selected: Bool) -> String {
        selected ? "✓ \(text)" : text
    }
}
