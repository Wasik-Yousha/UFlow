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
                    Text(ShortcutHelp.note(app.settings))
                    if let caps = KeyCaps.current() { Text(ShortcutHelp.keyboardNote(caps)) }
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
                Picker("Next language", selection: Binding(
                    get: { app.settings.languageShortcut },
                    set: { app.settings.languageShortcut = $0 }
                )) {
                    ForEach(LanguageShortcut.allCases, id: \.self) { Text($0.name).tag($0) }
                }
                if let note = LanguageShortcutHelp.note(app) {
                    Text(note).font(.callout).foregroundStyle(.secondary)
                }
            } header: {
                Text("Language")
            }

            CleanupSection(cleanup: app.cleanup)

            Section {
                MicrophonePicker()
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

// =============================================================================
// MARK: - Settings page in the main window (deck-styled)
// =============================================================================

/// The Settings page under the deck: the same recessed modules, silkscreen
/// labels and hardware controls as the rest of the window. Everyday choices
/// in four modules; the rest folded into MORE.
struct SettingsPage: View {
    @EnvironmentObject private var app: AppState
    @State private var showMore = Self.snapshotBottom

    /// DEBUG snapshots: `UFLOW_SNAPSHOT_BOTTOM=1` opens MORE and scrolls down.
    private static var snapshotBottom: Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment["UFLOW_SNAPSHOT_BOTTOM"] != nil
        #else
        false
        #endif
    }

    var body: some View {
        ScrollView {
            VStack(spacing: Tok.S.s16) {
                // Side-by-side modules share one height, like a rack.
                HStack(alignment: .top, spacing: Tok.S.s16) {
                    DeckPanel(title: "Shortcut") { ShortcutModule() }
                    DeckPanel(title: "Language") { LanguageModule() }
                }
                .fixedSize(horizontal: false, vertical: true)
                HStack(alignment: .top, spacing: Tok.S.s16) {
                    DeckPanel(title: "Clean-up") { CleanupModule(cleanup: app.cleanup) }
                    DeckPanel(title: "General") { GeneralModule() }
                }
                .fixedSize(horizontal: false, vertical: true)
                MoreModule(expanded: $showMore)
            }
            .padding(.top, Tok.S.s4)
            .padding(.bottom, Tok.S.s24)
        }
        .scrollIndicators(.never)
        .defaultScrollAnchor(Self.snapshotBottom ? .bottom : .top)
    }
}

// MARK: Building blocks

/// A recessed module with a silkscreened title, sized to its content.
private struct DeckPanel<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: Tok.S.s12) {
            SilkLabel(text: title)
            content
        }
        .padding(.horizontal, Tok.S.s16)
        .padding(.top, Tok.S.s8)
        .padding(.bottom, Tok.S.s16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Tok.C.panelFace, in: RoundedRectangle(cornerRadius: Tok.R.panel, style: .continuous))
        .emboss(Tok.R.panel)
    }
}

/// One line in a module: a name on the left, a control on the right.
private struct DeckRow<Control: View>: View {
    let label: String
    @ViewBuilder var control: Control

    var body: some View {
        HStack(spacing: Tok.S.s12) {
            Text(label)
                .tokType(Tok.T.term)
                .foregroundStyle(Tok.C.textPrimary)
            Spacer(minLength: Tok.S.s8)
            control
        }
        .frame(minHeight: 30)
    }
}

