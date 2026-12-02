import Network
import UserNotifications
import AppKit
import Carbon.HIToolbox
import AVFAudio
import Combine
import UniformTypeIdentifiers

/// Explicit dictation lifecycle states. Transitions are driven exclusively by
/// AppState; every error path funnels back to a stable state.
enum DictationState: Equatable {
    case initializing
    case ready
    case recording
    case transcribing
    case injecting
    case unavailable(String)
    case error(String)
}

/// The application coordinator. Owns every manager and serializes dictation
/// sessions: at most one session task exists at any moment, duplicate triggers
/// are ignored, and every failure path lands in `.ready` or a recoverable
/// `.error`/`.unavailable` — never stuck mid-recording.
///
/// Concurrency model:
/// - UI state lives on `@MainActor`.
/// - Heavy work runs inside one structured session `Task`, which awaits the
///   isolated `SpeechEngine` actor (itself a second serialization layer).
/// - Hotkey callbacks arrive pre-hopped onto the main thread by HotkeyManager.
@MainActor
final class AppState: ObservableObject, StatusInfoProvider {
    /// One coordinator per process. The SwiftUI scenes and the AppKit delegate
    /// both need it, and threading it between them buys nothing.
    static let shared = AppState()

    // MARK: - Owned components

    let permissionManager = PermissionManager()
    let transcripts = TranscriptStore()
    let dictionary = DictionaryStore()
    let settings = AppSettings()
    let suggestions = SuggestionStore()
    /// The on-device clean-up model for this Mac (Settings → Clean-up).
    let cleanup = CleanupController()
    let updates = UpdateChecker()

    private let hotkeyManager = HotkeyManager()
    private let engine = SpeechEngine()
    private let hud = HUDPanelController()
    private let injector = ClipboardInjector()
    private let correctionWatcher = CorrectionWatcher()
    private lazy var pasteLastShortcut = GlobalShortcut(.pasteLast) { [weak self] in
        self?.pasteLastDictation()
    }
    private var pasteLastTask: Task<Void, Never>?
    private lazy var languageShortcut = GlobalShortcut(settings.languageShortcut.combo ?? LanguageShortcut.default.combo!,
                                                       id: 2) { [weak self] in
        self?.switchToNextLanguage()
    }
    private let notice = NoticePanelController()
    /// A dictation younger than this when the language shortcut fires was
    /// started by the shortcut's own keys, and is dropped.
    private static let shortcutDictationWindow: Duration = .seconds(3)
    /// The language shortcut couldn't be registered (another app owns it).
    @Published private(set) var languageShortcutUnavailable = false
    private(set) weak var statusBarController: StatusBarController?

    // MARK: - Published state

    @Published private(set) var state: DictationState = .initializing {
        didSet { refreshStatusIcon() }
    }

    /// Microphone level, 0…1, republished from the audio tap. The meter view
    /// applies its own ballistics on top of this.
    @Published private(set) var level: Double = 0

    /// Seconds since the current recording started; drives the counter.
    @Published private(set) var elapsed: TimeInterval = 0

    /// Name of the backend that produced the last transcript, for the history.
    @Published private(set) var engineName = "Apple (streaming)"

    var isRecording: Bool { state == .recording }
    var isBusy: Bool { state == .transcribing || state == .injecting }
    var isFaulted: Bool {
        if case .error = state { return true }
        if case .unavailable = state { return true }
        return false
    }

    // MARK: - Session bookkeeping

    /// Where a session was started from. It decides what happens to the text:
    /// a session begun by the hotkey types into whatever app you were in, while
    /// one begun from the window would otherwise type into UFlow itself.
    private enum Origin {
        case hotkey
        case window
    }

    private var sessionTask: Task<Void, Never>?
    /// Voice-note transcription in progress; dictation waits until it ends.
    private var fileTask: Task<Void, Never>?
    /// What the Transcriptions tab shows while files are transcribed.
    @Published private(set) var fileJob: FileJob?
    /// The last file that couldn't be transcribed, and why.
    @Published var fileError: String?
    private var releaseWaiter: CheckedContinuation<Void, Never>?
    private var releasePending = false
    private var isShortPress = false
    private var pressStartedAt: ContinuousClock.Instant?
    private var originApp: NSRunningApplication?
    private var origin: Origin = .hotkey
    private var enginePrepared = false
    /// Prepares can overlap (a mode switch during a download), so count them.
    private var preparesInFlight = 0
    private var isPreparingEngine: Bool { preparesInFlight > 0 }
    /// Published so Settings can show the one-time model download as it runs.
    @Published private(set) var engineDetailText = "Preparing speech engine…"
    private var elapsedTimer: Timer?
    private var cancellables: Set<AnyCancellable> = []

    /// Presses shorter than this are treated as accidental taps.
    private static let minimumPressDuration: Duration = .milliseconds(120)
    /// The mic stays on this long after the key is let go: people let go
    /// while still finishing the last word, and its end was being cut off.
    private static let releaseTail: Duration = .milliseconds(300)

    /// Hard cap on one recording. Past it the session stops as if the key was
    /// released and the transcript is still delivered. A backstop for a release
    /// nothing caught (the hotkey poller covers the usual cases), a forgotten
    /// toggle-mode session, or a window RECORD left running.
    private static let maxRecordingDuration: Duration = .seconds(5 * 60)

    // MARK: - Init

