import Carbon.HIToolbox
import SwiftUI

/// Settings: the everyday choices up top, everything else folded under
/// More settings. Shown as a page in the main window and as the Cmd+, window.
struct SettingsView: View {
    @EnvironmentObject private var app: AppState
    /// Shown as a page in the main window rather than its own window.
    var embedded = false

    @State private var showMore = false

    var body: some View {
        Form {
            // MARK: Everyday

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

                // Only a two-key shortcut can toggle: alone, every stray tap would record.
                if app.settings.hotkey.key != nil {
                    Picker("Behavior", selection: Binding(
                        get: { app.settings.effectiveHotkeyMode },
                        set: { app.settings.hotkeyMode = $0 }
                    )) {
                        ForEach(HotkeyMode.allCases, id: \.self) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                }
            } header: {
                Text("Shortcut")
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text(app.settings.hotkey == .default
                         ? "Hold Fn, talk, let go. No Fn key on your keyboard? Choose Right Option."
                         : app.settings.effectiveHotkeyMode.detail)
                    HotkeyRecorder()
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
                .pickerStyle(.radioGroup)
                .labelsHidden()
                Text(app.settings.language.detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if app.settings.language.usesWhisper {
                    Text(app.engineDetailText)
                        .font(.callout)
                        .foregroundStyle(Tok.C.accent)
                }
                if app.settings.language.usesBanglaModel {
                    // Required by the model's licence (Indic Open Model License v1.0).
                    Text("Built with Indic-Transcribe-Flex from Bodhan AI / AI4Bharat.")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            } header: {
                Text("Language")
            }

            CleanupSection(cleanup: app.cleanup)

            Section {
                Toggle("Sounds", isOn: Binding(
                    get: { app.settings.soundEnabled },
                    set: { app.settings.soundEnabled = $0 }
                ))
                Toggle("Open at login", isOn: Binding(
                    get: { app.settings.launchAtLogin },
                    set: { app.settings.launchAtLogin = $0 }
                ))
            } header: {
                Text("General")
            }

            // MARK: Everything else, folded away

            Section {
                DisclosureGroup("More settings", isExpanded: $showMore) {
                    moreSettings
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(embedded ? .hidden : .automatic)
        // Fixed height, scrolling: the full form is taller than a laptop
        // screen, and a window sized to fit it left the bottom unreachable.
        .frame(width: embedded ? nil : 460, height: embedded ? nil : formHeight)
        .frame(maxWidth: embedded ? 620 : nil)
        .fixedSize(horizontal: false, vertical: !embedded && formHeight == nil)
    }

    /// Settings most people never touch. Each has one line of explanation.
    @ViewBuilder private var moreSettings: some View {
        Picker("Speech model", selection: Binding(
            get: { app.settings.backend },
            set: { app.settings.backend = $0 }
        )) {
            ForEach(BackendPreference.allCases, id: \.self) { preference in
                Text(preference.label).tag(preference)
            }
        }
        .disabled(app.settings.language == .banglaOnly) // the only mode with no Apple model

        if app.settings.language.usesWhisper {
            Toggle("Transcribe long Bangla while I talk", isOn: Binding(
                get: { app.settings.chunkWhileTalking },
                set: { app.settings.chunkWhileTalking = $0 }
            ))
        }

        CleanupOptions(cleanup: app.cleanup)

        Toggle("Learn from my corrections", isOn: Binding(
            get: { app.settings.learnFromCorrections },
            set: { app.settings.learnFromCorrections = $0 }
        ))
        Toggle("Keep recordings on this Mac", isOn: Binding(
            get: { app.settings.keepRecordings },
            set: { app.settings.keepRecordings = $0 }
        ))
        if app.settings.keepRecordings || Recordings.count > 0 {
            LabeledContent("\(Recordings.count) recordings") {
                HStack(spacing: 8) {
                    Button("Show") {
                        try? FileManager.default.createDirectory(at: Recordings.directory, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(Recordings.directory)
                    }
                    Button("Delete All") { Recordings.deleteAll() }
                }
            }
        }
        LabeledContent("Dictionary file") {
            Button("Reveal") { Store.reveal(app.dictionary.fileURL) }
        }

        Picker("Appearance", selection: Binding(
            get: { app.settings.appearance },
            set: { app.settings.appearance = $0 }
        )) {
            ForEach(AppearancePreference.allCases, id: \.self) { option in
                Text(option.label).tag(option)
            }
        }
        Toggle("Show in menu bar", isOn: Binding(
            get: { app.settings.showMenuBarItem },
            set: { app.settings.showMenuBarItem = $0 }
        ))
        Toggle("Check for updates", isOn: Binding(
            get: { app.settings.checkForUpdates },
            set: { app.settings.checkForUpdates = $0 }
        ))
        Text("\(GlobalShortcut.Combo.pasteLast.symbol) pastes your last dictation again. Nothing you say leaves this Mac.")
            .font(.callout)
            .foregroundStyle(.secondary)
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
        VStack(alignment: .leading, spacing: 4) {
            if recording {
                HStack(spacing: 8) {
                    Text("Press your shortcut\u{2026}").foregroundStyle(Tok.C.accent)
                    Button("Cancel") { app.cancelHotkeyRecording() }
                }
            } else {
                Button("Other keys? Record a shortcut\u{2026}") { start() }
                    .buttonStyle(.link)
                    .foregroundStyle(Tok.C.accent)
            }
            if let message {
                Text(message).font(.caption).foregroundStyle(.red)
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

/// Settings → Clean-up: on/off and the model's download. The finer switches
/// live in More settings (`CleanupOptions`).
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

            switch cleanup.phase {
            case .notDownloaded:
                LabeledContent("\(cleanup.model.displayName) · \(cleanup.sizeText)") {
                    Button("Download") { cleanup.startDownload() }
                }
                if let standIn = cleanup.standIn {
                    Text("Using \(standIn.displayName) until then.")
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
                LabeledContent(cleanup.model.displayName) {
                    Text("Installed").foregroundStyle(Tok.C.accent)
                }
            case .failed(let reason):
                LabeledContent("Download failed") {
                    Button("Try again") { cleanup.startDownload() }
                }
                Text(reason)
                    .font(.callout)
                    .foregroundStyle(.red)
            }
        } header: {
            Text("Clean-up")
        } footer: {
            Text("Removes stutters and slips (\u{201C}at five, no sorry, six\u{201D} → \u{201C}at six\u{201D}) and adds punctuation. Runs on your Mac.")
                .foregroundStyle(.secondary)
        }
    }
}

/// The clean-up switches most people leave alone.
private struct CleanupOptions: View {
    @EnvironmentObject private var app: AppState
    @ObservedObject var cleanup: CleanupController

    var body: some View {
        if cleanup.choices.count > 1 {
            Picker("Clean-up model", selection: Binding(
                get: { cleanup.model },
                set: { cleanup.choose($0) }
            )) {
                ForEach(cleanup.choices, id: \.self) { choice in
                    Text("\(choice.displayName) — \(choice.tradeoff)").tag(choice)
                }
            }
        }
        if cleanup.isReady {
            LabeledContent("Clean-up model file") {
                Button("Remove") { cleanup.remove() }
            }
        }
        Toggle("Polish like an editor", isOn: Binding(
            get: { app.settings.polishCleanup },
            set: { app.settings.polishCleanup = $0 }
        ))
        .disabled(!cleanup.isReady)
        Toggle("Leave out spoken padding", isOn: Binding(
            get: { app.settings.dropPadding },
            set: { app.settings.dropPadding = $0 }
        ))
        Toggle("Format for the app I'm in", isOn: Binding(
            get: { app.settings.formatForApp },
            set: { app.settings.formatForApp = $0 }
        ))
    }
}