/// Small explanatory text under a row.
private struct DeckNote: View {
    let text: String
    var tint: Color = Tok.C.textSecondary
    var body: some View {
        Text(text)
            .tokType(Tok.T.caption)
            .foregroundStyle(tint)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// A rocker switch: a dark well with a lit lamp when on.
private struct DeckSwitch: View {
    @Binding var isOn: Bool
    var enabled = true

    var body: some View {
        Button {
            guard enabled else { return }
            SoundKit.play(.tabSwitch)
            withAnimation(Tok.M.hover) { isOn.toggle() }
        } label: {
            ZStack(alignment: isOn ? .trailing : .leading) {
                Capsule()
                    .fill(Tok.C.field)
                    .overlay(Capsule().strokeBorder(Tok.C.panelRule, lineWidth: Tok.W.hairline))
                    .frame(width: 40, height: 20)
                Circle()
                    .fill(isOn ? Tok.C.ledLamp : Tok.C.stopTop)
                    .shadow(color: isOn ? Tok.C.ledLamp.opacity(Tok.Sh.ledGlowOpacity) : .clear,
                            radius: Tok.Sh.ledGlowRadius)
                    .frame(width: 14, height: 14)
                    .padding(.horizontal, 3)
            }
            .opacity(enabled ? 1 : 0.4)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? [.isSelected] : [])
    }
}

/// A recessed readout that opens a menu: the current value and a chevron.
private struct DeckMenu<Value: Hashable>: View {
    let value: Value
    let options: [Value]
    let name: (Value) -> String
    let select: (Value) -> Void

    var body: some View {
        Menu {
            ForEach(options, id: \.self) { option in
                Button {
                    select(option)
                } label: {
                    if option == value { Label(name(option), systemImage: "checkmark") } else { Text(name(option)) }
                }
            }
        } label: {
            HStack(spacing: Tok.S.s8) {
                Text(name(value))
                    .tokType(Tok.T.term)
                    .foregroundStyle(Tok.C.accent)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Tok.C.textTertiary)
            }
            .padding(.horizontal, Tok.S.s12)
            .frame(height: 30)
            .background(Tok.C.field, in: RoundedRectangle(cornerRadius: Tok.R.card, style: .continuous))
            .emboss(Tok.R.card, inset: true)
            .contentShape(.rect)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
    }
}

/// Two or more hardware keys side by side; the chosen one is lit.
private struct DeckSegments<Value: Hashable>: View {
    let value: Value
    let options: [(Value, String)]
    let select: (Value) -> Void

    var body: some View {
        HStack(spacing: Tok.S.s4) {
            ForEach(options, id: \.0) { option, title in
                let selected = option == value
                Button {
                    SoundKit.play(.tabSwitch)
                    select(option)
                } label: {
                    Text(title)
                        .tokType(Tok.T.button)
                        .foregroundStyle(selected ? Tok.C.accent : Tok.C.textSecondary)
                        .padding(.horizontal, Tok.S.s12)
                        .frame(height: 28)
                        .background(selected ? Tok.C.surfaceRaised : Tok.C.field,
                                    in: RoundedRectangle(cornerRadius: Tok.R.panel, style: .continuous))
                        .overlay(alignment: .bottom) {
                            if selected { Rectangle().fill(Tok.C.accent).frame(height: Tok.W.medium) }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: Tok.R.panel, style: .continuous))
                        .emboss(Tok.R.panel, inset: !selected)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
            }
        }
    }
}

/// A selectable line with an indicator lamp, like a deck's input selector.
private struct DeckSelector: View {
    let title: String
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button {
            SoundKit.play(.tabSwitch)
            action()
        } label: {
            HStack(spacing: Tok.S.s12) {
                Circle()
                    .fill(selected ? Tok.C.ledLamp : Tok.C.ledLampOff)
                    .shadow(color: selected ? Tok.C.ledLamp.opacity(Tok.Sh.ledGlowOpacity) : .clear,
                            radius: Tok.Sh.ledGlowRadius)
                    .frame(width: 8, height: 8)
                Text(title)
                    .tokType(Tok.T.term)
                    .foregroundStyle(selected ? Tok.C.textPrimary : Tok.C.textSecondary)
                Spacer()
            }
            .padding(.horizontal, Tok.S.s12)
            .frame(height: 30)
            .background(selected || hovering ? Tok.C.surfaceRaised : .clear,
                        in: RoundedRectangle(cornerRadius: Tok.R.panel, style: .continuous))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(Tok.M.hover, value: hovering)
    }
}

// MARK: Modules

private struct ShortcutModule: View {
    @EnvironmentObject private var app: AppState
    @State private var recording = false
    @State private var message: String?

    private typealias Trigger = HotkeyManager.Trigger

    var body: some View {
        VStack(alignment: .leading, spacing: Tok.S.s8) {
            DeckRow(label: "Hold") {
                DeckMenu(value: holdSelection, options: holdOptions, name: Trigger.holdName) { setHold($0) }
            }
            DeckRow(label: "And press") {
                DeckMenu(value: app.settings.hotkey.key, options: keyOptions,
                         name: { $0.map(Trigger.keyName) ?? "Nothing" }) { app.settings.hotkey.key = $0 }
            }
            if app.settings.hotkey.key != nil {
                DeckRow(label: "Mode") {
                    DeckSegments(value: app.settings.effectiveHotkeyMode,
                                 options: [(.hold, "Hold"), (.toggle, "Tap")]) { app.settings.hotkeyMode = $0 }
                }
            }
            DeckNote(text: ShortcutHelp.note(app.settings))
            if let caps = KeyCaps.current() {
                DeckNote(text: ShortcutHelp.keyboardNote(caps), tint: Tok.C.textTertiary)
            }
            HStack(spacing: Tok.S.s8) {
                if recording {
                    Text("Press your shortcut\u{2026}")
                        .tokType(Tok.T.caption)
                        .foregroundStyle(Tok.C.accent)
                    TokTextButton(title: "Cancel", tint: Tok.C.textSecondary, sound: .tabSwitch) {
                        app.cancelHotkeyRecording()
                    }
                } else {
                    TokTextButton(title: "Record other keys", sound: .tabSwitch, bordered: true) { record() }
                }
            }
            if let message { DeckNote(text: message, tint: Tok.C.danger) }
        }
        .onDisappear { if recording { app.cancelHotkeyRecording() } }
    }

    private var holdOptions: [[Int]] {
        let current = app.settings.hotkey.modifiers
        let standard = Trigger.holdChoices
        return standard.contains { Trigger.sameModifiers($0, current) } ? standard : [current] + standard
    }

    private var holdSelection: [Int] {
        let current = app.settings.hotkey.modifiers
        return holdOptions.first { Trigger.sameModifiers($0, current) } ?? current
    }

    private var keyOptions: [Int?] {
        let modifiers = app.settings.hotkey.modifiers
        var keys: [Int?] = modifiers.isEmpty ? [] : [nil]
        let valid = Trigger.keyChoices.filter { Trigger(modifiers: modifiers, key: $0).problem == nil }
        if let key = app.settings.hotkey.key, !valid.contains(key) { keys.append(key) }
        return keys + valid.map { Optional($0) }
    }

    private func setHold(_ modifiers: [Int]) {
        var trigger = app.settings.hotkey
        trigger.modifiers = modifiers
        if trigger.problem != nil { trigger.key = modifiers.isEmpty ? kVK_F5 : nil }
        app.settings.hotkey = trigger
    }

    private func record() {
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

private struct LanguageModule: View {
    @EnvironmentObject private var app: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: Tok.S.s4) {
            ForEach(SpeechLanguage.allCases, id: \.self) { language in
                DeckSelector(title: language.label, selected: app.settings.language == language) {
                    app.settings.language = language
                }
            }
            DeckNote(text: app.settings.language.detail)
                .padding(.top, Tok.S.s4)
            if app.settings.language.usesWhisper {
                DeckNote(text: app.engineDetailText, tint: Tok.C.engineTag)
            }
            if app.settings.language.usesBanglaModel {
                // Required by the model's licence (Indic Open Model License v1.0).
                Text("Built with Indic-Transcribe-Flex from Bodhan AI / AI4Bharat.")
                    .tokType(Tok.T.caption)
                    .foregroundStyle(Tok.C.textTertiary)
            }
            DeckRow(label: "Next language") {
                DeckMenu(value: app.settings.languageShortcut, options: LanguageShortcut.allCases,
                         name: \.name) { app.settings.languageShortcut = $0 }
            }
            .padding(.top, Tok.S.s4)
            if let note = LanguageShortcutHelp.note(app) {
                DeckNote(text: note, tint: app.languageShortcutUnavailable ? Tok.C.danger : Tok.C.textSecondary)
            }
        }
    }
}

/// Wording under the language shortcut, for both Settings views.
@MainActor
enum LanguageShortcutHelp {
    static func note(_ app: AppState) -> String? {
        let choice = app.settings.languageShortcut
        guard choice != .off else { return nil }
        if app.languageShortcutUnavailable { return "Another app already uses \(choice.name). Pick another." }
        if let caution = choice.caution { return caution }
        let base = "Press \(choice.name) anywhere to step to the next language. A note on screen says which one is on."
        return choice.overlaps(app.settings.hotkey)
            ? base + " It starts with your dictation keys, so press it quickly (or pick one without them)."
            : base
    }
}

private struct CleanupModule: View {
    @EnvironmentObject private var app: AppState
    @ObservedObject var cleanup: CleanupController

    var body: some View {
        VStack(alignment: .leading, spacing: Tok.S.s8) {
            DeckRow(label: "Clean up what I say") {
                DeckSwitch(isOn: Binding(
                    get: { app.settings.cleanupEnabled && cleanup.isReady },
                    set: { app.settings.cleanupEnabled = $0 }
                ), enabled: cleanup.isReady)
            }
            switch cleanup.phase {
            case .notDownloaded:
                DeckRow(label: "\(cleanup.model.displayName) · \(cleanup.sizeText)") {
                    TokTextButton(title: "Download", sound: .tabSwitch, bordered: true) { cleanup.startDownload() }
                }
                if let standIn = cleanup.standIn {
                    DeckNote(text: "Using \(standIn.displayName) until then.")
                }
            case .downloading(let fraction):
                DeckRow(label: "Downloading") {
                    HStack(spacing: Tok.S.s8) {
                        ProgressView(value: fraction).frame(width: 110).tint(Tok.C.accent)
                        Text("\(Int(fraction * 100))%")
                            .tokType(Tok.T.count)
                            .foregroundStyle(Tok.C.textSecondary)
                            .monospacedDigit()
                        TokTextButton(title: "Cancel", tint: Tok.C.textSecondary, sound: .tabSwitch) {
                            cleanup.cancelDownload()
                        }
                    }
                }
            case .ready:
                DeckRow(label: cleanup.model.displayName) {
                    Text("Installed").tokType(Tok.T.count).foregroundStyle(Tok.C.micLive)
                }
            case .failed(let reason):
                DeckRow(label: "Download failed") {
                    TokTextButton(title: "Try again", sound: .tabSwitch, bordered: true) { cleanup.startDownload() }
                }
                DeckNote(text: reason, tint: Tok.C.danger)
            }
            DeckNote(text: "Removes stutters and slips (\u{201C}at five, no sorry, six\u{201D} → \u{201C}at six\u{201D}) and adds punctuation. Runs on your Mac.")
        }
    }
}

private struct GeneralModule: View {
    @EnvironmentObject private var app: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: Tok.S.s8) {
            MicrophoneRow()
            DeckRow(label: "Sounds") {
                DeckSwitch(isOn: Binding(get: { app.settings.soundEnabled }, set: { app.settings.soundEnabled = $0 }))
            }
            DeckRow(label: "Open at login") {
                DeckSwitch(isOn: Binding(get: { app.settings.launchAtLogin }, set: { app.settings.launchAtLogin = $0 }))
            }
            DeckRow(label: "Appearance") {
                DeckSegments(value: app.settings.appearance,
                             options: AppearancePreference.allCases.map { ($0, $0 == .system ? "Auto" : $0.label) }) {
                    app.settings.appearance = $0
                }
            }
            DeckNote(text: "\(GlobalShortcut.Combo.pasteLast.symbol) pastes your last dictation again. Nothing you say leaves this Mac.")
        }
    }
}