    init() {
        hotkeyManager.onTriggerDown = { [weak self] in self?.handleTriggerDown() }
        hotkeyManager.onTriggerUp = { [weak self] in self?.handleTriggerUp() }
        hotkeyManager.onArm = { [weak self] in self?.armMicrophone() }
        hotkeyManager.onDisarm = { [weak self] in self?.disarmMicrophone() }
        hotkeyManager.setTrigger(settings.hotkey)

        // SwiftUI does not observe nested ObservableObjects, so a new
        // transcript or dictionary edit would never redraw the window. Forward
        // their change notifications into this object's own.
        for nested in [transcripts.objectWillChange, dictionary.objectWillChange,
                       settings.objectWillChange, suggestions.objectWillChange,
                       updates.objectWillChange] {
            nested
                .sink { [weak self] in self?.objectWillChange.send() }
                .store(in: &cancellables)
        }

        // Settings that change live components rather than just being read.
        settings.$hotkey
            .dropFirst()
            .sink { [weak self] trigger in self?.hotkeyManager.setTrigger(trigger) }
            .store(in: &cancellables)

        settings.$languageShortcut
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] choice in self?.applyLanguageShortcut(choice) }
            .store(in: &cancellables)

        settings.$keepRecordings
            .removeDuplicates()
            .sink { [weak self] enabled in
                guard let self else { return }
                Task { await self.engine.setKeepRecordings(enabled) }
            }
            .store(in: &cancellables)

        settings.$dropPadding
            .removeDuplicates()
            .sink { [weak self] enabled in
                guard let self else { return }
                Task { await self.engine.setDropPadding(enabled) }
            }
            .store(in: &cancellables)

        settings.$chunkWhileTalking
            .removeDuplicates()
            .sink { [weak self] enabled in
                guard let self else { return }
                Task { await self.engine.setChunkWhileTalking(enabled) }
            }
            .store(in: &cancellables)

        settings.$backend
            .dropFirst()
            .sink { [weak self] preference in
                self?.applyBackend(preference)
            }
            .store(in: &cancellables)

        settings.$language
            .dropFirst()
            .sink { [weak self] language in
                self?.applyLanguage(language)
            }
            .store(in: &cancellables)

        // Clean-up runs only when switched on AND the model is on disk; the
        // engine gets a cleaner or nil, so a dictation never waits on a
        // missing model.
        cleanup.objectWillChange
            .sink { [weak self] in self?.objectWillChange.send() }
            .store(in: &cancellables)
        settings.$cleanupEnabled.combineLatest(cleanup.$active, settings.$polishCleanup)
            .sink { [weak self] enabled, active, polish in
                guard let self else { return }
                let cleaner = enabled ? active.map { TextCleaner(llm: $0, polish: polish) } : nil
                if cleaner == nil { active?.unload() }
                Task { await self.engine.setCleaner(cleaner) }
            }
            .store(in: &cancellables)

        correctionWatcher.onFixes = { [weak self] fixes in
            guard let self, self.settings.learnFromCorrections else { return }
            self.suggestions.record(fixes, ruleset: self.dictionary.ruleset)
        }
        // Switched off mid-watch: stop reading the field right away.
        settings.$learnFromCorrections
            .dropFirst()
            .sink { [weak self] enabled in
                if !enabled { self?.correctionWatcher.cancel() }
            }
            .store(in: &cancellables)

        // Tidy up after an update: its folder in the temporary directory.
        DispatchQueue.global(qos: .utility).async { InAppUpdater.removeLeftovers() }

        settings.$checkForUpdates
            .removeDuplicates()
            .sink { [weak self] enabled in self?.updates.setEnabled(enabled) }
            .store(in: &cancellables)

        // A waiting update puts a dot on the menu bar icon.
        updates.$available
            .removeDuplicates()
            .sink { [weak self] _ in DispatchQueue.main.async { self?.refreshStatusIcon() } }
            .store(in: &cancellables)
    }

    private func refreshStatusIcon() {
        statusBarController?.refreshIcon(isRecording: isRecording, isError: isFaulted,
                                         updateWaiting: updates.available != nil)
    }

    func attachStatusBar(_ controller: StatusBarController) {
        statusBarController = controller
        controller.install(provider: self)
    }

    var hotkeyDescription: String { settings.hotkey.keyCapName }

    /// Whether the key listener is running (it needs Input Monitoring).
    var hotkeyInstalled: Bool { hotkeyManager.isInstalled }

    /// Settings' shortcut recorder: the next combination pressed becomes the
    /// hotkey. Runs through the same key listener, so whatever records works.
    func recordHotkey(_ done: @escaping (HotkeyManager.RecordResult) -> Void) {
        hotkeyManager.startRecording { [weak self] result in
            if case .recorded(let trigger) = result { self?.settings.hotkey = trigger }
            done(result)
        }
    }

    func cancelHotkeyRecording() { hotkeyManager.cancelRecording() }

    // MARK: - Bootstrap

    /// Launch sequence: permissions → speech assets/module/prewarm → hotkey.
    /// Never bombards prompts: each system dialog appears at most once per launch.
    func bootstrap() async {
        state = .initializing
        Log.app.info("Bootstrap started")

        SoundKit.warmUp()
        await engine.setPreference(settings.backend)
        await engine.setLanguage(settings.language)

        permissionManager.refresh()
        _ = await permissionManager.requestMicrophoneIfNeeded()
        _ = await permissionManager.requestListenEventAccessIfNeeded()
        _ = await permissionManager.requestPostEventAccessIfNeeded()
        permissionManager.promptAccessibilityIfNeeded()

        // Hotkey first: a Bangla model can take minutes to download, and the
        // app must answer the key meanwhile ("Downloading… 40%"), not sit on
        // "Starting…".
        attemptHotkeyInstall()
        // Needs no permission, so it works even while Input Monitoring is pending.
        pasteLastShortcut.register()
        applyLanguageShortcut(settings.languageShortcut)

        // Engine preparation only requires the microphone — decoupled from
        // event-tap permissions so speech assets download even while the user
        // is still approving Input Monitoring.
        if permissionManager.state.microphoneGranted {
            await prepareEngineIfPossible()
            if enginePrepared, hotkeyManager.isInstalled, permissionManager.state.allGranted,
               case .unavailable = state {
                state = .ready
            }
        }
        Log.app.info("Bootstrap finished in state \(String(describing: self.state), privacy: .public)")
    }

    private var hotkeyRetryTimer: Timer?

    /// (Re)tries installing the global event tap. Safe to call repeatedly:
    /// a no-op once the tap already exists. Called at bootstrap and, on
    /// failure, on a timer — Input Monitoring granted after a failed
    /// `install()` doesn't retroactively fix that attempt, and nothing else
    /// forces the app to notice the grant, so Fn+Y would otherwise stay dead
    /// until the process is relaunched by hand.
    private func attemptHotkeyInstall() {
        guard !hotkeyManager.isInstalled else {
            hotkeyRetryTimer?.invalidate()
            hotkeyRetryTimer = nil
            return
        }
        switch state {
        case .initializing, .unavailable: break
        case .ready, .recording, .transcribing, .injecting, .error: return
        }

        permissionManager.refresh()
        if hotkeyManager.install() {
            hotkeyRetryTimer?.invalidate()
            hotkeyRetryTimer = nil
            if enginePrepared && permissionManager.state.allGranted {
                state = .ready
            } else if !enginePrepared {
                state = .unavailable(engineDetailText)
            } else {
                let missing = permissionManager.state.missingBlockingNames.joined(separator: ", ")
                state = .unavailable("Grant \(missing) in System Settings, then restart UFlow")
            }
        } else {
            state = .unavailable("Input Monitoring permission required")
            if hotkeyRetryTimer == nil {
                hotkeyRetryTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
                    Task { @MainActor in self?.attemptHotkeyInstall() }
                }
            }
        }
    }

    /// Watches for the network to come back after a model download gave up
    /// offline, then prepares again once — the download resumes by itself.
    private var onlineWatcher: NWPathMonitor?

    private func retryWhenOnline() {
        guard onlineWatcher == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor in
                guard let self, let watcher = self.onlineWatcher else { return }
                watcher.cancel()
                self.onlineWatcher = nil
                // Wi-Fi without real internet (a login page) reports
                // "satisfied" at once: pause so retries don't spin.
                try? await Task.sleep(for: .seconds(30))
                Log.speech.info("Back online — resuming model download")
                await self.prepareEngineIfPossible()
            }
        }
        onlineWatcher = monitor
        monitor.start(queue: DispatchQueue(label: "uflow.online"))
    }

    private func prepareEngineIfPossible() async {
        let requested = settings.language
        preparesInFlight += 1
        defer { preparesInFlight -= 1 }
        let progress = ProgressText()
        do {
            try await engine.prepare(progressHandler: { [weak self] fraction in
                // The download reports thousands of times; hop to the main
                // actor only when the visible text actually changes.
                guard let text = progress.update(fraction) else { return }
                Task { @MainActor in self?.engineDetailText = text }
            })
            // The user picked another mode meanwhile; its prepare owns the state.
            guard settings.language == requested else { return }
            enginePrepared = true
            engineDetailText = "On-device \(settings.language.label) transcription"
            engineName = await engine.activeBackendName
            Log.speech.info("Engine prepared")
        } catch {
            guard settings.language == requested else { return }
            enginePrepared = false
            if case SpeechEngineError.offline = error {
                engineDetailText = error.localizedDescription
                retryWhenOnline()
            } else {
                engineDetailText = "Engine unavailable — \(error.localizedDescription)"
            }
            switch state {
            case .initializing, .unavailable: state = .unavailable(error.localizedDescription)
            default: break
            }
            Log.speech.error("Engine preparation failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Applies a backend change from Settings. The engine drops its prepared
    /// state, so preparation has to be redone before the next session.
    private func applyBackend(_ preference: BackendPreference) {
        enginePrepared = false
        engineDetailText = "Switching model…"
        Task {
            await engine.setPreference(preference)
            await prepareEngineIfPossible()
            if enginePrepared, case .unavailable = state { state = .ready }
        }
    }

    /// Applies a language change from Settings. Same rebuild as a backend change.
    private func applyLanguage(_ language: SpeechLanguage) {
        enginePrepared = false
        engineDetailText = "Switching language…"
        Task {
            await engine.setLanguage(language)
            await prepareEngineIfPossible()
            if enginePrepared, case .unavailable = state { state = .ready }
        }
    }

    // MARK: - Transport (window)

    /// Start from the main window. The text lands in the history rather than
    /// being typed anywhere.
    func startFromWindow() {
        guard sessionTask == nil else { return }
        playStartCue()
        begin(from: .window)
    }

    func stopFromWindow() {
        guard sessionTask != nil else { return }
        playStopCue()
        guard state == .recording else { return }
        isShortPress = false
        signalRelease()
    }

    // MARK: - Trigger handling

    /// Fn went down: start the microphone now, so the words spoken during the
    /// hold check and engine start-up are kept. Only when a recording could
    /// actually begin — never around password fields or without permission.
    ///
    /// Not at the very instant of key-down: a Globe tap (input-source switch,
    /// emoji picker) is usually over within `armDelay`, and opening the mic
    /// for it would flash the privacy dot — and switch AirPods into
    /// low-quality call mode — for a press that never dictates. Speech rarely
    /// starts that soon after the press, so the delay costs nothing audible.
    private func armMicrophone() {
        armGeneration += 1
        let generation = armGeneration
        guard sessionTask == nil, enginePrepared,
              permissionManager.state.allGranted,
              !IsSecureEventInputEnabled() else { return }
        Task { [weak self] in
            try? await Task.sleep(for: Self.armDelay)
            // Released (or disarmed for any other reason) meanwhile: never open the mic.
            guard let self, self.armGeneration == generation, self.sessionTask == nil else { return }
            // The token lets the engine drop this arm if a disarm sent after
            // this point overtakes it on the way to the actor.
            await self.engine.armMicrophone(token: generation)
        }
    }

    /// The record click. The microphone may already be live and hear it, so
    /// the engine is told when, and doesn't mistake it for speech.
    private func playStartCue() {
        let now = ContinuousClock.now
        SoundKit.play(.recordDown)
        Task { await engine.noteCue(at: now) }
    }

    /// The stop click, while the microphone is still live: noted like the
    /// start click so it can't be mistaken for speech either.
    private func playStopCue() {
        let now = ContinuousClock.now
        SoundKit.play(.stopDown)
        Task { await engine.noteCue(at: now) }
    }

    private func disarmMicrophone() {
        armGeneration += 1
        let token = armGeneration
        Task { await engine.disarmMicrophone(token: token) }
    }

    /// See `armMicrophone`. Below `HotkeyManager.holdDelay` (300 ms), so the
    /// mic is live well before the hold is confirmed.
    private static let armDelay: Duration = .milliseconds(120)
    private var armGeneration = 0

    /// When the recording cap last ended a session. In toggle mode the user
    /// may tap to stop a moment after the cap already did; that tap must not
    /// start a new recording into whatever app is in front.
    private var cappedAt: ContinuousClock.Instant?
    /// Set by the cap for the session in progress only.
    private var sessionWasCapped = false
    private static let tapAfterCapGrace: Duration = .seconds(3)

    private func handleTriggerDown() {
        if settings.effectiveHotkeyMode == .toggle, sessionTask == nil,
           let cappedAt, ContinuousClock.now - cappedAt < Self.tapAfterCapGrace {
            Log.hotkey.info("Toggle tap ignored: the recording cap just stopped the session")
            self.cappedAt = nil
            disarmMicrophone()
            return
        }
        // Toggle mode: a second tap while recording stops the session.
        if settings.effectiveHotkeyMode == .toggle, sessionTask != nil {
            if state == .recording {
                Log.hotkey.info("Toggle: second tap — stopping session")
                playStopCue()
                isShortPress = false
                signalRelease()
            } else {
                Log.hotkey.info("Toggle tap ignored: session already finalizing")
            }
            return
        }

        guard sessionTask == nil else {
            Log.hotkey.info("Trigger DOWN ignored: session already running")
            return
        }
        begin(from: .hotkey)
    }

    /// Shared entry point for both the hotkey and the window's RECORD key.
    private func begin(from origin: Origin) {
        // A voice note is being transcribed: the models are busy.
        guard fileTask == nil else {
            Log.hotkey.info("Trigger DOWN ignored: transcribing a file")
            SoundKit.play(.error)
            disarmMicrophone()
            return
        }
        // Secure Event Input: fail completely silent. No recording, no HUD,
        // no keystroke synthesis around password fields.
        if origin == .hotkey, IsSecureEventInputEnabled() {
            Log.hotkey.info("Trigger DOWN ignored: Secure Event Input active")
            disarmMicrophone()
            return
        }

        permissionManager.refresh()
        guard permissionManager.state.allGranted || origin == .window else {
            let missing = permissionManager.state.missingBlockingNames.joined(separator: ", ")
            state = .unavailable("Permission missing: \(missing)")
            Log.hotkey.info("Trigger DOWN ignored: missing permissions (\(missing, privacy: .public))")
            disarmMicrophone()
            return
        }
        guard permissionManager.state.microphoneGranted else {
            state = .unavailable("Microphone access is required")
            SoundKit.play(.error)
            disarmMicrophone()
            return
        }

        self.origin = origin
        originApp = origin == .hotkey ? NSWorkspace.shared.frontmostApplication : nil
        pressStartedAt = ContinuousClock.now
        isShortPress = false
        releasePending = false

        if origin == .hotkey { playStartCue() }
        // Load the clean-up model while the user is still talking.
        if settings.cleanupEnabled { cleanup.warmUp() }

        state = .recording
        startElapsedClock()
        sessionTask = Task { [weak self] in
            await self?.runSession()
        }
    }

    private func handleTriggerUp() {
        guard sessionTask != nil else {
            Log.hotkey.info("Trigger UP ignored: no active session")
            return
        }

        // In toggle mode the UP edge merely completes the starting tap; the
        // session keeps recording until the next tap arrives.
        guard settings.effectiveHotkeyMode == .hold else { return }

        if let started = pressStartedAt,
           ContinuousClock.now - started < Self.minimumPressDuration {
            isShortPress = true
        }

        signalRelease()
    }

    /// Wakes the waiting session task exactly once per press.
    private func signalRelease() {
        if let waiter = releaseWaiter {
            releaseWaiter = nil
            waiter.resume()
        } else {
            // Release arrived before the session began waiting (very fast tap);
            // remember it so the wait resolves immediately later.
            releasePending = true
        }
    }

    // MARK: - Elapsed clock

    private func startElapsedClock() {
        elapsed = 0
        elapsedTimer?.invalidate()
        let started = Date()
        elapsedTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.elapsed = Date().timeIntervalSince(started) }
        }
    }

    private func stopElapsedClock() {
        elapsedTimer?.invalidate()
        elapsedTimer = nil
        level = 0
    }

    // MARK: - Session runner

    private func runSession() async {
        let startedAt = Date()
        defer {
            // No-op when startRecording claimed the capture; otherwise (engine
            // not ready, error before recording) the microphone stops here.
            disarmMicrophone()
            // The grace for a stray toggle tap runs from when the capped
            // session actually finished (transcription can take seconds);
            // any other session ending clears it.
            cappedAt = sessionWasCapped ? .now : nil
            sessionWasCapped = false
            sessionTask = nil
            originApp = nil
            pressStartedAt = nil
            releaseWaiter = nil
            releasePending = false
            stopElapsedClock()
        }

        do {
            // On-demand engine preparation (first press after failed bootstrap,
            // or straight after a model change in Settings).
            if !enginePrepared {
                // Mid-download (a 574 MB model can take minutes): say so and
                // stop, rather than hold the key-press hostage until it lands.
                guard !isPreparingEngine else {
                    state = .unavailable(engineDetailText)
                    SoundKit.play(.error)
                    return
                }
                // Loading a Bangla model takes seconds, downloading one minutes:
                // never inside a key press. Start it and say so.
                if settings.language.usesWhisper {
                    Task {
                        await prepareEngineIfPossible()
                        if enginePrepared, case .unavailable = state { state = .ready }
                    }
                    state = .unavailable("Preparing speech model…")
                    SoundKit.play(.error)
                    return
                }
                Log.hotkey.info("Engine not prepared — attempting quick prepare on demand")
                await prepareEngineIfPossible()
                guard enginePrepared else {
                    state = .unavailable(engineDetailText)
                    SoundKit.play(.error)
                    return
                }
            }

            // Bias the engine with the dictionary before it hears anything.
            // Short list by design — see DictionaryStore.biasTerms.
            await engine.setBiasTerms(dictionary.biasTerms())

            // The floating HUD is for when the user is working in another app.
            // The window has its own meter.
            if origin == .hotkey { hud.showRecording(mode: settings.language.shortLabel) }

            try await engine.startRecording { [weak self] level in
                Task { @MainActor in
                    self?.level = Double(level)
                    if self?.origin == .hotkey { self?.hud.push(level: CGFloat(level)) }
                }
            }

            // The user moved on, so whatever they fixed in the last dictation
            // is final. Only now, with the microphone live: reading another
            // app's field can block the main actor for up to a second, and
            // before the mic started that cost the first words.
            correctionWatcher.finishNow()

            // Backstop: stop as if released once the cap is reached. Cancelled
            // when this scope ends, and a no-op once the session left .recording.
            let recordingCap = Task { [weak self] in
                try? await Task.sleep(for: Self.maxRecordingDuration)
                guard !Task.isCancelled, let self, self.state == .recording else { return }
                Log.hotkey.warning("Recording reached the maximum length — stopping as if released")
                self.sessionWasCapped = true
                self.isShortPress = false
                playStopCue()
                self.signalRelease()
            }
            defer { recordingCap.cancel() }

            // Wait for the stop signal (or resolve instantly if it already came).
            if releasePending {
                releasePending = false
            } else {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    releaseWaiter = continuation
                }
            }

            if isShortPress || Task.isCancelled {
                Log.speech.info("Short press detected — discarding session")
                hud.hide()
                await engine.cancelSession()
                state = .ready
                return
            }

            if origin == .hotkey {
                try? await Task.sleep(for: Self.releaseTail)
                // A language switch can discard the dictation during the tail.
                if isShortPress {
                    Log.speech.info("Session discarded during the release tail")
                    hud.hide()
                    await engine.cancelSession()
                    state = .ready
                    return
                }
            }

            state = .transcribing
            if origin == .hotkey { hud.showTranscribing() }
            // Shaped for the app the text goes into; the window's own
            // recordings (no origin app) are kept as cleaned.
            let style = settings.formatForApp ? AppStyle.forApp(bundleID: originApp?.bundleIdentifier) : .standard
            if style != .standard { Log.app.info("Formatting for app: \(style.rawValue, privacy: .public)") }
            let rawText = await engine.stopRecordingAndCollect(layout: style.allowsLayout)
            hud.hide()

            // Fillers ("um", "uh", "ah") go first, so the dictionary sees the
            // words the user meant; then the dictionary's guaranteed pass.
            let (correctedText, corrections) = CorrectionEngine.apply(
                dictionary.ruleset, to: FillerFilter.apply(to: rawText))

            // Strip control/escape characters (keeping newlines and tabs) so a
            // stray one — from the engine or a dictionary replacement — can
            // never do something clever to whatever the transcript lands in,
            // a terminal emulator most notably.
            let finalText = style.apply(to: String(correctedText.unicodeScalars.filter {
                $0 == "\n" || $0 == "\t" || !CharacterSet.controlCharacters.contains($0)
            }))

            guard !finalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                // Empty dictation: touch nothing, return to ready.
                Log.speech.info("Empty transcript — clipboard untouched")
                state = .ready
                return
            }

            let recordID = UUID()
            let audio = settings.keepRecordings ? await engine.takeLastRecording() : nil
            transcripts.add(
                TranscriptRecord(
                    id: recordID,
                    date: startedAt,
                    engine: engineName,
                    duration: Date().timeIntervalSince(startedAt),
                    text: finalText,
                    corrections: corrections,
                    audioFile: audio.flatMap { Recordings.save($0, id: recordID) },
                    mode: settings.language.rawValue
                )
            )
            if !corrections.isEmpty {
                Log.app.info("Dictionary applied \(corrections.count, privacy: .public) correction(s)")
            }

            if origin == .hotkey, let origin = originApp {
                state = .injecting
                // Fit the text to where the cursor is (mid-sentence: no capital,
                // a space if needed) — only when that app is still in front,
                // and never in a terminal, whose buffer is not a sentence.
                var typed = finalText
                if settings.formatForApp, style != .terminal,
                   NSWorkspace.shared.frontmostApplication?.processIdentifier == origin.processIdentifier {
                    typed = CursorContext.fit(finalText, after: CursorContext.textBeforeCursor())
                }
                let outcome = await injector.inject(text: typed, origin: origin)
                watchForCorrections(after: outcome, of: typed)
            }
            state = .ready
            SoundKit.play(.keyUp)
            Log.app.info("Session completed")

        } catch {
            Log.app.error("Session failed: \(error.localizedDescription, privacy: .public)")
            // The model went missing or unloaded for good: re-prepare next press.
            if case SpeechEngineError.notPrepared = error { enginePrepared = false }
            hud.hide()
            // Best-effort teardown so the mic is never left running.
            await engine.cancelSession()
            hotkeyManager.resetChordState()
            SoundKit.play(.error)
            state = .error(error.localizedDescription)
        }
    }
}

