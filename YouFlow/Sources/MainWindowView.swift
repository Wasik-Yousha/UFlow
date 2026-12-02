import SwiftUI

/// The main window: hardware deck on top, tabs, then the working area.
struct MainWindowView: View {
    enum Tab: String, CaseIterable, Identifiable {
        case transcriptions, dictionary, voiceNotes, settings
        var id: String { rawValue }
        var title: String {
            switch self {
            case .transcriptions: "Transcriptions"
            case .dictionary: "Dictionary"
            case .voiceNotes: "Voice Notes"
            case .settings: "Settings"
            }
        }
    }

    @EnvironmentObject private var app: AppState
    @State private var tab: Tab
    @State private var dropTargeted = false
    /// "Later" hides the strip for that version only; the next one shows again.
    @AppStorage("updates.dismissedVersion") private var dismissedUpdate = ""

    /// Non-zero only when rendering a snapshot, so the meter has something to
    /// show in a still image.
    private let previewLevel: Double

    init() {
        #if DEBUG
        _tab = State(initialValue: Snapshot.isActive ? Snapshot.tab : .transcriptions)
        previewLevel = Snapshot.level
        #else
        _tab = State(initialValue: .transcriptions)
        previewLevel = 0
        #endif
    }

    var body: some View {
        ZStack(alignment: .top) {
            Tok.C.appBg.ignoresSafeArea()

            // The speakers sit behind the chassis and run past its lower edge,
            // exactly as they do on the real cabinet.
            SpeakerLayer()

            VStack(spacing: Tok.S.s8) {
                DeckView(previewLevel: previewLevel)
                TabStrip(selection: $tab)
                if let update = app.updates.available, dismissedUpdate != update.version {
                    UpdateStrip(update: update) { dismissedUpdate = update.version }
                        .transition(.opacity)
                }

                Group {
                    switch tab {
                    case .transcriptions: TranscriptionsView()
                    case .dictionary: DictionaryView()
                    case .voiceNotes: VoiceNotesView()
                    case .settings: SettingsPage()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .padding(.horizontal, Tok.S.s40 + Tok.S.s32)
            .padding(.top, Tok.S.s12)
            .padding(.bottom, Tok.S.s16)
        }
        .frame(minWidth: Tok.L.windowMinWidth, minHeight: Tok.L.windowMinHeight)
        // Drop a voice note anywhere on the window to transcribe it.
        .overlay {
            if dropTargeted {
                DropOverlay()
                    .transition(.opacity)
            }
        }
        .animation(Tok.M.listRow, value: dropTargeted)
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
            Self.loadURLs(from: providers) { urls in
                tab = .voiceNotes
                app.transcribeFiles(urls)
            }
            return true
        }
        .onReceive(NotificationCenter.default.publisher(for: .showVoiceNotes)) { _ in
            tab = .voiceNotes
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            // Picks up edits made to dictionary.txt in a text editor.
            app.dictionary.reloadIfChanged()
        }
    }
}

extension MainWindowView {
    /// File URLs from a drop, delivered together on the main actor.
    static func loadURLs(from providers: [NSItemProvider], then deliver: @escaping @MainActor ([URL]) -> Void) {
        let group = DispatchGroup()
        let lock = NSLock()
        var urls: [URL] = []
        for provider in providers where provider.canLoadObject(ofClass: URL.self) {
            group.enter()
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                if let url { lock.withLock { urls.append(url) } }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            let found = lock.withLock { urls }
            MainActor.assumeIsolated { deliver(found) }
        }
    }
}

/// Shown while a file is dragged over the window.
private struct DropOverlay: View {
    var body: some View {
        ZStack {
            Tok.C.appBg.opacity(0.88)
            VStack(spacing: Tok.S.s8) {
                Image(systemName: "waveform.badge.plus")
                    .font(.system(size: 34, weight: .medium))
                    .foregroundStyle(Tok.Brand.vermilion)
                Text("Drop to transcribe")
                    .tokType(Tok.T.tab)
                    .foregroundStyle(Tok.C.textPrimary)
                Text("Voice notes from WhatsApp or Telegram, Voice Memos, .m4a, .mp3, .wav")
                    .tokType(Tok.T.caption)
                    .foregroundStyle(Tok.C.textSecondary)
            }
            .padding(Tok.S.s32)
            .background(Tok.C.surface, in: RoundedRectangle(cornerRadius: Tok.R.panel, style: .continuous))
            .emboss(Tok.R.panel)
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}

// MARK: - Speakers

private struct SpeakerLayer: View {
    var body: some View {
        HStack {
            SpeakerGrille()
                .frame(width: Tok.L.speakerDiameter, height: Tok.L.speakerDiameter)
                .offset(x: -Tok.L.speakerDiameter * 0.34)
            Spacer()
            SpeakerGrille()
                .frame(width: Tok.L.speakerDiameter, height: Tok.L.speakerDiameter)
                .offset(x: Tok.L.speakerDiameter * 0.34)
        }
        .padding(.top, Tok.S.s20)
        .frame(maxHeight: .infinity, alignment: .top)
    }
}

// MARK: - Tabs

private struct TabStrip: View {
    @Binding var selection: MainWindowView.Tab
    /// Where the gear goes back to when it's pressed a second time.
    @State private var beforeSettings: MainWindowView.Tab = .transcriptions

    var body: some View {
        HStack(spacing: Tok.S.s8) {
            // Settings opens from the gear on the right, not a tab of its own.
            ForEach(MainWindowView.Tab.allCases.filter { $0 != .settings }) { tab in
                TabButton(tab: tab, isSelected: selection == tab) {
                    guard selection != tab else { return }
                    withAnimation(Tok.M.tab) { selection = tab }
                }
            }

            Spacer()

            HStack(spacing: Tok.S.s8) {
                Text("UFlow")
                    .tokType(Tok.T.tab)
                    .foregroundStyle(Tok.C.accent)
                Image(systemName: "waveform")
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(Tok.C.accent)
                SettingsButton(isSelected: selection == .settings) {
                    withAnimation(Tok.M.tab) {
                        if selection == .settings {
                            selection = beforeSettings
                        } else {
                            beforeSettings = selection
                            selection = .settings
                        }
                    }
                }
            }
        }
        .padding(.horizontal, Tok.S.s12)
        .frame(height: Tok.L.tabStripHeight)
        .background(Tok.Grad.chassis, in: RoundedRectangle(cornerRadius: Tok.R.panel, style: .continuous))
        .emboss(Tok.R.panel)
    }
}

private struct TabButton: View {
    let tab: MainWindowView.Tab
    let isSelected: Bool
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button {
            SoundKit.play(.tabSwitch)
            action()
        } label: {
            Text(tab.title)
                .tokType(Tok.T.tab)
                .foregroundStyle(isSelected ? Tok.C.accent : Tok.C.textSecondary)
                .padding(.horizontal, Tok.S.s16)
                .frame(height: 30)
                .background(
                    isSelected || hovering ? Tok.C.panelFace : .clear,
                    in: RoundedRectangle(cornerRadius: Tok.R.panel, style: .continuous)
                )
                .overlay(alignment: .bottom) {
                    if isSelected {
                        Rectangle()
                            .fill(Tok.C.accent)
                            .frame(height: Tok.W.medium)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: Tok.R.panel, style: .continuous))
                .emboss(Tok.R.panel)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(Tok.M.hover, value: hovering)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }
}

/// The gear at the right of the tab strip, built like a hardware key: it
/// sinks into a lit well while Settings is open and pops back out (returning
/// to the previous page) when pressed again.
private struct SettingsButton: View {
    let isSelected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button {
            SoundKit.play(.tabSwitch)
            action()
        } label: {
            Image(systemName: "gearshape.fill")
                .font(.system(size: 15, weight: .regular))
                .foregroundStyle(isSelected || hovering ? Tok.C.accent : Tok.C.textSecondary)
                .frame(width: 34, height: 30)
                .background(
                    isSelected ? Tok.C.field : (hovering ? Tok.C.panelFace : .clear),
                    in: RoundedRectangle(cornerRadius: Tok.R.panel, style: .continuous)
                )
                .overlay(alignment: .bottom) {
                    if isSelected { Rectangle().fill(Tok.C.accent).frame(height: Tok.W.medium) }
                }
                .clipShape(RoundedRectangle(cornerRadius: Tok.R.panel, style: .continuous))
                .emboss(Tok.R.panel, inset: isSelected)
                // Pressed in: a hair lower than its neighbours.
                .offset(y: isSelected ? 1 : 0)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(isSelected ? "Close Settings" : "Settings")
        .onHover { hovering = $0 }
        .animation(Tok.M.press, value: isSelected)
        .animation(Tok.M.hover, value: hovering)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }
}

/// "UFlow 1.5.3 is ready" under the tabs: one click updates in place and
/// the strip shows the progress until UFlow reopens.
private struct UpdateStrip: View {
    let update: UpdateChecker.Release
    let later: () -> Void
    @ObservedObject private var updater = InAppUpdater.shared

    var body: some View {
        HStack(spacing: Tok.S.s12) {
            Circle()
                .fill(Tok.C.ledLamp)
                .shadow(color: Tok.C.ledLamp.opacity(Tok.Sh.ledGlowOpacity), radius: Tok.Sh.ledGlowRadius)
                .frame(width: 8, height: 8)
            Text("UFlow \(update.version) is ready")
                .tokType(Tok.T.tab)
                .foregroundStyle(Tok.C.textPrimary)
            Text(updater.phase == .idle ? "One click: UFlow updates and reopens. Settings and permissions stay."
                                        : updater.phase.label)
                .tokType(Tok.T.caption)
                .foregroundStyle(Tok.C.textSecondary)
            Spacer()
            if case .downloading(let fraction) = updater.phase {
                ProgressView(value: fraction).frame(width: 140).tint(Tok.C.accent)
            } else if updater.phase == .installing {
                ProgressView().controlSize(.small)
            } else {
                TokTextButton(title: "Later", tint: Tok.C.textSecondary, sound: .tabSwitch, action: later)
                TokTextButton(title: "Update now", sound: .tabSwitch, bordered: true) {
                    InAppUpdater.shared.install(update)
                }
            }
        }
        .padding(.horizontal, Tok.S.s16)
        .frame(height: 40)
        .background(Tok.C.panelFace, in: RoundedRectangle(cornerRadius: Tok.R.panel, style: .continuous))
        .emboss(Tok.R.panel)
    }
}