/// Which microphone to record from. "System default" follows System
/// Settings → Sound; a chosen mic that is unplugged falls back to it.
private struct MicrophoneRow: View {
    @EnvironmentObject private var app: AppState
    @ObservedObject private var list = InputDeviceList.shared

    var body: some View {
        let choice = app.settings.microphoneUID
        VStack(alignment: .leading, spacing: Tok.S.s4) {
            DeckRow(label: "Microphone") {
                DeckMenu(value: choice,
                         options: [nil] + list.devices.map(\.uid) + (missing ? [choice] : []),
                         name: name) { uid in
                    SoundKit.play(.tabSwitch)
                    app.settings.microphoneUID = uid
                }
            }
            DeckNote(text: MicrophoneChoice.note(choice: choice, list: list),
                     tint: missing || list.devices.isEmpty ? Tok.C.engineTag : Tok.C.textSecondary)
        }
        .onAppear { list.refresh() }
    }

    /// The saved mic isn't plugged in right now.
    private var missing: Bool {
        guard let uid = app.settings.microphoneUID else { return false }
        return !list.devices.contains { $0.uid == uid }
    }

    private func name(_ uid: String?) -> String { MicrophoneChoice.name(uid, list: list) }
}

/// The same choice as `MicrophoneRow`, as a standard picker for the ⌘, window.
private struct MicrophonePicker: View {
    @EnvironmentObject private var app: AppState
    @ObservedObject private var list = InputDeviceList.shared