// MARK: - Paste last dictation, learning from corrections

extension AppState {
    /// Pastes the newest transcript again into whatever app is in front — for
    /// when the first paste didn't land (an app ignored the synthetic ⌘V, or
    /// focus moved). Bound to ⌃⌥V and the menu bar item. An error click when
    /// there is nothing to paste, a dictation is running, or a password field
    /// has Secure Event Input on.
    func pasteLastDictation() {
        permissionManager.refresh()
        guard pasteLastTask == nil, sessionTask == nil,
              let text = transcripts.dictations.first?.displayText,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !IsSecureEventInputEnabled(),
              permissionManager.state.postEventGranted else {
            Log.app.info("Paste last dictation: nothing to paste, or not allowed right now")
            SoundKit.play(.error)
            return
        }
        pasteLastTask = Task { [weak self] in
            await Self.waitForModifierRelease()
            guard let self else { return }
            defer { self.pasteLastTask = nil }
            guard let target = NSWorkspace.shared.frontmostApplication else { return }
            let outcome = await self.injector.inject(text: text, origin: target)
            if case .keptOnClipboard = outcome {
                SoundKit.play(.error)
                return
            }
            SoundKit.play(.keyUp)
            self.watchForCorrections(after: outcome, of: text)
        }
    }

    /// The shortcut's ⌃⌥ are usually still down when it fires. A ⌘V landing
    /// meanwhile reads as ⌃⌥⌘V in apps that check the live modifier state,
    /// so wait for them to lift (up to a second). The short first sleep also
    /// lets the status menu close and hand focus back to the app behind it.
    private static func waitForModifierRelease() async {
        try? await Task.sleep(for: .milliseconds(60))
        let held: CGEventFlags = [.maskControl, .maskAlternate, .maskShift, .maskCommand]
        for _ in 0..<50 {
            if CGEventSource.flagsState(.combinedSessionState).intersection(held).isEmpty { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    /// Starts reading the field for hand corrections when the user opted in
    /// and the text went to the app in front. On the origin-PID route the
    /// focused field belongs to a different app, so there is nothing to read.
    private func watchForCorrections(after outcome: InjectionOutcome, of text: String) {
        guard settings.learnFromCorrections, permissionManager.state.accessibilityGranted,
              case .injected = outcome else { return }
        correctionWatcher.begin(dictated: text)
    }

    func acceptSuggestion(_ suggestion: CorrectionSuggestion) {
        dictionary.add(DictionaryEntry(kind: .fix, match: suggestion.heard, replacement: suggestion.written))
        suggestions.remove(suggestion)
    }

    func dismissSuggestion(_ suggestion: CorrectionSuggestion) {
        suggestions.dismiss(suggestion)
    }
}

// MARK: - StatusInfoProvider

extension AppState {
    var availableUpdate: UpdateChecker.Release? { updates.available }

    func transcribeFileRequested() {
        NotificationCenter.default.post(name: .showVoiceNotes, object: nil)
        chooseAudioFiles()
    }

    var statusTitle: String {
        switch state {
        case .initializing: return "Starting…"
        case .ready: return "Dictation Ready"
        case .recording: return "Recording…"
        case .transcribing: return "Transcribing…"
        case .injecting: return "Injecting…"
        case .unavailable(let reason): return "Unavailable — \(reason)"
        case .error(let message): return "Error — \(message)"
        }
    }

    var permissionState: PermissionState {
        permissionManager.state
    }

    var detailLine: String? {
        engineDetailText
    }

    private func applyLanguageShortcut(_ choice: LanguageShortcut) {
        languageShortcutUnavailable = !languageShortcut.change(to: choice.combo)
    }

    /// The language shortcut: the next language in the menu's order, said in
    /// a notice. Not while a dictation is running: it was started in one
    /// language and finishes in it.
    func switchToNextLanguage() {
        if let running = sessionTask {
            // The shortcut shares keys with the dictation hotkey (Windows +
            // Alt, then L): holding them a moment started a dictation before
            // L arrived. A dictation that young was the shortcut, not speech.
            guard origin == .hotkey, state == .recording, let started = pressStartedAt,
                  ContinuousClock.now - started < Self.shortcutDictationWindow else {
                SoundKit.play(.error)
                notice.show("Language: \(settings.language.label)", detail: "Can't switch while dictating")
                return
            }
            Log.app.info("Language shortcut during a just-started dictation — discarding it")
            isShortPress = true
            signalRelease()
            Task { [weak self] in
                await running.value
                self?.switchToNextLanguage()
            }
            return
        }
        let all = SpeechLanguage.allCases
        let next = all[((all.firstIndex(of: settings.language) ?? 0) + 1) % all.count]
        settings.language = next
        SoundKit.play(.tabSwitch)
        notice.show("Language: \(next.label)")
        Log.app.info("Language switched by shortcut to \(next.rawValue, privacy: .public)")
    }

    var languageShortcutCombo: GlobalShortcut.Combo? { settings.languageShortcut.combo }

    func nextLanguageRequested() { switchToNextLanguage() }

    var dictationLanguage: SpeechLanguage {
        get { settings.language }
        // Re-picking the checked mode must not reload the engine.
        set { if newValue != settings.language { settings.language = newValue } }
    }

    func openSettingsRequested() {
        permissionManager.openRelevantSettingsPane()
    }

    var canPasteLastDictation: Bool { !transcripts.dictations.isEmpty }

    func pasteLastDictationRequested() {
        pasteLastDictation()
    }
}

#if DEBUG
extension AppState {
    /// Fills the stores with the content from the design references so a
    /// snapshot shows a populated interface. Debug builds only, and it writes
    /// into whatever UFLOW_STORE_DIR points at.
    func seedSampleData() {
        guard transcripts.records.isEmpty else { return }
        let now = Date()
        let samples: [(String, TimeInterval, String, [AppliedCorrection], TimeInterval)] = [
            ("Apple (streaming)", 0.16,
             "Okay, testing this now by saying the word Claude Code, let's see if it will actually correctly transcribe Claude Code.",
             [AppliedCorrection(heard: "claude-code", written: "Claude Code", count: 2)], 0),
            ("Apple (streaming)", 0.13,
             "Okay, testing this record now is to see if our murmured YouTube GO! is actually working. How is it going to transcribe GO!?",
             [], 60),
            ("Wispr Flow", 1.91,
             "Okay testing this now with Wispr Flow, with Mac Transcribe, with Parakeet. I'm just going to go on another rant. This is gonna be a quicker rant than the last rant but I'm just gonna keep talking so we can really test the speed of all three of these models. See if Wispr Flow is really that much better.",
             [], 4500),
            ("Parakeet", 0.27, "Short one to check the level meter.", [], 4560),
        ]
        for (engine, duration, text, corrections, ago) in samples {
            transcripts.add(
                TranscriptRecord(date: now.addingTimeInterval(-ago), engine: engine,
                                 duration: duration, text: text, corrections: corrections)
            )
        }
        transcripts.add(TranscriptRecord(
            date: now.addingTimeInterval(-300), engine: "Voice note · Banglish", duration: 42.6,
            text: "ami kalke office e jabo, tarpor report ta pathiye dibo. client er shathe kotha hoyeche, porer shoptahe meeting hobe.",
            fileName: "WhatsApp Audio 2026-11-28 at 21.14.opus"))
        for entry in [
            DictionaryEntry(kind: .term, match: "Wispr Flow"),
            DictionaryEntry(kind: .term, match: "Parakeet"),
            DictionaryEntry(kind: .term, match: "Murmur"),
            DictionaryEntry(kind: .fix, match: "Vercell", replacement: "Vercel"),
            DictionaryEntry(kind: .shortcut, match: "my address", replacement: "House 12, Road 5\nDhanmondi, Dhaka 1209"),
        ] where !dictionary.entries.contains(where: { $0.match == entry.match }) {
            dictionary.add(entry)
        }
        if suggestions.suggestions.isEmpty {
            suggestions.record([LearnedFix(heard: "get hub", written: "GitHub"),
                                LearnedFix(heard: "super base", written: "Supabase")],
                               ruleset: dictionary.ruleset)
        }
    }
}
#endif

/// Turns raw download progress into status text, reporting only changes.
private final class ProgressText: @unchecked Sendable {
    private let lock = NSLock()
    private var last = ""

    func update(_ fraction: Double) -> String? {
        let text = fraction < 1 ? "Downloading speech model… \(Int(fraction * 100))%" : "Loading speech model…"
        return lock.withLock {
            guard text != last else { return nil }
            last = text
            return text
        }
    }
}

// MARK: - Update check

/// Asks GitHub once a day whether a newer UFlow release exists, so nobody is
/// left on an old build. One anonymous request for the public "latest
/// release" record: no account, no identifier, nothing about the user or
/// their dictations. Switch it off in Settings → Interface.
@MainActor
final class UpdateChecker: ObservableObject {
    struct Release: Equatable {
        let version: String
        let page: URL
    }

    @Published private(set) var available: Release?
    private var timer: Timer?
    private static let endpoint = URL(string: "https://api.github.com/repos/Wasik-Yousha/UFlow/releases/latest")!
    /// Every few hours, plus after the Mac wakes (a sleeping Mac's timer
    /// fires late), so a release reaches everyone within hours.
    private static let interval: TimeInterval = 4 * 60 * 60
    private var wakeObserver: NSObjectProtocol?

    func setEnabled(_ enabled: Bool) {
        timer?.invalidate()
        timer = nil
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        wakeObserver = nil
        guard enabled else { available = nil; return }
        check()
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            // Give the network a moment to come back after wake.
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) { self?.check() }
        }
        timer = Timer.scheduledTimer(withTimeInterval: Self.interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.check() }
        }
    }

