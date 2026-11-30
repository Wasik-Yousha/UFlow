import Carbon.HIToolbox
import SwiftUI

/// Cmd+, — the hotkey and the model, plus the two switches the interface added.
struct SettingsView: View {
    @EnvironmentObject private var app: AppState

    var body: some View {
        Form {
            Section {
                Picker("Hold", selection: Binding(
                    get: { holdSelection },
                    set: { setHold($0) }
                )) {
                    ForEach(holdOptions, id: \.self) { modifiers in
                        Text(HotkeyManager.Trigger.holdName(modifiers)).tag(modifiers)
                    }
                }

                Picker("And press", selection: Binding(
                    get: { app.settings.hotkey.key },
                    set: { app.settings.hotkey.key = $0 }
                )) {
                    if !app.settings.hotkey.modifiers.isEmpty {
                        Text("Nothing").tag(Int?.none)
                    }
                    ForEach(keyOptions, id: \.self) { key in
                        Text(HotkeyManager.Trigger.keyName(key)).tag(Optional(key))
                    }
                }

                LabeledContent("Something else?") { HotkeyRecorder() }

                Picker("Behavior", selection: Binding(
                    get: { app.settings.effectiveHotkeyMode },
                    set: { app.settings.hotkeyMode = $0 }
                )) {
                    ForEach(HotkeyMode.allCases, id: \.self) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                // Modifiers alone always hold: as a toggle every stray tap would record.
                .disabled(app.settings.hotkey.key == nil)
            } header: {
                Text("Hotkey")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(app.settings.effectiveHotkeyMode.detail
                         + " \(GlobalShortcut.Combo.pasteLast.symbol) pastes the last dictation again.")
                    if app.settings.hotkey == .default {
                        Text("No Fn key on your keyboard? Choose Right Option.")
                    }
                }
                .foregroundStyle(.secondary)
            }

            Section {
                Picker("Language", selection: Binding(
                    get: { app.settings.language },
                    set: { app.settings.language = $0 }
                )) {
                    ForEach(SpeechLanguage.allCases, id: \.self) { language in
                        Text(language.label).tag(language)
                    }
                }
                .pickerStyle(.radioGroup) // four long labels don't fit segmented
                Text(app.settings.language.detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if app.settings.language.usesBanglaModel {
                    // Required by the model's licence (Indic Open Model License v1.0).
                    Text("Built with Indic-Transcribe-Flex from Bodhan AI / AI4Bharat.")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
                if app.settings.language.usesWhisper {
                    Text(app.engineDetailText)
                        .font(.callout)
                        .foregroundStyle(Tok.C.accent)
                    Toggle("Transcribe long dictations while I talk", isOn: Binding(
                        get: { app.settings.chunkWhileTalking },
                        set: { app.settings.chunkWhileTalking = $0 }
                    ))
                    Text("Bangla is transcribed at each pause, so letting go waits only for the last few seconds.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

                Picker("Model", selection: Binding(
                    get: { app.settings.backend },
                    set: { app.settings.backend = $0 }
                )) {
                    ForEach(BackendPreference.allCases, id: \.self) { preference in
                        Text(preference.label).tag(preference)
                    }
                }
                .disabled(app.settings.language == .banglaOnly) // the only mode with no Apple model
                Text(app.settings.backend.detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } header: {
                Text("Model")
            } footer: {
                Text("Changing this reloads the on-device model, which takes a moment before the next recording.")
                    .foregroundStyle(.secondary)
            }

            CleanupSection(cleanup: app.cleanup)

            Section {
                Picker("Appearance", selection: Binding(
                    get: { app.settings.appearance },
                    set: { app.settings.appearance = $0 }
                )) {
                    ForEach(AppearancePreference.allCases, id: \.self) { option in
                        Text(option.label).tag(option)
                    }
                }
                .pickerStyle(.segmented)

                Toggle("Transport sounds", isOn: Binding(
                    get: { app.settings.soundEnabled },
                    set: { app.settings.soundEnabled = $0 }
                ))
                Toggle("Show menu bar item", isOn: Binding(
                    get: { app.settings.showMenuBarItem },
                    set: { app.settings.showMenuBarItem = $0 }
                ))
                Toggle("Launch at login", isOn: Binding(
                    get: { app.settings.launchAtLogin },
                    set: { app.settings.launchAtLogin = $0 }
                ))
                Toggle("Check for updates", isOn: Binding(
                    get: { app.settings.checkForUpdates },
                    set: { app.settings.checkForUpdates = $0 }
                ))
            } header: {
                Text("Interface")
            } footer: {
                Text("The update check only asks GitHub for the latest version number.")
                    .foregroundStyle(.secondary)
            }

            Section("Dictionary") {
                LabeledContent("File") {
                    Button("Reveal dictionary.txt") {
                        Store.reveal(app.dictionary.fileURL)
                    }
                }
                Text("\(app.dictionary.entries.count) entries. Edit the file in any text editor — UFlow re-reads it when you come back.")
                    .font(.callout)
                    .foregroundStyle(.secondary)

                Toggle("Learn from my corrections", isOn: Binding(
                    get: { app.settings.learnFromCorrections },
                    set: { app.settings.learnFromCorrections = $0 }
                ))
                Text("Fix a misheard word right after dictating and UFlow suggests it for your dictionary. Nothing leaves your Mac.")
                    .font(.callout)
                    .foregroundStyle(.secondary)

                Toggle("Keep recordings to improve accuracy", isOn: Binding(
                    get: { app.settings.keepRecordings },
                    set: { app.settings.keepRecordings = $0 }
                ))
                Text("Keeps the newest \(Recordings.limit) recordings on this Mac so you can correct them in Transcriptions. Never uploaded.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                LabeledContent("Recordings") {
                    HStack(spacing: 8) {
                        Text("\(Recordings.count)").monospacedDigit().foregroundStyle(.secondary)
                        Button("Show") {
                            try? FileManager.default.createDirectory(at: Recordings.directory, withIntermediateDirectories: true)
                            NSWorkspace.shared.open(Recordings.directory)
                        }
                        Button("Delete All") { Recordings.deleteAll() }
                    }
                }
            }
        }
        .formStyle(.grouped)
        // Fixed height, scrolling: the full form is taller than a laptop
        // screen, and a window sized to fit it left the bottom unreachable.
        .frame(width: 460, height: formHeight)
        .fixedSize(horizontal: false, vertical: formHeight == nil)
    }

    // MARK: Hotkey menus

    /// The Hold menu, plus the current combination if it was recorded and
    /// isn't one of the standard choices.
    private var holdOptions: [[Int]] {
        let current = app.settings.hotkey.modifiers
        let standard = HotkeyManager.Trigger.holdChoices
        return standard.contains { HotkeyManager.Trigger.sameModifiers($0, current) } ? standard : [current] + standard
    }

    private var holdSelection: [Int] {
        let current = app.settings.hotkey.modifiers
        return holdOptions.first { HotkeyManager.Trigger.sameModifiers($0, current) } ?? current
    }

    /// Keys that make a valid hotkey with the chosen Hold (no Shift + letter,
    /// only F keys alone), plus a recorded key that isn't in the list.
    private var keyOptions: [Int] {
        let modifiers = app.settings.hotkey.modifiers
        var keys = HotkeyManager.Trigger.keyChoices.filter {
            HotkeyManager.Trigger(modifiers: modifiers, key: $0).problem == nil
        }
        if let key = app.settings.hotkey.key, !keys.contains(key) { keys.insert(key, at: 0) }
        return keys
    }

    private func setHold(_ modifiers: [Int]) {
        var trigger = app.settings.hotkey
        trigger.modifiers = modifiers
        if trigger.problem != nil { trigger.key = modifiers.isEmpty ? kVK_F5 : nil }
        app.settings.hotkey = trigger
    }

    /// 640 pt and scrolling; a debug snapshot can ask for the whole form.
    private var formHeight: CGFloat? {
        #if DEBUG
        if ProcessInfo.processInfo.environment["UFLOW_SNAPSHOT_FULL"] != nil { return nil }
        #endif
        return 640
    }
}

/// Settings → Hotkey: for a combination the menus don't list, listens for
/// the next one pressed, through the same listener that runs dictation.
private struct HotkeyRecorder: View {
    @EnvironmentObject private var app: AppState
    @State private var recording = false
    @State private var message: String?

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            if recording {
                HStack(spacing: 8) {
                    Text("Press your shortcut\u{2026}").foregroundStyle(Tok.C.accent)
                    Button("Cancel") { app.cancelHotkeyRecording() }
                }
            } else {
                Button("Record a Shortcut\u{2026}") { start() }
            }
            if let message {
                Text(message).font(.caption).foregroundStyle(.red).multilineTextAlignment(.trailing)
            }
        }
        .onDisappear { if recording { app.cancelHotkeyRecording() } }
    }

    private func start() {
        guard app.hotkeyInstalled else {
            message = "Allow UFlow in System Settings → Privacy & Security → Input Monitoring first."
            return
        }
        message = nil
        recording = true
        app.recordHotkey { result in
            recording = false
            if case .rejected(let reason) = result { message = reason }
        }
    }
}

/// Settings → Clean-up: the one model this Mac's memory suits, and its download.
private struct CleanupSection: View {
    @EnvironmentObject private var app: AppState
    @ObservedObject var cleanup: CleanupController

    var body: some View {
        Section {
            Toggle("Clean up what I say", isOn: Binding(
                // Shown off until the model is installed: it can't run before.
                get: { app.settings.cleanupEnabled && cleanup.isReady },
                set: { app.settings.cleanupEnabled = $0 }
            ))
            .disabled(!cleanup.isReady)

            Toggle("Polish like an editor", isOn: Binding(
                get: { app.settings.polishCleanup },
                set: { app.settings.polishCleanup = $0 }
            ))
            .disabled(!cleanup.isReady)
            Text("Also cuts filler and abandoned starts. Never drops না/not, a number or a name.")
                .font(.callout)
                .foregroundStyle(.secondary)

            Toggle("Leave out spoken padding", isOn: Binding(
                get: { app.settings.dropPadding },
                set: { app.settings.dropPadding = $0 }
            ))
            Text("Leaves out \u{201C}আচ্ছা শোনো, তোমাকে একটা কথা বলি\u{201D}, \u{201C}the thing is\u{201D} and the like.")
                .font(.callout)
                .foregroundStyle(.secondary)

            Toggle("Format for the app I'm in", isOn: Binding(
                get: { app.settings.formatForApp },
                set: { app.settings.formatForApp = $0 }
            ))
            Text("Plain text in code editors and terminals; no closing period on one-line chat messages.")
                .font(.callout)
                .foregroundStyle(.secondary)

            if cleanup.choices.count > 1 {
                Picker("Model", selection: Binding(
                    get: { cleanup.model },
                    set: { cleanup.choose($0) }
                )) {
                    ForEach(cleanup.choices, id: \.self) { choice in
                        Text("\(choice.displayName) — \(choice.tradeoff)").tag(choice)
                    }
                }
                LabeledContent("Download size") { Text(cleanup.sizeText).monospacedDigit() }
            } else {
                LabeledContent("Model") {
                    Text("\(cleanup.model.displayName) · \(cleanup.sizeText)")
                        .monospacedDigit()
                }
            }

            switch cleanup.phase {
            case .notDownloaded:
                LabeledContent("Status") {
                    Button("Download") { cleanup.startDownload() }
                }
                if let standIn = cleanup.standIn {
                    Text("Using \(standIn.displayName), already on this Mac, until this one is downloaded.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            case .downloading(let fraction):
                LabeledContent("Downloading") {
                    HStack(spacing: 8) {
                        ProgressView(value: fraction).frame(width: 140)
                        Text("\(Int(fraction * 100))%").monospacedDigit().foregroundStyle(.secondary)
                        Button("Cancel") { cleanup.cancelDownload() }
                    }
                }
            case .ready:
                LabeledContent("Status") {
                    HStack(spacing: 8) {
                        Text("Installed").foregroundStyle(Tok.C.accent)
                        Button("Remove") { cleanup.remove() }
                    }
                }
            case .failed(let reason):
                LabeledContent("Status") {
                    Button("Try again") { cleanup.startDownload() }
                }
                Text(reason)
                    .font(.callout)
                    .foregroundStyle(.red)
            }
        } header: {
            Text("Clean-up")
        } footer: {
            Text("Removes stutters and corrected slips (\u{201C}at five, no sorry, six\u{201D} → \u{201C}at six\u{201D}) and adds punctuation. Runs on your Mac; model picked for its \(cleanup.memoryText) of memory.")
                .foregroundStyle(.secondary)
        }
    }
}