    var body: some View {
        let choice = app.settings.microphoneUID
        let missing = choice.map { uid in !list.devices.contains { $0.uid == uid } } ?? false
        Picker("Microphone", selection: Binding(
            get: { app.settings.microphoneUID },
            set: { app.settings.microphoneUID = $0 }
        )) {
            Text("System default").tag(String?.none)
            ForEach(list.devices) { device in
                Text(device.name).tag(Optional(device.uid))
            }
            if missing { Text("Not connected").tag(choice) }
        }
        Text(MicrophoneChoice.note(choice: choice, list: list))
            .font(.callout)
            .foregroundStyle(.secondary)
            .onAppear { list.refresh() }
    }
}

/// Shortcut wording for both Settings views.
@MainActor
enum ShortcutHelp {
    static func note(_ settings: AppSettings) -> String {
        guard settings.hotkey == .default else { return settings.effectiveHotkeyMode.detail }
        guard KeyCaps.current() != nil else {
            return "Hold Fn, talk, let go. No Fn key on your keyboard? Choose Right Option."
        }
        return "A PC keyboard has no Fn key the Mac can see. Choose Right Alt, or Hold Windows and press Space."
    }

    /// Why the names differ from a Mac's: the keys are named as printed.
    static func keyboardNote(_ caps: KeyCaps.Info) -> String {
        let named = "Key names match your \(caps.keyboard), with the Mac name in brackets."
        return caps.swapsControlCommand
            ? named + " Ctrl and Windows are swapped in System Settings → Keyboard → Keyboard Shortcuts → Modifier Keys, so your Ctrl keys act as Command."
            : named + " The Windows key acts as Command."
    }
}