    func check() {
        Task {
            var request = URLRequest(url: Self.endpoint, timeoutInterval: 15)
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.setValue("UFlow", forHTTPHeaderField: "User-Agent")
            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tag = json["tag_name"] as? String,
                  let page = (json["html_url"] as? String).flatMap(URL.init(string:)) else { return }
            let latest = String(tag.drop(while: { $0 == "v" || $0 == "V" }))
            var current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
            #if DEBUG
            // UFLOW_PRETEND_VERSION=1.0: test the update prompts against the real latest release.
            if let pretend = ProcessInfo.processInfo.environment["UFLOW_PRETEND_VERSION"] { current = pretend }
            #endif
            available = Self.isNewer(latest, than: current) ? Release(version: latest, page: page) : nil
            if let available {
                Log.app.info("Update available: \(available.version, privacy: .public)")
                UpdateNotifier.shared.announce(available)
            }
        }
    }

    /// Numeric, part by part ("1.4.2" > "1.4.1", "1.5" > "1.4.9"). A tag that
    /// isn't a version (the models release) is never newer.
    nonisolated static func isNewer(_ candidate: String, than current: String) -> Bool {
        func parts(_ v: String) -> [Int]? {
            let p = v.split(separator: ".").map { Int($0) }
            return p.isEmpty || p.contains(nil) ? nil : p.compactMap { $0 }
        }
        guard let a = parts(candidate), let b = parts(current) else { return false }
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0, y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }
}