/// Microphone wording for both Settings views.
@MainActor
enum MicrophoneChoice {
    static func name(_ uid: String?, list: InputDeviceList) -> String {
        guard let uid else { return "System default" }
        return list.devices.first { $0.uid == uid }?.name ?? "Not connected"
    }

    static func note(choice: String?, list: InputDeviceList) -> String {
        guard !list.devices.isEmpty else {
            return "No microphone connected. Mac mini, Mac Studio and Mac Pro have no built-in mic: plug one in."
        }
        let fallback = list.systemDefault?.name ?? "none"
        if let choice, !list.devices.contains(where: { $0.uid == choice }) {
            return "Your chosen mic isn't connected. Using \(fallback) until it is."
        }
        return choice == nil ? "Follows System Settings → Sound. Now: \(fallback)." : "Used for every dictation, whatever System Settings says."
    }
}

private struct MoreModule: View {
    @EnvironmentObject private var app: AppState
    @Binding var expanded: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Tok.S.s12) {
            Button {
                SoundKit.play(.tabSwitch)
                withAnimation(Tok.M.sheet) { expanded.toggle() }
            } label: {
                HStack(spacing: Tok.S.s8) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .bold))
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                    Text("More settings")
                        .tokType(Tok.T.tab)
                    Spacer()
                }
                .foregroundStyle(expanded ? Tok.C.accent : Tok.C.textSecondary)
                .frame(height: 28)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)

            if expanded {
                HStack(alignment: .top, spacing: Tok.S.s32) {
                    VStack(alignment: .leading, spacing: Tok.S.s8) {
                        DeckRow(label: "Speech model") {
                            DeckMenu(value: app.settings.backend, options: BackendPreference.allCases,
                                     name: \.label) { app.settings.backend = $0 }
                        }
                        if app.settings.language.usesWhisper {
                            DeckRow(label: "Transcribe long Bangla while I talk") {
                                switchFor(\.chunkWhileTalking)
                            }
                        }
                        if app.cleanup.choices.count > 1 {
                            DeckRow(label: "Clean-up model") {
                                DeckMenu(value: app.cleanup.model, options: app.cleanup.choices,
                                         name: \.displayName) { app.cleanup.choose($0) }
                            }
                        }
                        DeckRow(label: "Polish like an editor") { switchFor(\.polishCleanup) }
                        DeckRow(label: "Leave out spoken padding") { switchFor(\.dropPadding) }
                        DeckRow(label: "Format for the app I'm in") { switchFor(\.formatForApp) }
                    }
                    VStack(alignment: .leading, spacing: Tok.S.s8) {
                        DeckRow(label: "Learn from my corrections") { switchFor(\.learnFromCorrections) }
                        DeckRow(label: "Keep recordings on this Mac") { switchFor(\.keepRecordings) }
                        DeckRow(label: "Show in menu bar") { switchFor(\.showMenuBarItem) }
                        DeckRow(label: "Check for updates") { switchFor(\.checkForUpdates) }
                        HStack(spacing: Tok.S.s16) {
                            TokTextButton(title: "Dictionary file", sound: .tabSwitch, bordered: true) {
                                Store.reveal(app.dictionary.fileURL)
                            }
                            TokTextButton(title: "Recordings (\(Recordings.count))", sound: .tabSwitch, bordered: true) {
                                try? FileManager.default.createDirectory(at: Recordings.directory, withIntermediateDirectories: true)
                                NSWorkspace.shared.open(Recordings.directory)
                            }
                            if app.cleanup.isReady {
                                TokTextButton(title: "Remove clean-up model", tint: Tok.C.danger, sound: .tabSwitch) {
                                    app.cleanup.remove()
                                }
                            }
                        }
                        .padding(.top, Tok.S.s4)
                    }
                }
                .transition(.opacity)
            }
        }
        .padding(.horizontal, Tok.S.s16)
        .padding(.vertical, Tok.S.s8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Tok.C.panelFace, in: RoundedRectangle(cornerRadius: Tok.R.panel, style: .continuous))
        .emboss(Tok.R.panel)
    }

    private func switchFor(_ key: ReferenceWritableKeyPath<AppSettings, Bool>) -> DeckSwitch {
        DeckSwitch(isOn: Binding(get: { app.settings[keyPath: key] }, set: { app.settings[keyPath: key] = $0 }))
    }
}