// MARK: - Voice notes (audio files)

extension Notification.Name {
    /// Brings the window forward on the Voice Notes tab.
    static let showVoiceNotes = Notification.Name("UFlow.showVoiceNotes")
}

struct FileJob: Equatable {
    let name: String
    let index: Int
    let total: Int
}

extension AppState {
    /// Audio types offered in the file picker and accepted on drop. Ogg/Opus
    /// is what WhatsApp and Telegram save voice notes as.
    static let audioExtensions: Set<String> = [
        "opus", "ogg", "oga", "m4a", "mp3", "wav", "aac", "caf", "aif", "aiff", "flac", "mp4", "3gp", "amr",
    ]

    var isTranscribingFile: Bool { fileTask != nil }

    /// File → Transcribe Audio File…, the Transcriptions tab button, the menu bar.
    func chooseAudioFiles() {
        NSApp.activate()
        let panel = NSOpenPanel()
        panel.title = "Transcribe a voice note"
        panel.prompt = "Transcribe"
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = Self.audioExtensions.compactMap { UTType(filenameExtension: $0) } + [.audio]
        guard panel.runModal() == .OK else { return }
        transcribeFiles(panel.urls)
    }

    /// Transcribes each file in the current language mode and adds it to the
    /// history. Dropped files, Finder's Open With, and the file picker all
    /// land here.
    func transcribeFiles(_ urls: [URL]) {
        let files = urls.filter { Self.audioExtensions.contains($0.pathExtension.lowercased()) }
        guard !files.isEmpty else {
            if !urls.isEmpty { fileError = "UFlow transcribes audio files: voice notes, Voice Memos, .opus, .m4a, .mp3, .wav." }
            return
        }
        guard fileTask == nil, sessionTask == nil else {
            SoundKit.play(.error)
            fileError = "Finish the current dictation first."
            return
        }
        fileError = nil
        if settings.cleanupEnabled { cleanup.warmUp() }
        fileTask = Task { [weak self] in
            guard let self else { return }
            // Opened from Finder at launch: the models may still be loading.
            for _ in 0..<120 where !self.enginePrepared {
                self.fileJob = FileJob(name: files[0].lastPathComponent, index: 1, total: files.count)
                try? await Task.sleep(for: .milliseconds(500))
            }
            for (index, url) in files.enumerated() {
                self.fileJob = FileJob(name: url.lastPathComponent, index: index + 1, total: files.count)
                let started = Date()
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                do {
                    let raw = try await self.engine.transcribe(file: url)
                    let (text, corrections) = CorrectionEngine.apply(self.dictionary.ruleset, to: FillerFilter.apply(to: raw))
                    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        self.fileError = "No speech found in \u{201C}\(url.lastPathComponent)\u{201D}."
                        continue
                    }
                    let seconds = (try? AVAudioFile(forReading: url)).map { Double($0.length) / $0.processingFormat.sampleRate }
                    self.transcripts.add(TranscriptRecord(
                        date: started,
                        engine: "Voice note · \(self.settings.language.shortLabel)",
                        duration: seconds ?? Date().timeIntervalSince(started),
                        text: text,
                        corrections: corrections,
                        fileName: url.lastPathComponent
                    ))
                    SoundKit.play(.keyUp)
                    Log.app.info("Voice note transcribed (\(index + 1, privacy: .public)/\(files.count, privacy: .public))")
                } catch {
                    self.fileError = error.localizedDescription
                    SoundKit.play(.error)
                    Log.app.error("Voice note failed: \(error.localizedDescription, privacy: .public)")
                }
            }
            self.fileJob = nil
            self.fileTask = nil
        }
    }
}
