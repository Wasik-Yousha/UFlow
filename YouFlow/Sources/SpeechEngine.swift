import AVFAudio
import AudioToolbox
import AppKit
import CoreAudio
import CoreMedia
import Foundation
import Speech

/// One-shot rendezvous used by the speech shutdown watchdog. This is an actor
/// rather than a structured task group because a task group cannot leave its
/// scope until *all* children finish. If one child is waiting on a wedged
/// SpeechAnalyzer operation, that rule turns the supposed timeout into another
/// indefinite wait.
private actor CompletionRace {
    private var result: Bool?
    private var waiters: [CheckedContinuation<Bool, Never>] = []

    func resolve(with value: Bool) {
        guard result == nil else { return }
        result = value
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume(returning: value) }
    }

    func value() async -> Bool {
        if let result { return result }
        return await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }
}

// MARK: - Result text extraction

/// Unifies the result types of SpeechTranscriber and DictationTranscriber so a
/// single consumption path can drain either backend's results stream.
@available(macOS 26, *)
protocol TextualSpeechResult: SpeechModuleResult {
    var text: AttributedString { get }
}

@available(macOS 26, *)
extension SpeechTranscriber.Result: TextualSpeechResult {}
@available(macOS 26, *)
extension DictationTranscriber.Result: TextualSpeechResult {}

// MARK: - Accumulator

/// Thread-safe transcript accumulation across the results consumer task and the
/// owning engine actor. Finalized chunks are appended permanently; volatile
/// (still-revisable) tails are tracked separately and never injected.
///
/// Only deterministic whitespace normalization is applied. Apple's native
/// punctuation/capitalization output is preserved verbatim.
final class TranscriptAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var finalizedParts: [String] = []
    private var volatileTail = ""
    private var confidenceSum = 0.0
    private var confidenceWeight = 0
    private var finalizedWords: [AppleWord] = []
    private var finalizedSpans: [AppleSpan] = []

    func append(_ rawText: String, isFinal: Bool, confidence: (sum: Double, weight: Int) = (0, 0),
                words: [AppleWord] = [], spans: [AppleSpan] = []) {
        let text = String(rawText)
        lock.lock()
        defer { lock.unlock() }
        if isFinal {
            finalizedParts.append(text)
            volatileTail = ""
            confidenceSum += confidence.sum
            confidenceWeight += confidence.weight
            finalizedWords += words
            finalizedSpans += spans
        } else {
            volatileTail = text
        }
    }

    /// Character-weighted mean of the finalized results' confidence, nil when
    /// the model reported none.
    func meanConfidence() -> Double? {
        lock.withLock { confidenceWeight > 0 ? confidenceSum / Double(confidenceWeight) : nil }
    }

    /// Finalized words with the model's confidence in each.
    func words() -> [AppleWord] { lock.withLock { finalizedWords } }

    /// Seconds into the recording where Apple heard its words.
    func spans() -> [AppleSpan] { lock.withLock { finalizedSpans } }

    /// Assembled transcript from finalized results only.
    func finalText() -> String {
        lock.lock()
        defer { lock.unlock() }
        return Self.normalize(Self.join(finalizedParts))
    }

    /// Live view (finalized + volatile) — usable for HUD previews; never injected.
    func currentText() -> String {
        lock.lock()
        defer { lock.unlock() }
        return Self.normalize(Self.join(finalizedParts + [volatileTail]))
    }

    /// Joins Apple's result chunks. Most carry their own leading space, but a
    /// chunk that starts after a pause often doesn't, and plain concatenation
    /// typed "something elseSo," and "detect that?Problem". A space goes in
    /// wherever two words meet (letter or digit on both sides, or the end of a
    /// clause before one) — never before punctuation (", " / "'s"), which is
    /// why a blanket separator corrupts boundaries, and never between digits.
    static func join(_ parts: [String]) -> String {
        var out = ""
        for part in parts {
            if let last = out.last, let first = part.first,
               !last.isWhitespace, !first.isWhitespace,
               first.isLetter || first.isNumber {
                // Digits touching digits are one number. A digit after ". , :"
                // is not: Apple splits results at pauses, so "5." + "10 more"
                // is two sentences far more often than "3." + "14" is a number.
                let insideNumber = first.isNumber && last.isNumber
                if !insideNumber, last.isLetter || last.isNumber || ".!?,;:".contains(last) {
                    out += " "
                }
            }
            out += part
        }
        return out
    }

    /// Deterministic cleanup only: trim, collapse runs of whitespace, drop
    /// duplicate blank lines. No vocabulary changes of any kind.
    static func normalize(_ text: String) -> String {
        text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}

/// A stretch of the recording and how many words Apple wrote for it.
struct AppleSpan: Sendable {
    let time: ClosedRange<Double>
    let words: Int
}

/// One word of Apple's transcript and how sure its model was of it.
struct AppleWord: Sendable, Equatable {
    let text: String
    let confidence: Double
}

/// Apple's transcript of one recording.
struct AppleTranscript: Sendable {
    var text = ""
    var confidence: Double?
    var words: [AppleWord] = []
    /// Seconds into the recording that Apple's words cover.
    var spans: [AppleSpan] = []
    /// Apple's words that are real English words (lowercased, bare).
    var realEnglish: Set<String> = []
}

// MARK: - Errors

/// Error taxonomy for the speech pipeline. Every case maps to a stable,
/// user-safe recovery path in AppState (never a crash).
enum SpeechEngineError: LocalizedError {
    case transcriberUnavailable
    case localeUnsupported
    case assetsUnsupported
    case notPrepared
    case sessionAlreadyActive
    case microphoneFormatUnavailable
    case noMicrophone
    /// A model download couldn't reach the internet, even after retrying.
    case offline
    /// macOS 14–15: Apple's recognizer exists but hasn't downloaded its
    /// on-device English model (that happens when Dictation is first used).
    case onDeviceEnglishMissing
    case audioStartFailed(String)
    case analysisFailed(String)
    case speechPermissionDenied
    case unreadableFile(String)
    case fileTooLong(Int)

    var errorDescription: String? {
        switch self {
        case .transcriberUnavailable: return "On-device speech transcription is unavailable."
        case .localeUnsupported: return "This language's transcription is not supported on this device."
        case .assetsUnsupported: return "Required speech assets cannot be installed on this device."
        case .notPrepared: return "Speech engine is not prepared yet."
        case .sessionAlreadyActive: return "A dictation session is already running."
        case .microphoneFormatUnavailable:
            return "The microphone isn't responding. Unplug it and plug it back in, or pick another one in System Settings → Sound → Input."
        case .onDeviceEnglishMissing:
            return "macOS hasn't downloaded its on-device English yet. Turn on Dictation once in System Settings → Keyboard → Dictation, wait a minute for the download, then dictate again."
        case .offline:
            return "No internet connection. The download continues by itself when you're back online."
        case .noMicrophone:
            return "No microphone connected. Mac mini, Mac Studio and Mac Pro have no built-in mic: plug in a USB mic or headset, or connect AirPods, then try again."
        case .audioStartFailed(let detail): return "Could not start audio capture: \(detail)"
        case .analysisFailed(let detail): return "Transcription failed: \(detail)"
        case .unreadableFile(let name):
            return "\u{201C}\(name)\u{201D} isn't an audio file this Mac can read."
        case .fileTooLong(let minutes):
            return "That recording is longer than \(minutes) minutes. Voice notes up to \(minutes) minutes are supported."
        case .speechPermissionDenied:
            return "English dictation on this macOS needs Speech Recognition. Allow UFlow in System Settings → Privacy & Security → Speech Recognition."
        }
    }
}

// MARK: - Backend preference

/// Which on-device model to transcribe with. Exposed in Settings.
enum BackendPreference: String, CaseIterable, Codable, Sendable {
    /// Prefer the streaming transcriber, fall back automatically.
    case automatic
    /// Force the long-form streaming transcriber.
    case streaming
    /// Force the short-form dictation transcriber.
    case dictation

    var label: String {
        switch self {
        case .automatic: "Automatic"
        case .streaming: "Apple streaming transcriber"
        case .dictation: "Apple dictation transcriber"
        }
    }

    var detail: String {
        switch self {
        case .automatic: "Use the streaming transcriber when this Mac supports it."
        case .streaming: "Best for long dictation. Revises text as you speak."
        case .dictation: "Tuned for short phrases. Use if streaming is unavailable."
        }
    }
}

// MARK: - Language

/// What the user speaks. English runs on Apple's streaming model. Apple ships
/// no Bengali model at all (checked: SpeechTranscriber, DictationTranscriber
/// and SFSpeechRecognizer), so the Bangla modes run on on-device Whisper.
/// The "English +" modes also run Apple's English model alongside, which
/// writes any sentence spoken in English; Bangla only writes everything in
/// Bangla script.
enum SpeechLanguage: String, CaseIterable, Codable, Sendable {
    case english
    /// One mode for both: English sentences go to Apple's English model,
    /// anything with Bangla to the Bangla model (Indic-Transcribe-Flex).
    case auto
    case banglish
    case bangla
    case banglaOnly

    var usesWhisper: Bool { self != .english }

    /// Apple's English model listens alongside Whisper and takes the
    /// sentences that were spoken in English.
    var usesEnglishCompanion: Bool { self == .banglish || self == .bangla || self == .auto }

    /// Runs on the Bangla-only model (Flex on macOS 15+), not the code-switch one.
    var usesBanglaModel: Bool { self == .banglaOnly || self == .auto }

    /// Caption on the recording HUD.
    var shortLabel: String {
        switch self {
        case .english: "EN"
        case .auto: "Auto"
        case .banglish: "Banglish"
        case .bangla: "EN+বাংলা"
        case .banglaOnly: "বাংলা"
        }
    }

    var label: String {
        switch self {
        case .english: "English"
        case .auto: "Automatic (English + Bangla)"
        case .banglish: "English + Banglish"
        case .bangla: "English + Bangla"
        case .banglaOnly: "Bangla"
        }
    }

    var detail: String {
        switch self {
        case .english: "Apple's streaming model. Fastest; English only."
        case .auto: "Speak English, Bangla or both — no switching. English is typed in English and Bangla in Bangla script, even in the same sentence (\"Just tell me কোনটা ভালো কাজ করবে\"). An English word said unclearly inside Bangla may come out in Bangla letters (\"মিটিং\"). Uses Indic-Transcribe-Flex, the most accurate Bangla model we measured: one-time 1.1 GB download (macOS 15 and later)."
        case .banglish: "English words stay English and Bangla is typed as Banglish, even in the same sentence (\"My name is Yusha mane amar nam iusha\"). One-time 539 MB download; text appears a moment after you let go."
        case .bangla: "English words stay English and Bangla is typed in Bangla script, even in the same sentence (\"My name is Yusha মানে আমার নাম ইউশা\"). One-time 539 MB download; text appears a moment after you let go."
        case .banglaOnly: "Everything is typed in Bangla script, English words included (\"মিটিং\"). Uses Indic-Transcribe-Flex, the most accurate Bangla model we measured: one-time 1.1 GB download (macOS 15 and later; 640 MB Whisper model on macOS 14). Text appears a moment after you let go."
        }
    }
}

// MARK: - Engine

/// Owns Apple's modern on-device speech stack and the microphone capture graph.
///
/// Lifecycle design (latency-critical AND crash-safe):
/// - Launch time: resolve the chosen language's locale once, install required speech
///   assets, and PREWARM model loading with a THROWAWAY module/analyzer pair
///   that is explicitly released afterwards.
/// - Per press-to-talk session: construct a FRESH transcription module plus a
///   fresh lightweight `SpeechAnalyzer`. Framework modules are single-use —
///   binding one live module to a second analyzer traps at runtime — while the
///   expensive underlying models stay resident thanks to
///   `Options(modelRetention: .processLifetime)`, so fresh modules cost
///   nothing measurable and hotkey latency stays instant.
/// - The engine is an actor, structurally preventing overlapping sessions.
actor SpeechEngine {
    /// Freshly-built module set for one session.
    @available(macOS 26, *)
    private enum Backend {
        case transcriber(SpeechTranscriber)
        case dictation(DictationTranscriber)

        var modules: [any SpeechModule] {
            switch self {
            case .transcriber(let t): return [t]
            case .dictation(let d): return [d]
            }
        }
    }

    /// Live per-session state.
    private struct ActiveSession {
        let recognizer: any AppleRecognizer
        let capture: MicCapture
        let accumulator: TranscriptAccumulator
        let startedAt: ContinuousClock.Instant
        let yielded: YieldCounter
        /// Bangla modes: the same mic audio at 16 kHz for Whisper.
        let collector: SampleCollector?
        /// The mode at key-down; a switch mid-recording applies to the next one.
        let language: SpeechLanguage
        /// Long Bangla dictations: Whisper already working on earlier pauses.
        let chunker: WhisperChunker?
        /// English mode with "Keep recordings" on: the audio at 16 kHz mono.
        let archive: SampleCollector?
    }

    // Preparation results (launch time).
    private var resolvedLocale: Locale?
    private var prefersDictationFallback = false
    private(set) var preparedFormat: AVAudioFormat?
    /// macOS 14–15 only: Apple's older recognizer, held to on-device use.
    private var legacyRecognizer: SFSpeechRecognizer?

    /// Debug builds: `UFLOW_LEGACY_SPEECH=1` runs the macOS 14–15 path on a
    /// newer Mac, so it can be tested without an old one.
    #if DEBUG
    static let forceLegacySpeech = ProcessInfo.processInfo.environment["UFLOW_LEGACY_SPEECH"] != nil
    #else
    static let forceLegacySpeech = false
    #endif

    private var activeSession: ActiveSession?

    /// English + Banglish: record while held, transcribe once on release.
    private struct WhisperSession {
        let capture: MicCapture
        let collector: SampleCollector
        let language: SpeechLanguage
        let chunker: WhisperChunker?
    }

    /// Bangla modes: transcribe what was said before each pause while the
    /// user keeps talking (Settings → Language). On by default.
    private var chunkWhileTalking = true

    func setChunkWhileTalking(_ enabled: Bool) { chunkWhileTalking = enabled }

    /// "Keep recordings to improve accuracy" (off by default): the last
    /// dictation's audio, 16 kHz mono, for AppState to save beside its text.
    private var keepRecordings = false
    private var lastRecording: [Float]?

    func setKeepRecordings(_ enabled: Bool) { keepRecordings = enabled; if !enabled { lastRecording = nil } }

    /// The audio of the dictation just collected, once.
    func takeLastRecording() -> [Float]? {
        defer { lastRecording = nil }
        return lastRecording
    }

    private func makeChunker(for collector: SampleCollector, mode: SpeechLanguage) -> WhisperChunker? {
        chunkWhileTalking ? WhisperChunker(engine: whisperEngine(for: mode), collector: collector) : nil
    }

    /// The microphone, started at key-down before the hold is confirmed, so
    /// the first words are not lost. A hold takes it over; a tap discards it.
    private var armed: MicCapture?

    /// Starts capture ahead of a likely session (Fn went down). Idempotent.
    /// ponytail: a capture nobody claims is stopped after `armTimeout`, so a
    /// lost key-up can never leave the microphone on.
    func armMicrophone(token: Int) {
        // A disarm for this press (or a later one) already arrived: the arm
        // lost the race to the actor and must not open the mic.
        guard token > disarmedThrough else { return }
        guard armed == nil, activeSession == nil, whisperSession == nil else { return }
        // A Bluetooth headset's mic is not opened speculatively: opening it
        // switches AirPods & co. from music quality to call quality, which
        // must not happen for a press that might be a tap. Those dictations
        // start the mic at hold confirmation, as before.
        if Self.defaultInputIsBluetooth() {
            Log.speech.info("Bluetooth input — no pre-roll")
            return
        }
        do {
            let capture = try MicCapture()
            armed = capture
            Task { [weak self] in
                try? await Task.sleep(for: Self.armTimeout)
                await self?.disarm(ifStill: capture)
            }
        } catch {
            Log.speech.error("Pre-roll capture failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// The press was a tap, or the session never started: drop the audio.
    /// `token`: arms carrying a token up to this one are void from now on.
    func disarmMicrophone(token: Int = 0) {
        disarmedThrough = max(disarmedThrough, token)
        armed?.stop()
        armed = nil
    }
    private var disarmedThrough = 0

    private func disarm(ifStill capture: MicCapture) {
        guard armed === capture else { return }
        Log.speech.info("Pre-roll capture unclaimed — stopping microphone")
        disarmMicrophone()
    }

    private static let armTimeout: Duration = .seconds(5)

    /// Whether the microphone UFlow records from is a Bluetooth one.
    static func defaultInputIsBluetooth() -> Bool {
        AudioInput.selected()?.isBluetooth ?? false
    }

    /// The armed capture if there is one, else a fresh one.
    private func takeCapture() throws -> MicCapture {
        if let capture = armed {
            armed = nil
            // Armed for this press moments ago (~0.2–0.4 s): use it. Older
            // means it was armed for something else; its buffered audio
            // predates this recording, so start clean.
            if ContinuousClock.now - capture.startedAt < Self.freshArm { return capture }
            capture.stop()
        }
        return try MicCapture()
    }
    private static let freshArm: Duration = .milliseconds(1500)
    private let banglaWhisper = WhisperEngine(model: .bangla)
    private let banglishWhisper = WhisperEngine(model: .banglish)
    /// The Whisper model for the current mode.
    private var whisper: any BanglaRecognizer { whisperEngine(for: language) }

    /// Bangla mode's model on macOS 15+: Indic-Transcribe-Flex (see FlexEngine
    /// for why). Nil before macOS 15, where Bangla mode runs on Whisper.
    /// Debug builds: UFLOW_WHISPER_BANGLA=1 keeps Whisper, for comparisons.
    private lazy var flex: (any BanglaRecognizer)? = {
        #if DEBUG
        if ProcessInfo.processInfo.environment["UFLOW_WHISPER_BANGLA"] != nil { return nil }
        #endif
        if #available(macOS 15, *) { return FlexEngine() }
        return nil
    }()
    /// Flex could not be installed or loaded this launch: Whisper stands in.
    private var flexFailed = false
    /// Bangla only: the Bangla model (best pure Bangla). Both "English +"
    /// modes: the code-switch model, the only one that keeps English words in
    /// English letters mid-sentence.
    private func whisperEngine(for language: SpeechLanguage) -> any BanglaRecognizer {
        guard language.usesBanglaModel else { return banglishWhisper }
        if let flex, !flexFailed { return flex }
        return banglaWhisper
    }
    private var whisperSession: WhisperSession?

    /// Words the analyzer should lean toward. Kept deliberately short by the
    /// caller: a long contextual list makes these models drift and invent text
    /// on quiet audio. Biasing is a nudge — the dictionary's correction pass is
    /// what actually guarantees the spelling.
    private var biasTerms: [String] = []

    /// Which transcription backend the user asked for.
    private var preference: BackendPreference = .automatic

    /// Which language model and bias the user asked for.
    private var language: SpeechLanguage = .english

    var isPrepared: Bool { language.usesWhisper ? whisper.isReady : resolvedLocale != nil }
    var isSessionActive: Bool { activeSession != nil || whisperSession != nil }

    // MARK: - Configuration

    /// Replaces the contextual bias list. Takes effect on the next session.
    func setBiasTerms(_ terms: [String]) {
        biasTerms = terms
        Log.speech.info("Bias list set (\(terms.count, privacy: .public) terms)")
    }

    /// Chooses the backend. Changing it discards preparation so the next
    /// session rebuilds against the newly requested model.
    func setPreference(_ newValue: BackendPreference) {
        guard newValue != preference else { return }
        preference = newValue
        resolvedLocale = nil
        preparedFormat = nil
        Log.speech.info("Backend preference set to \(newValue.rawValue, privacy: .public)")
    }

    /// Chooses the language. Same rebuild rule as the backend.
    func setLanguage(_ newValue: SpeechLanguage) {
        guard newValue != language else { return }
        // ~600 MB back now rather than in 5 min — unless the new mode runs
        // the same model (English + Bangla ↔ English + Banglish).
        if !isSessionActive, language.usesWhisper,
           !newValue.usesWhisper || whisperEngine(for: newValue) !== whisper {
            whisper.unload()
        }
        language = newValue
        resolvedLocale = nil
        preparedFormat = nil
        Log.speech.info("Language set to \(newValue.rawValue, privacy: .public)")
    }

    /// The backend actually in use, for display.
    var activeBackendName: String {
        if language.usesWhisper {
            let engine = whisper
            guard engine.isReady else { return "Not ready" }
            return engine is WhisperEngine ? "Whisper (on-device)" : "Indic-Transcribe-Flex (on-device)"
        }
        guard resolvedLocale != nil else { return "Not ready" }
        if legacyRecognizer != nil { return "Apple (on-device)" }
        return prefersDictationFallback ? "Dictation" : "Apple (streaming)"
    }

    // MARK: - Preparation (launch time)

    /// Resolves the locale, ensures assets, and prewarms the model stack using
    /// disposable objects. Intended to run once at application startup.
    ///
    /// - Parameter progressHandler: receives asset download progress (0…1).
    func prepare(progressHandler: (@Sendable (Double) -> Void)? = nil) async throws {
        if language.usesWhisper {
            let requested = language
            var engine = whisper
            do {
                try await engine.prepare(progress: progressHandler)
            } catch where engine === flex && !flexFailed {
                // A failed download or load must not leave Bangla mode dead.
                Log.speech.error("Bangla model unavailable (\(error.localizedDescription, privacy: .public)) — using Whisper")
                flexFailed = true
                engine = banglaWhisper
                try await engine.prepare(progress: progressHandler)
            }
            // The user switched modes while this downloaded or loaded: that
            // model may not be needed now, and the newer prepare owns the rest.
            guard language == requested else {
                if !language.usesWhisper || whisper !== engine { engine.unload() }
                return
            }
            // Apple's English model listens alongside Whisper and writes the
            // utterances that turn out to be pure English. Optional: without
            // it, Whisper handles everything.
            guard language.usesEnglishCompanion else { return }
            // Routing between the two is tuned on SpeechAnalyzer's word
            // confidence; before macOS 26 Whisper writes everything.
            guard #available(macOS 26, *), !Self.forceLegacySpeech else {
                Log.speech.notice("English companion needs macOS 26 — Whisper writes everything")
                return
            }
            do {
                try await prepareApple(progressHandler: nil)
            } catch {
                Log.speech.notice("English companion unavailable: \(error.localizedDescription, privacy: .public)")
            }
            return
        }
        try await prepareApple(progressHandler: progressHandler)
    }

    private func prepareApple(progressHandler: (@Sendable (Double) -> Void)?) async throws {
        guard resolvedLocale == nil else { return }
        guard #available(macOS 26, *), !Self.forceLegacySpeech else {
            try await prepareLegacyApple()
            return
        }

        let requestedLocale = Locale(identifier: "en-US")
        let useFallback: Bool
        let locale: Locale

        if preference != .dictation,
           SpeechTranscriber.isAvailable,
           let resolved = await SpeechTranscriber.supportedLocale(equivalentTo: requestedLocale) {
            useFallback = false
            locale = resolved
        } else {
            Log.speech.notice("SpeechTranscriber unavailable — falling back to DictationTranscriber")
            guard let resolved = await DictationTranscriber.supportedLocale(equivalentTo: requestedLocale) else {
                throw SpeechEngineError.localeUnsupported
            }
            useFallback = true
            locale = resolved
        }

        // Ensure assets with a throwaway module, then discard it.
        let probeModule: any SpeechModule = useFallback
            ? DictationTranscriber(locale: locale, preset: .progressiveShortDictation)
            : Self.makeTranscriber(locale)
        try await ensureAssets(for: [probeModule], progressHandler: progressHandler)

        // Prewarm model loading with a throwaway backend + analyzer, then
        // release both so no live module carries a lingering analyzer claim.
        let prewarmBackend: Backend = useFallback
            ? .dictation(DictationTranscriber(locale: locale, preset: .progressiveShortDictation))
            : .transcriber(Self.makeTranscriber(locale))
        let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: prewarmBackend.modules)
        let prewarmAnalyzer = SpeechAnalyzer(
            modules: prewarmBackend.modules,
            options: .init(priority: .userInitiated, modelRetention: .processLifetime)
        )
        try await prewarmAnalyzer.prepareToAnalyze(in: format)
        await prewarmAnalyzer.cancelAndFinishNow()

        resolvedLocale = locale
        prefersDictationFallback = useFallback
        preparedFormat = format
        Log.speech.info("SpeechAnalyzer prewarmed and released (format=\(format?.description ?? "nil", privacy: .public))")
    }

    /// macOS 14–15: SFSpeechRecognizer, only if it can run on this Mac. It is
    /// never allowed to send audio to Apple's servers — UFlow's promise is
    /// that the voice stays on the machine — so no on-device model means no
    /// English, not a quiet upload.
    private func prepareLegacyApple() async throws {
        let status = await withCheckedContinuation { (done: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
            SFSpeechRecognizer.requestAuthorization { done.resume(returning: $0) }
        }
        guard status == .authorized else { throw SpeechEngineError.speechPermissionDenied }
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US")) else {
            throw SpeechEngineError.localeUnsupported
        }
        // Exists but can't run locally yet: say how to get the model rather
        // than a dead-end "not supported". Checked again on the next dictation.
        guard recognizer.supportsOnDeviceRecognition else { throw SpeechEngineError.onDeviceEnglishMissing }
        legacyRecognizer = recognizer
        resolvedLocale = recognizer.locale
        Log.speech.info("Using SFSpeechRecognizer on-device (pre-macOS 26)")
    }

    @available(macOS 26, *)
    private func ensureAssets(
        for modules: [any SpeechModule],
        progressHandler: (@Sendable (Double) -> Void)?
    ) async throws {
        let status = await AssetInventory.status(forModules: modules)
        guard status != .unsupported else { throw SpeechEngineError.assetsUnsupported }
        guard status != .installed else {
            Log.speech.info("Speech assets already installed")
            return
        }

        Log.speech.info("Speech assets status=\(String(describing: status), privacy: .public) — ensuring installation")
        if let request = try await AssetInventory.assetInstallationRequest(supporting: modules) {
            let observer = request.progress.observe(\.fractionCompleted, options: [.initial]) { progress, _ in
                progressHandler?(progress.fractionCompleted)
            }
            defer { observer.invalidate() }
            try await request.downloadAndInstall()
            Log.speech.info("Speech asset installation completed")
        }
    }

    /// The streaming preset plus per-word confidence, which the Bangla modes
    /// use to tell an English utterance from a Bangla one.
    @available(macOS 26, *)
    private static func makeTranscriber(_ locale: Locale) -> SpeechTranscriber {
        let preset = SpeechTranscriber.Preset.progressiveTranscription
        return SpeechTranscriber(locale: locale,
                                 transcriptionOptions: preset.transcriptionOptions,
                                 reportingOptions: preset.reportingOptions,
                                 attributeOptions: preset.attributeOptions.union([.transcriptionConfidence, .audioTimeRange]))
    }

    /// Builds a fresh module set for a new session. Cheap: the underlying
    /// models remain resident via process-lifetime retention.
    @available(macOS 26, *)
    private func makeBackend() throws -> Backend {
        guard let locale = resolvedLocale else { throw SpeechEngineError.notPrepared }
        if prefersDictationFallback {
            return .dictation(DictationTranscriber(locale: locale, preset: .progressiveShortDictation))
        }
        return .transcriber(Self.makeTranscriber(locale))
    }

    // MARK: - Session control

    /// Begins a recording session: starts the results consumer, spins up a
    /// fresh SpeechAnalyzer over an AsyncStream of mic buffers, and opens the
    /// AVAudioEngine input tap.
    /// - Parameter onLevel: receives a normalized microphone level (0…1) per
    ///   audio buffer, for the HUD waveform. Called on the realtime audio
    ///   thread — the handler must hop to its own actor and stay cheap.
    func startRecording(onLevel: (@Sendable (Float) -> Void)? = nil) async throws {
        guard activeSession == nil, whisperSession == nil else { throw SpeechEngineError.sessionAlreadyActive }
        var collector: SampleCollector?
        if language.usesWhisper {
            guard whisper.isReady else { throw SpeechEngineError.notPrepared }
            whisper.preload()
            guard language.usesEnglishCompanion, resolvedLocale != nil else {
                try startWhisperRecording(onLevel: onLevel)
                return
            }
            collector = SampleCollector()
        }
        // Clicks noted for an earlier attempt that never recorded are stale.
        cues.removeAll { ContinuousClock.now - $0 > .seconds(2) }
        // The microphone first (usually already running since key-down):
        // everything below takes time, and speech that arrives meanwhile
        // waits in the capture instead of being lost.
        let capture = try takeCapture()
        var started = false
        defer { if !started { capture.stop() } }
        let hardwareFormat = capture.format

        let accumulator = TranscriptAccumulator()
        let recognizer: any AppleRecognizer
        if #available(macOS 26, *), !Self.forceLegacySpeech {
            recognizer = try await startAnalyzer(hardwareFormat: hardwareFormat, accumulator: accumulator)
        } else {
            guard let legacy = legacyRecognizer, legacy.isAvailable else { throw SpeechEngineError.notPrepared }
            recognizer = LegacyRecognizer(recognizer: legacy, bias: biasTerms, accumulator: accumulator)
        }

        // Bangla modes: Whisper hears the same buffers, at its own 16 kHz mono.
        // English mode keeps that copy only when recordings are kept.
        lastRecording = nil
        let archive: SampleCollector? = keepRecordings && collector == nil ? SampleCollector() : nil
        let monoSink = collector ?? archive
        let whisperFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: WhisperEngine.sampleRate,
                                          channels: 1, interleaved: false)!
        let whisperConverter = monoSink != nil && whisperFormat != hardwareFormat
            ? AVAudioConverter(from: hardwareFormat, to: whisperFormat) : nil

        // Lightweight realtime tap: convert the buffer and yield it onward.
        let counter = YieldCounter()
        // Audio captured before this point is replayed first, in order.
        capture.attach { buffer in
            onLevel?(Self.normalizedLevel(of: buffer))
            if let monoSink, let mono = Self.converted(buffer, with: whisperConverter, to: whisperFormat),
               let channel = mono.floatChannelData?[0] {
                monoSink.append(UnsafeBufferPointer(start: channel, count: Int(mono.frameLength)))
            }
            if recognizer.append(buffer) { counter.count += 1 }
        }
        started = true

        activeSession = ActiveSession(
            recognizer: recognizer,
            capture: capture,
            accumulator: accumulator,
            startedAt: ContinuousClock.now,
            yielded: counter,
            collector: collector,
            language: language,
            chunker: collector.flatMap { makeChunker(for: $0, mode: language) },
            archive: archive
        )
        Log.speech.info("Recording started")
    }

    /// macOS 26: a fresh SpeechAnalyzer over an AsyncStream of mic buffers,
    /// its results already being drained.
    @available(macOS 26, *)
    private func startAnalyzer(hardwareFormat: AVAudioFormat,
                               accumulator: TranscriptAccumulator) async throws -> ModernRecognizer {
        let backend = try makeBackend()
        let modules = backend.modules

        // Target format requested by the analyzer; convert when necessary.
        let targetFormat = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: modules,
            considering: hardwareFormat
        ) ?? hardwareFormat
        let converter: AVAudioConverter? =
            targetFormat != hardwareFormat ? AVAudioConverter(from: hardwareFormat, to: targetFormat) : nil

        // Audio flows into the analyzer through this stream. Unbounded buffering
        // keeps realtime capture safe: short dictations hold trivial memory.
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .unbounded)

        // Start draining results BEFORE any audio is produced — the results
        // sequence only emits while it is actively iterated.
        let consumerTask = Task { [weak self] in
            guard let self else { return }
            switch backend {
            case .transcriber(let t):
                await self.drain(t.results, into: accumulator)
            case .dictation(let d):
                await self.drain(d.results, into: accumulator)
            }
        }

        let analyzer = SpeechAnalyzer(
            modules: modules,
            options: .init(priority: .userInitiated, modelRetention: .processLifetime)
        )
        // Contextual biasing. This is the only thing the dictionary changes
        // about recognition itself; everything else it does happens afterwards.
        if !biasTerms.isEmpty {
            let context = AnalysisContext()
            context.contextualStrings[.general] = biasTerms
            do {
                try await analyzer.setContext(context)
            } catch {
                // A rejected bias list must never cost the user a recording.
                Log.speech.error("Contextual bias rejected: \(error.localizedDescription, privacy: .public)")
            }
        }

        do {
            try await analyzer.start(inputSequence: stream)
        } catch {
            continuation.finish()
            consumerTask.cancel()
            throw SpeechEngineError.analysisFailed(error.localizedDescription)
        }
        return ModernRecognizer(analyzer: analyzer, input: continuation, consumer: consumerTask,
                                converter: converter, format: targetFormat)
    }

    /// Stops capture, finalizes analyzer input, waits for the stabilized final
    /// transcript, and tears the session down. Returns the final text (possibly
    /// empty — callers decide what to do with that).
    /// `layout`: whether clean-up may add lists and paragraphs (`AppStyle`).
    func stopRecordingAndCollect(layout: Bool = true) async -> String {
        let mode = whisperSession?.language ?? activeSession?.language ?? language
        return await finish(await collectScript(), mode: mode, layout: layout)
    }

    /// The transcript in the script it was spoken in (Bangla stays Bangla
    /// script); romanizing for Banglish happens in `finish`, after clean-up.
    private func collectScript() async -> String {
        if let session = whisperSession { return await stopWhisperRecording(session) }
        guard let session = activeSession else { return "" }
        guard let collector = session.collector else {
            let text = await finishApple(session).text
            if let archive = session.archive { lastRecording = archive.drain() }
            return text
        }

        // Bangla modes: Whisper starts on the recording while Apple finalizes.
        // Apple is done first; when it is sure the speech was English its text
        // goes out without waiting for Whisper.
        session.capture.stop()
        let samples = collector.drain()
        if keepRecordings { lastRecording = samples }
        let mode = session.language
        let cue = cueRanges(in: session.capture)
        cues = []
        let chunker = session.chunker
        let whisperTask = Task { await self.transcribeWhisper(samples, chunker: chunker, mode: mode, ignoring: cue) }
        return await pick(english: await finishApple(session), whisper: whisperTask, samples: samples, mode: mode)
    }

    /// Apple's text when it is sure the speech was English, else Whisper's.
    private func pick(english apple: AppleTranscript, whisper: Task<String, Never>, samples: [Float],
                      mode: SpeechLanguage) async -> String {
        var english = apple
        english.realEnglish = await Self.realEnglishWords(apple.words)
        #if DEBUG
        if ProcessInfo.processInfo.environment["UFLOW_TRACE"] != nil {
            let words = english.words.map { "\($0.text)@\(String(format: "%.2f", $0.confidence))" }.joined(separator: " ")
            let unheard = Self.unheardSpeechSeconds(samples, spans: english.spans)
            FileHandle.standardError.write(Data("WORDS\tmean=\(english.confidence.map { String(format: "%.3f", $0) } ?? "-")\tunheard=\(String(format: "%.2f", unheard))\t\(words)\n".utf8))
        }
        #endif
        // Automatic mode: the Bangla model writes English speech in Bangla
        // script too, so "Whisper heard Bangla" can't tell the languages
        // apart. Apple's own certainty does: on English clips its mean word
        // confidence was 0.76–0.97 with ≥ 82% of words confident; on Bangla
        // and mixed clips 0.19–0.39 and ≤ 33%, or with speech it wrote no
        // word for.
        if mode == .auto {
            let unheard = Self.unheardSpeechSeconds(samples, spans: english.spans)
            if Self.autoIsEnglish(english, unheard: unheard) {
                whisper.cancel()
                Log.speech.info("Auto: English (Apple sure, unheard \(unheard, privacy: .public) s)")
                return english.text
            }
            if let confidence = english.confidence, confidence >= Self.shortEnglishConfidence,
               await Self.isShortEnglish(english.text) {
                whisper.cancel()
                Log.speech.info("Auto: short English reply")
                return english.text
            }
            let heard = await whisper.value
            // Short replies ("Got it" at 0.61) are where Apple's confidence
            // says least. The Bangla model writes English speech as English
            // sounds in Bangla script ("গ্যারেট"); read back in Latin letters,
            // that sounds like Apple's words when the speech was English.
            if english.words.count <= 4, (english.confidence ?? 0) >= 0.45,
               await Self.allRealEnglish(english.text),
               EnglishSpelling.similarity(EnglishSpelling.key(BanglaRomanizer.apply(to: heard)),
                                          EnglishSpelling.key(english.text)) >= 0.5 {
                Log.speech.info("Auto: short English (sounds like the Bangla model's text)")
                return english.text
            }
            // Each stretch from the model that heard it: English where Apple
            // was sure and it sounds like what the Bangla model wrote.
            let merged = await Self.autoMerge(heard: heard, english: english)
            Log.speech.info("Auto: \(merged.englishWords, privacy: .public) of \(merged.totalWords, privacy: .public) words English (Apple confidence \(english.confidence ?? -1, privacy: .public))")
            #if DEBUG
            if ProcessInfo.processInfo.environment["UFLOW_TRACE"] != nil {
                FileHandle.standardError.write(Data("TRACE\tapple=\(english.text)\tconf=\(english.confidence.map { String(format: "%.3f", $0) } ?? "-")\twhisper=\(heard)\tout=\(merged.text)\n".utf8))
            }
            #endif
            return merged.text
        }
        if let confidence = english.confidence, confidence >= Self.englishConfidence, !english.text.isEmpty {
            // Apple is sure — about the words it understood. Bangla inside an
            // English sentence it silently drops ("I will send the report
            // কালকে সকালে okay" → "I will send the report. Okay.") or turns
            // into English ("ভাই" → "Bye", "কেমন আছো" → "Camo nacho"), and
            // the remaining English words keep its confidence high. So Whisper
            // gets a short wait to say whether it heard Bangla too; if it did,
            // the sentence is mixed and goes the mixed route (Whisper's words,
            // Apple's English spellings).
            // Only when there are signs of it, so pure English stays instant:
            // speech Apple wrote no word for (dropped Bangla), or a doubtful
            // word before the last (Bangla turned into English; the last word
            // of a sentence is often doubtful anyway).
            let doubtful = english.words.dropLast().contains { $0.confidence < Self.doubtfulWord }
                || Self.unheardSpeechSeconds(samples, spans: english.spans) >= Self.unheardSpeech
            if doubtful, let heard = await Self.value(of: whisper, within: Self.mixedCheckWait),
               Self.banglaWordCount(heard) >= 2 {
                Log.speech.info("Apple sure (\(confidence, privacy: .public)) but Whisper heard Bangla too — mixed sentence")
                return route(heard: heard, english: english, mode: mode)
            }
            // Stop a decode that ran over, or the next dictation queues
            // behind it (measured: a Bangla clip after three English ones
            // waited 12.7 s instead of ~1.4 s).
            whisper.cancel()
            Log.speech.info("Routed to Apple (confidence \(confidence, privacy: .public))")
            return english.text
        }
        // Short replies ("no", "cool", "got it") get less confidence from
        // Apple than sentences, and the Bangla model turns them into Bangla
        // ("no" → "nao"). A lower bar is safe only when every word Apple
        // heard is a real English word and none of them is a common Bangla
        // word that also spells as English ("bolo", "ki").
        if let confidence = english.confidence, confidence >= Self.shortEnglishConfidence,
           await Self.isShortEnglish(english.text) {
            whisper.cancel()
            Log.speech.info("Routed to Apple: short English reply (confidence \(confidence, privacy: .public))")
            return english.text
        }
        Log.speech.info("Routed to Whisper (Apple confidence \(english.confidence ?? -1, privacy: .public), \(english.words.count, privacy: .public) words)")
        return route(heard: await whisper.value, english: english, mode: mode)
    }

    /// Automatic mode's English test (see `pick`).
    static func autoIsEnglish(_ e: AppleTranscript, unheard: Double) -> Bool {
        guard let mean = e.confidence, !e.text.isEmpty, !e.words.isEmpty else { return false }
        let sure = Double(e.words.filter { $0.confidence >= 0.5 }.count) / Double(e.words.count)
        return mean >= 0.70 && sure >= 0.75 && unheard < unheardSpeech
    }

    /// A word Apple is less sure of than this, before the sentence's last
    /// word, suggests it is English Apple made up for Bangla ("Bye" for ভাই
    /// 0.64, "Camo" for কেমন 0.67). Pure English mid-sentence words: ≥ 0.69.
    private static let doubtfulWord = 0.70

    /// This much speech with no Apple word over it means Apple dropped
    /// something it couldn't understand — usually Bangla.
    private static let unheardSpeech = 0.35

    /// Seconds of clearly spoken audio (16 kHz samples) that no Apple word
    /// covers. Words are given a little slack on both sides, since Apple's
    /// timings are tight and speech trails off.
    static func unheardSpeechSeconds(_ samples: [Float], spans: [AppleSpan],
                                     rate: Double = WhisperEngine.sampleRate) -> Double {
        guard !spans.isEmpty, !samples.isEmpty else { return 0 }
        let window = Int(rate * 0.02)
        let slack = 0.2
        let covered = spans.map { ($0.time.lowerBound - slack)...($0.time.upperBound + slack) }
        // A span far longer than its words take to say hides speech Apple
        // skipped: "report. Okay." stretched over "কালকে সকালে" in between.
        let stretched = spans.reduce(0.0) { total, span in
            let length = span.time.upperBound - span.time.lowerBound
            return total + max(0, length - (Self.secondsPerWord * Double(max(span.words, 1)) + 0.3))
        }
        var unheard = 0
        for start in stride(from: 0, to: samples.count, by: window) {
            let chunk = samples[start..<min(start + window, samples.count)]
            let rms = (chunk.reduce(0) { $0 + $1 * $1 } / Float(chunk.count)).squareRoot()
            guard rms >= speechRMS else { continue }
            let t = (Double(start) + Double(window) / 2) / rate
            if !covered.contains(where: { $0.contains(t) }) { unheard += 1 }
        }
        return Double(unheard * window) / rate + stretched
    }

    /// Generous time for one spoken English word (typical: 0.25–0.4 s).
    private static let secondsPerWord = 0.6

    /// Louder than this is speech rather than room noise (about -40 dBFS).
    private static let speechRMS: Float = 0.01

    /// How long an English-confident dictation waits for Whisper's opinion.
    /// Whisper takes ~0.4–0.9 s on a sentence (M4 Pro); slower Macs that run
    /// over simply get Apple's text, as before.
    private static let mixedCheckWait: Duration = .milliseconds(2500)

    /// Words in Bangla script. Two or more means Whisper really heard Bangla;
    /// a single one can be an English word it spelled phonetically.
    static func banglaWordCount(_ text: String) -> Int {
        text.split(whereSeparator: \.isWhitespace).filter { word in
            word.unicodeScalars.contains { (0x0980...0x09FF).contains($0.value) }
        }.count
    }

    /// The task's value, or nil if it isn't done within `limit`.
    static func value(of task: Task<String, Never>, within limit: Duration) async -> String? {
        await withTaskGroup(of: String?.self) { group in
            group.addTask { await task.value }
            group.addTask { try? await Task.sleep(for: limit); return nil }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    /// The bar for 1–3 word replies that are all real English words.
    /// Measured on 116 short clips (5 English voices incl. two Indian
    /// English, 16 Bangla words): English that went astray 0.735–0.814
    /// ("no", "wait", "cool"); Bangla read as real English words at most
    /// 0.644 (নাও → "Now."; না → "No." 0.606). ponytail: synthetic voices —
    /// recalibrate on real recordings if short Bangla replies turn English.
    private static let shortEnglishConfidence = 0.70

    /// Common Bangla words that macOS's English dictionary also accepts.
    private static let banglaLookalikes: Set<String> = [
        "bolo", "cholo", "ji", "jee", "g", "ki", "key", "he", "na", "nah", "ha", "haa", "hum", "hmm",
        "to", "tho", "je", "jao", "khao", "dao", "nao", "aro", "shono", "dekho", "keno", "acha",
    ]

    /// Automatic mode's merge (`AutoMerge`), on the main thread for the
    /// system spell checker, which spells back English words Apple missed.
    @MainActor
    static func autoMerge(heard: String, english: AppleTranscript) -> AutoMerge.Result {
        guard !heard.isEmpty else { return AutoMerge.Result(text: heard, englishWords: 0, totalWords: 0) }
        let checker = NSSpellChecker.shared
        return AutoMerge.apply(heard: heard, apple: english.words, realEnglish: english.realEnglish) { word in
            guard word.count >= 3, word.unicodeScalars.allSatisfy(\.isASCII),
                  let guess = checker.guesses(forWordRange: NSRange(location: 0, length: (word as NSString).length),
                                              in: word, language: "en", inSpellDocumentWithTag: 0)?.first,
                  EnglishSpelling.similarity(EnglishSpelling.key(word), EnglishSpelling.key(guess)) >= 0.6
            else { return nil }
            return guess
        }
    }

    /// Apple's words that the system dictionary knows as English, minus
    /// common Bangla words that also spell as English.
    @MainActor
    static func realEnglishWords(_ words: [AppleWord]) -> Set<String> {
        let checker = NSSpellChecker.shared
        return Set(words.compactMap { word -> String? in
            let bare = word.text.trimmingCharacters(in: .punctuationCharacters).lowercased()
            guard bare.count >= 2, !banglaLookalikes.contains(bare),
                  bare.unicodeScalars.allSatisfy({ $0.isASCII && CharacterSet.letters.contains($0) }),
                  checker.checkSpelling(of: bare, startingAt: 0, language: "en", wrap: false,
                                        inSpellDocumentWithTag: 0, wordCount: nil).location == NSNotFound
            else { return nil }
            return bare
        })
    }

    /// 1–3 words, every one a real English word and none a Bangla lookalike.
    @MainActor
    /// Every word a real English word and none a Bangla look-alike ("bolo").
    static func allRealEnglish(_ text: String) -> Bool {
        let words = text.split(whereSeparator: \.isWhitespace)
            .map { $0.trimmingCharacters(in: .punctuationCharacters).lowercased() }
            .filter { !$0.isEmpty }
        guard !words.isEmpty else { return false }
        let checker = NSSpellChecker.shared
        return words.allSatisfy { word in
            !banglaLookalikes.contains(word) && word.unicodeScalars.allSatisfy { $0.isASCII }
                && checker.checkSpelling(of: word, startingAt: 0, language: "en", wrap: false,
                                         inSpellDocumentWithTag: 0, wordCount: nil).location == NSNotFound
        }
    }

    static func isShortEnglish(_ text: String) -> Bool {
        let words = text.split(whereSeparator: \.isWhitespace)
            .map { $0.trimmingCharacters(in: .punctuationCharacters).lowercased() }
            .filter { !$0.isEmpty }
        guard (1...3).contains(words.count) else { return false }
        let checker = NSSpellChecker.shared
        return words.allSatisfy { word in
            !banglaLookalikes.contains(word)
                && word.unicodeScalars.allSatisfy { $0.isASCII }
                && checker.checkSpelling(of: word, startingAt: 0, language: "en", wrap: false,
                                         inSpellDocumentWithTag: 0, wordCount: nil).location == NSNotFound
        }
    }

    /// Apple's mean word confidence that marks an utterance as English.
    /// Measured on 320 clips: English 0.915–0.990, Bangla 0.025–0.534,
    /// code-mixed 0.000–0.745. ponytail: calibration knob — the English set
    /// was synthetic speech; lower toward 0.78 if accented English lands in
    /// the Bangla model.
    private static let englishConfidence = 0.82

    /// Whisper's transcript, unless it holds no Bangla script at all: then
    /// the speech was English and Apple spells English far better (4.8% vs
    /// 31% WER on our English set). In a mixed sentence the English words
    /// take Apple's spelling one by one (`EnglishSpelling`).
    private func route(heard: String, english: AppleTranscript, mode: SpeechLanguage) -> String {
        let out = routeChoice(heard: heard, english: english, mode: mode)
        #if DEBUG
        if ProcessInfo.processInfo.environment["UFLOW_TRACE"] != nil {
            FileHandle.standardError.write(Data("TRACE\tapple=\(english.text)\tconf=\(english.confidence.map { String(format: "%.3f", $0) } ?? "-")\twhisper=\(heard)\tout=\(out)\n".utf8))
        }
        #endif
        return out
    }

    private func routeChoice(heard: String, english: AppleTranscript, mode: SpeechLanguage) -> String {
        // Automatic mode merges in `pick` (`autoMerge`); this is only a fallback.
        if mode == .auto {
            return heard.isEmpty ? heard
                : AutoMerge.apply(heard: heard, apple: english.words, realEnglish: english.realEnglish).text
        }
        let hasBangla = heard.unicodeScalars.contains { (0x0980...0x09FF).contains($0.value) }
        if !hasBangla, !english.text.isEmpty { return english.text }
        return EnglishSpelling.apply(to: heard, apple: english.words, realEnglish: english.realEnglish)
    }

    /// Optional on-device clean-up (`TextCleaner`), set from Settings.
    private var cleaner: TextCleaner?

    func setCleaner(_ cleaner: TextCleaner?) { self.cleaner = cleaner }

    /// Last steps on the spoken-script transcript: fillers out, then the
    /// clean-up model (which works best on Bangla script, before
    /// romanization, and never sees Banglish), then Banglish romanization.
    /// Spoken padding ("আচ্ছা শোনো, তোমাকে একটা কথা বলি…") goes before clean-up
    /// (Settings → Clean-up). On by default.
    private var dropPadding = true

    func setDropPadding(_ enabled: Bool) { dropPadding = enabled }

    private func finish(_ script: String, mode: SpeechLanguage, layout: Bool = true,
                        budget: Duration? = nil) async -> String {
        var text = script
        if dropPadding, !text.isEmpty { text = PaddingFilter.apply(to: FillerFilter.apply(to: text)) }
        if let cleaner, !text.isEmpty {
            text = await cleaner.clean(FillerFilter.apply(to: text), layout: layout, budget: budget)
        }
        text = PunctuationTidy.apply(to: text)
        return mode == .banglish ? BanglaRomanizer.apply(to: text) : text
    }

    /// Stops Apple's analyzer and collects its final transcript and confidence.
    private func finishApple(_ session: ActiveSession) async -> AppleTranscript {

        // Finalization of a long recording legitimately takes longer than a
        // short one, so scale the safety budget with the session duration
        // (floor 6 s for quick taps, cap 120 s for marathon sessions).
        let elapsed = ContinuousClock.now - session.startedAt
        let finalizeBudget = min(max(.seconds(6), elapsed * 2), .seconds(120))
        let drainBudget = min(max(.seconds(6), elapsed), .seconds(60))

        // 1) Stop microphone capture immediately.
        session.capture.stop()

        // 2) Tell the recognizer no more audio is coming.
        session.recognizer.endAudio()
        Log.speech.info("Audio buffers delivered to analyzer: \(session.yielded.count, privacy: .public)")

        // A release that lands before the microphone's first buffer (a quick
        // tap, or a slow engine start on an older Mac) leaves the analyzer with
        // an input stream that closed empty. In that state it never ends its
        // results sequence, so finalizing would only park the HUD on
        // TRANSCRIBING until the drain watchdog fires. There is nothing to
        // transcribe anyway.
        guard session.yielded.count > 0 else {
            await cancelSession()
            return AppleTranscript()
        }

        // 3–4) Finalize and collect the last results, each step behind a
        //      watchdog so a wedged framework can never hang the app.
        await session.recognizer.finish(finalizeWithin: finalizeBudget, drainWithin: drainBudget)

        let text = session.accumulator.finalText()
        activeSession = nil
        Log.speech.info("Recording stopped; transcript collected (\(text.isEmpty ? "empty" : "non-empty", privacy: .public))")
        return AppleTranscript(text: text, confidence: session.accumulator.meanConfidence(),
                               words: session.accumulator.words(), spans: session.accumulator.spans())
    }

    /// Cancels the active session without producing a transcript. Used for
    /// accidental taps and unrecoverable errors.
    func cancelSession() async {
        if let session = whisperSession {
            session.capture.stop()
            session.chunker?.cancel()
            whisperSession = nil
            Log.speech.info("Session cancelled")
            return
        }
        guard let session = activeSession else { return }
        session.capture.stop()
        session.chunker?.cancel()
        await session.recognizer.cancel()
        activeSession = nil
        Log.speech.info("Session cancelled")
    }

    // MARK: - Whisper session

    private func startWhisperRecording(onLevel: (@Sendable (Float) -> Void)?) throws {
        cues.removeAll { ContinuousClock.now - $0 > .seconds(2) }
        let capture = try takeCapture()
        let hardwareFormat = capture.format
        guard let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: WhisperEngine.sampleRate,
                                               channels: 1, interleaved: false)
        else { capture.stop(); throw SpeechEngineError.microphoneFormatUnavailable }
        let converter = targetFormat != hardwareFormat ? AVAudioConverter(from: hardwareFormat, to: targetFormat) : nil

        let collector = SampleCollector()
        capture.attach { buffer in
            onLevel?(Self.normalizedLevel(of: buffer))
            guard let output = Self.converted(buffer, with: converter, to: targetFormat),
                  let channel = output.floatChannelData?[0] else { return }
            collector.append(UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
        }
        whisperSession = WhisperSession(capture: capture, collector: collector, language: language,
                                        chunker: makeChunker(for: collector, mode: language))
        Log.speech.info("Recording started")
    }

    /// A 20 ms slice quieter than this RMS is room noise — and near-silence
    /// is exactly where Whisper invents text ("Thank you."). About -55 dBFS.
    /// ponytail: calibration knob — lower it if a quiet mic gets skipped.
    private static let silenceRMS: Float = 0.0018

    /// Less audible sound than this is not speech — about the old gate's
    /// sensitivity (any 20 ms slice above room noise, three of them), so
    /// even a quick "হ্যাঁ" (0.16 s) passes.
    static let minimumAudibleSeconds = 0.06

    /// How long after a click is played its sound can be in the recording:
    /// the 80–120 ms cue plus output latency.
    static let cueWindow = 0.25

    /// Seconds of the clip that are louder than room noise, in 20 ms slices,
    /// not counting `ignoring` (sample indices of the start click).
    ///
    /// Since the microphone starts at key-down, the start click (`SoundKit`
    /// .recordDown) is recorded, and on its own Whisper turned it into
    /// "taropore amader shows er shows er…" — so pressing Fn and saying
    /// nothing typed garbage. Duration alone can't tell them apart (click
    /// 0.12 s, a quick "হ্যাঁ" 0.16 s), but the app knows when it played the
    /// click, so that stretch simply doesn't count as speech. The audio
    /// itself is untouched: words said over the click still reach the model.
    static func audibleSeconds(_ samples: [Float], ignoring: [Range<Int>] = [],
                               sampleRate: Double = WhisperEngine.sampleRate) -> Double {
        let window = max(1, Int(sampleRate * 0.02))
        let loud = stride(from: 0, to: samples.count, by: window).filter { start in
            let range = start..<min(start + window, samples.count)
            if ignoring.contains(where: { $0.overlaps(range) }) { return false }
            let chunk = samples[range]
            return (chunk.reduce(0) { $0 + $1 * $1 } / Float(chunk.count)).squareRoot() >= silenceRMS
        }.count
        return Double(loud * window) / sampleRate
    }

    /// Where the app's own clicks fall in a recording made by `capture`.
    private func cueRanges(in capture: MicCapture) -> [Range<Int>] {
        let rate = WhisperEngine.sampleRate
        return cues.compactMap { cue in
            let d = cue - capture.startedAt
            let offset = Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
            let lower = max(0, Int((offset - 0.02) * rate))
            let upper = Int((offset + Self.cueWindow) * rate)
            guard upper > lower else { return nil }
            Log.speech.info("Click at \(String(format: "%.2f", offset), privacy: .public) s into the recording; not counted as speech")
            return lower..<upper
        }
    }

    /// When the app played its record/stop clicks for the current session.
    private var cues: [ContinuousClock.Instant] = []

    /// AppState plays the clicks; the silence gate needs to know when.
    func noteCue(at instant: ContinuousClock.Instant) { cues.append(instant) }

    private func stopWhisperRecording(_ session: WhisperSession) async -> String {
        session.capture.stop()
        whisperSession = nil
        let cue = cueRanges(in: session.capture)
        cues = []
        let samples = session.collector.drain()
        if keepRecordings { lastRecording = samples }
        let heard = await transcribeWhisper(samples, chunker: session.chunker,
                                            mode: session.language, ignoring: cue)
        return route(heard: heard, english: AppleTranscript(), mode: session.language)
    }

    /// The chunked path: the pieces Whisper already wrote while the user
    /// talked, plus the stretch after the last cut. No cut made (a short
    /// dictation, or no pause yet) → exactly the one-shot path.
    private func transcribeWhisper(_ samples: [Float], chunker: WhisperChunker?, mode: SpeechLanguage,
                                   ignoring cue: [Range<Int>]) async -> String {
        guard let chunker else { return await transcribeWhisper(samples, mode: mode, ignoring: cue) }
        return await withTaskCancellationHandler {
            let (parts, committed) = await chunker.finish()
            guard committed > 0, committed < samples.count else {
                return await transcribeWhisper(samples, mode: mode, ignoring: cue)
            }
            Log.speech.info("Whisper wrote \(parts.count, privacy: .public) piece(s) while recording; decoding the last \(samples.count - committed, privacy: .public) samples")
            let shifted = cue.compactMap { range -> Range<Int>? in
                let lower = range.lowerBound - committed, upper = range.upperBound - committed
                return upper > 0 ? max(0, lower)..<upper : nil
            }
            let last = await transcribeWhisper(Array(samples[committed...]), mode: mode, ignoring: shifted)
            return (parts + [last]).filter { !$0.isEmpty }.joined(separator: " ")
        } onCancel: {
            chunker.cancel()
        }
    }

    /// Whisper's raw transcript of one recording, or "" for silence.
    private func transcribeWhisper(_ samples: [Float], mode: SpeechLanguage, ignoring cue: [Range<Int>] = []) async -> String {
        Log.speech.info("Audio samples delivered to Whisper: \(samples.count, privacy: .public)")
        guard samples.count >= Int(WhisperEngine.sampleRate * 0.3),
              Self.audibleSeconds(samples, ignoring: cue) >= Self.minimumAudibleSeconds else {
            Log.speech.info("Too short or silent — nothing to transcribe")
            return ""
        }
        // These fine-tunes were trained on short clips: past ~30 s in one
        // decode they lose the thread and loop ("ঠাক্র ঠাক্র ঠাক করার…"),
        // dropping the rest. Longer audio goes in pieces cut at pauses.
        let engine = whisperEngine(for: mode)
        var parts: [String] = []
        var policy = WhisperChunker.policy
        if policy.max == WhisperChunker.maxPiece { policy.max = engine.maxPieceSeconds }
        for piece in WhisperChunker.pieces(of: samples, policy: policy) {
            if Task.isCancelled { return "" }
            let slice = Array(samples[piece])
            guard Self.audibleSeconds(slice) >= 0.3 else { continue }
            let text = await engine.transcribe(slice)
            if !text.isEmpty { parts.append(text) }
        }
        let heard = parts.joined(separator: " ")
        Log.speech.info("Whisper transcript collected (\(heard.isEmpty ? "empty" : "non-empty", privacy: .public))")
        return heard
    }

    // MARK: - Internals

    /// RMS of a mic buffer mapped onto a perceptual 0…1 scale for the waveform.
    ///
    /// `floorDB` is the calibration knob: speech RMS varies widely across
    /// machines and mic gain settings. Raise it toward -40 if the waveform sits
    /// too tall on a hot mic, lower it toward -60 if a quiet mic looks flat.
    private static func normalizedLevel(of buffer: AVAudioPCMBuffer, floorDB: Float = -50) -> Float {
        guard let channels = buffer.floatChannelData, buffer.frameLength > 0 else { return 0 }
        let samples = channels[0]
        let count = Int(buffer.frameLength)
        var sumOfSquares: Float = 0
        for index in 0..<count {
            let sample = samples[index]
            sumOfSquares += sample * sample
        }
        let rms = (sumOfSquares / Float(count)).squareRoot()
        let decibels = 20 * log10(max(rms, 1e-7))
        return min(max((decibels - floorDB) / -floorDB, 0), 1)
    }

    /// Drives one results sequence into the accumulator until the stream ends.
    @available(macOS 26, *)
    private func drain<S: AsyncSequence>(
        _ sequence: S,
        into accumulator: TranscriptAccumulator
    ) async where S.Element: TextualSpeechResult {
        do {
            for try await result in sequence {
                var confidence = (sum: 0.0, weight: 0)
                var words: [AppleWord] = []
                var spans: [AppleSpan] = []
                for run in result.text.runs {
                    if let range = run.audioTimeRange, range.start.isNumeric, range.end.isNumeric,
                       range.end.seconds >= range.start.seconds {
                        let count = String(result.text[run.range].characters).split(whereSeparator: \.isWhitespace).count
                        spans.append(AppleSpan(time: range.start.seconds...range.end.seconds, words: count))
                    }
                    guard let value = run.transcriptionConfidence else { continue }
                    let text = String(result.text[run.range].characters)
                    let letters = text.filter { !$0.isWhitespace }.count
                    confidence.sum += value * Double(letters)
                    confidence.weight += letters
                    words += text.split(whereSeparator: \.isWhitespace).map { AppleWord(text: String($0), confidence: value) }
                }
                accumulator.append(String(result.text.characters), isFinal: result.isFinal,
                                   confidence: confidence, words: words,
                                   spans: spans)
            }
        } catch is CancellationError {
            // Expected on cancellation paths.
        } catch {
            Log.speech.error("Results stream terminated: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Awaits a task with a deadline. Returns true when the task finished in
    /// time, false on timeout (the task stays runnable; caller decides whether
    /// to cancel it).
    fileprivate static func awaitCompletion<F: Error>(
        of task: Task<Void, F>,
        within duration: Duration
    ) async -> Bool {
        let race = CompletionRace()

        // These are deliberately unstructured observers. A structured task
        // group waits for every child on scope exit, including a child blocked
        // on `task.result`, so its timeout branch can never actually return
        // while the speech framework is wedged.
        let completionObserver = Task {
            _ = await task.result
            await race.resolve(with: true)
        }
        let timeoutObserver = Task {
            do {
                try await Task.sleep(for: duration)
            } catch {
                return
            }
            await race.resolve(with: false)
        }

        let completed = await race.value()
        completionObserver.cancel()
        timeoutObserver.cancel()
        return completed
    }
}

// MARK: - Audio tap helpers

/// The microphones CoreAudio can see, and the one UFlow records from: the
/// one picked in Settings when it is connected, otherwise the system default.
enum AudioInput {
    struct Device: Identifiable, Hashable, Sendable {
        let id: AudioDeviceID
        /// Stable across reboots and reconnections; what Settings saves.
        let uid: String
        let name: String
        let isBluetooth: Bool
    }

    /// UserDefaults key for the chosen device's UID; absent = system default.
    /// Read straight from UserDefaults (thread-safe) because the capture is
    /// started off the main actor.
    static let preferenceKey = "audio.inputDevice"

    static var preferredUID: String? { UserDefaults.standard.string(forKey: preferenceKey) }

    /// Every device that can record, in CoreAudio's order.
    static func all() -> [Device] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(0)
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr
        else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr
        else { return [] }
        return ids.compactMap(device)
    }

    /// The system's default input, if it can record.
    static func systemDefault() -> Device? {
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id) == noErr,
              id != kAudioObjectUnknown else { return nil }
        return device(id)
    }

    /// The microphone picked in Settings, when it is connected.
    static func chosen() -> Device? {
        guard let uid = preferredUID else { return nil }
        return all().first { $0.uid == uid }
    }

    /// What a recording uses: the chosen mic, or the system default when none
    /// is chosen or the chosen one is unplugged. Nil: no microphone at all.
    static func selected() -> Device? { chosen() ?? systemDefault() }

    /// The selected input's name, or nil when the Mac has no microphone at all
    /// (a Mac mini, Mac Studio or Mac Pro with nothing plugged in).
    static func current() -> String? { selected()?.name }

    /// Points an engine's input node at the chosen mic. Without a choice (or
    /// with it unplugged) the node keeps following the system default.
    static func applyChoice(to input: AVAudioInputNode) {
        guard let device = chosen(), device.id != systemDefault()?.id, let unit = input.audioUnit else { return }
        var id = device.id
        let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                          &id, UInt32(MemoryLayout<AudioDeviceID>.size))
        if status != noErr {
            Log.speech.error("Could not switch to \(device.name, privacy: .public) (\(status, privacy: .public)); using the system default")
        }
    }

    /// A device's details, or nil when it has no input streams.
    private static func device(_ id: AudioDeviceID) -> Device? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams,
                                                 mScope: kAudioObjectPropertyScopeInput,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(0)
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return nil }
        let name = string(id, kAudioObjectPropertyName) ?? "Microphone"
        let uid = string(id, kAudioDevicePropertyDeviceUID) ?? "\(id)"
        var transport = UInt32(0)
        size = UInt32(MemoryLayout<UInt32>.size)
        address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType,
                                             mScope: kAudioObjectPropertyScopeGlobal,
                                             mElement: kAudioObjectPropertyElementMain)
        _ = AudioObjectGetPropertyData(id, &address, 0, nil, &size, &transport)
        let bluetooth = transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
        return Device(id: id, uid: uid, name: name, isBluetooth: bluetooth)
    }

    private static func string(_ id: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }
}

/// The input device list for Settings, kept current as microphones are
/// plugged in, unplugged or the system default changes.
@MainActor
final class InputDeviceList: ObservableObject {
    /// One list for the whole app: its CoreAudio listeners live as long as it.
    static let shared = InputDeviceList()

    @Published private(set) var devices: [AudioInput.Device] = AudioInput.all()
    @Published private(set) var systemDefault: AudioInput.Device? = AudioInput.systemDefault()

    private let selectors = [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultInputDevice]
    private var listener: AudioObjectPropertyListenerBlock?

    private init() {
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor in self?.refresh() }
        }
        self.listener = listener
        for selector in selectors {
            var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                     mElement: kAudioObjectPropertyElementMain)
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, listener)
        }
    }

    func refresh() {
        devices = AudioInput.all()
        systemDefault = AudioInput.systemDefault()
    }
}

/// The microphone for one recording, startable before the recording exists.
///
/// Holding Fn alone waits `HotkeyManager.holdDelay` (300 ms) to tell a hold
/// from a tap, and building the analyzer takes ~130 ms more. Starting the mic
/// only after both lost the first word or two of every dictation ("use
/// subagents" arrived as "pull agents"). So capture starts at key-down and
/// buffers until a session `attach`es, which replays the buffered audio in
/// order before going live — no gap, no reordering, because both happen under
/// one lock that the tap thread also takes.
///
/// The microphone can also change mid-recording (AirPods connect, a USB mic
/// is unplugged). macOS then stops the engine and every later word is lost
/// silently. The capture restarts on the new device and converts its audio
/// back to `format`, so the session's converters never see the change.
final class MicCapture: @unchecked Sendable {
    /// The format every delivered buffer has, for the capture's whole life.
    let format: AVAudioFormat
    /// When the microphone went live; sample 0 of the recording.
    private(set) var startedAt = ContinuousClock.now
    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private var pending: [AVAudioPCMBuffer] = []
    private var pendingFrames: AVAudioFrameCount = 0
    private var sink: ((AVAudioPCMBuffer) -> Void)?
    private var stopped = false
    private var deviceObserver: NSObjectProtocol?
    /// Serialises everything that touches `engine`: a device-change restart
    /// (notification thread) and `stop()` (the speech actor) must never run
    /// at once, or a restart could start the engine again after stop and
    /// leave the microphone on. Separate from `lock`, which the tap thread
    /// takes for every buffer.
    private let engineLock = NSLock()

    /// Audio kept while waiting for a session. Far more than the ~0.5 s a
    /// hold needs; only bounds memory if a session is slow to claim it.
    private static let maxPendingSeconds = 4.0

    init() throws {
        // A Mac mini, Mac Studio or Mac Pro has no built-in mic. With nothing
        // plugged in the engine's input reports a 0 Hz format, which used to
        // surface as the cryptic "input format is unavailable".
        guard AudioInput.current() != nil else { throw SpeechEngineError.noMicrophone }
        let input = engine.inputNode
        AudioInput.applyChoice(to: input)
        format = input.inputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw AudioInput.current() == nil ? SpeechEngineError.noMicrophone
                                              : SpeechEngineError.microphoneFormatUnavailable
        }
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            self?.receive(buffer)
        }
        do {
            engine.prepare()
            try engine.start()
            startedAt = .now
        } catch {
            input.removeTap(onBus: 0)
            throw SpeechEngineError.audioStartFailed(error.localizedDescription)
        }
        deviceObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in self?.restartOnNewDevice() }
    }

    /// The input device changed under a running capture: listen to the new one.
    private func restartOnNewDevice() {
        engineLock.lock()
        defer { engineLock.unlock() }
        lock.lock()
        let done = stopped
        lock.unlock()
        guard !done else { return }   // checked under engineLock: stop() can't interleave

        let input = engine.inputNode
        input.removeTap(onBus: 0)
        AudioInput.applyChoice(to: input)
        let device = input.inputFormat(forBus: 0)
        guard device.sampleRate > 0, device.channelCount > 0 else {
            Log.speech.error("Input device changed to one with no usable format; capture stopped")
            return
        }
        let target = format
        let bridge = device == target ? nil : AVAudioConverter(from: device, to: target)
        input.installTap(onBus: 0, bufferSize: 1024, format: device) { [weak self] buffer, _ in
            guard let self, let same = SpeechEngine.converted(buffer, with: bridge, to: target) else { return }
            self.receive(same)
        }
        do {
            engine.prepare()
            try engine.start()
            Log.speech.info("Input device changed mid-capture (\(device.sampleRate, privacy: .public) Hz); capture continued")
        } catch {
            input.removeTap(onBus: 0)
            Log.speech.error("Input device changed; restart failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func receive(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        defer { lock.unlock() }
        guard !stopped else { return }
        if let sink {
            sink(buffer)
            return
        }
        // The tap may reuse its buffer; keep a copy.
        guard let copy = buffer.copy() as? AVAudioPCMBuffer else { return }
        pending.append(copy)
        pendingFrames += copy.frameLength
        let limit = AVAudioFrameCount(Self.maxPendingSeconds * format.sampleRate)
        while pendingFrames > limit, !pending.isEmpty {
            pendingFrames -= pending.removeFirst().frameLength
        }
    }

    /// Replays everything captured so far into `sink`, then streams live audio to it.
    func attach(_ sink: @escaping (AVAudioPCMBuffer) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        pending.forEach(sink)
        pending.removeAll()
        pendingFrames = 0
        self.sink = sink
    }

    /// Stops the microphone. Safe to call more than once.
    func stop() {
        lock.lock()
        let first = !stopped
        stopped = true
        sink = nil
        pending.removeAll()
        lock.unlock()
        guard first else { return }
        if let deviceObserver { NotificationCenter.default.removeObserver(deviceObserver) }
        engineLock.lock()
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        engineLock.unlock()
    }
}

// MARK: - Apple recognizers

/// The English recognizer behind one recording. macOS 26 has SpeechAnalyzer
/// (streaming, word confidence); macOS 14–15 fall back to SFSpeechRecognizer,
/// held to on-device recognition. Either way no extra model is loaded: both
/// are part of macOS.
protocol AppleRecognizer: AnyObject, Sendable {
    /// Realtime audio thread: keep it cheap. True when the buffer was taken.
    func append(_ buffer: AVAudioPCMBuffer) -> Bool
    /// No more audio is coming.
    func endAudio()
    /// Waits for the final results, each step within its budget. Results
    /// land in the session's accumulator.
    func finish(finalizeWithin: Duration, drainWithin: Duration) async
    /// Stops at once; results so far are discarded.
    func cancel() async
}

@available(macOS 26, *)
final class ModernRecognizer: AppleRecognizer, @unchecked Sendable {
    private let analyzer: SpeechAnalyzer
    private let input: AsyncStream<AnalyzerInput>.Continuation
    private let consumer: Task<Void, Never>
    private let converter: AVAudioConverter?
    private let format: AVAudioFormat

    init(analyzer: SpeechAnalyzer, input: AsyncStream<AnalyzerInput>.Continuation, consumer: Task<Void, Never>,
         converter: AVAudioConverter?, format: AVAudioFormat) {
        self.analyzer = analyzer
        self.input = input
        self.consumer = consumer
        self.converter = converter
        self.format = format
    }

    func append(_ buffer: AVAudioPCMBuffer) -> Bool {
        guard let output = SpeechEngine.converted(buffer, with: converter, to: format) else { return false }
        input.yield(AnalyzerInput(buffer: output))
        return true
    }

    func endAudio() { input.finish() }

    func finish(finalizeWithin finalizeBudget: Duration, drainWithin drainBudget: Duration) async {
        let analyzer = analyzer
        // Ask the analyzer to finalize everything received so far.
        let finalizeTask = Task { try await analyzer.finalizeAndFinishThroughEndOfInput() }
        // awaitCompletion returns TRUE when the task finished in time — do not
        // read it as "timed out", or every successful finalization gets torn
        // down by cancelAndFinishNow() and the final results are discarded.
        let finalizedInTime = await SpeechEngine.awaitCompletion(of: finalizeTask, within: finalizeBudget)
        if !finalizedInTime {
            Log.speech.warning("Finalization timed out — cancelling analysis")
            finalizeTask.cancel()
            // Apple's emergency cancellation is normally immediate, but keep
            // it behind its own watchdog too. A framework operation that is
            // already wedged must not be able to strand the HUD a second time
            // through the recovery path.
            let cancellationTask = Task { await analyzer.cancelAndFinishNow() }
            if !(await SpeechEngine.awaitCompletion(of: cancellationTask, within: .seconds(2))) {
                Log.speech.error("Speech cancellation timed out — abandoning analyzer")
                cancellationTask.cancel()
            }
            // Cancellation cannot yield a reliable final result, and another
            // full drain deadline would just keep the dead HUD visible longer.
            consumer.cancel()
            return
        }
        Log.speech.info("Speech finalization completed")

        // Drain the remaining results.
        if !(await SpeechEngine.awaitCompletion(of: consumer, within: drainBudget)) {
            consumer.cancel()
            // Do not immediately await the cancelled task here: an
            // AsyncSequence supplied by the framework may fail to observe
            // cancellation, which would undo the timeout above.
            Log.speech.warning("Results drain timed out — abandoning consumer")
        }
    }

    func cancel() async {
        input.finish()
        let analyzer = analyzer
        let cancellationTask = Task { await analyzer.cancelAndFinishNow() }
        if !(await SpeechEngine.awaitCompletion(of: cancellationTask, within: .seconds(2))) {
            Log.speech.error("Speech cancellation timed out — abandoning analyzer")
            cancellationTask.cancel()
        }
        consumer.cancel()
        if !(await SpeechEngine.awaitCompletion(of: consumer, within: .seconds(1))) {
            Log.speech.warning("Cancelled results consumer did not stop in time")
        }
    }
}

/// macOS 14–15. Final results only: SFSpeechRecognizer revises its whole
/// transcript as it goes, and only the final one is typed.
final class LegacyRecognizer: AppleRecognizer, @unchecked Sendable {
    private let request = SFSpeechAudioBufferRecognitionRequest()
    private var task: SFSpeechRecognitionTask?
    private let done = CompletionRace()

    init(recognizer: SFSpeechRecognizer, bias: [String], accumulator: TranscriptAccumulator) {
        request.requiresOnDeviceRecognition = true   // never Apple's servers
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        request.taskHint = .dictation
        request.contextualStrings = bias
        let done = done
        task = recognizer.recognitionTask(with: request) { result, error in
            if let result {
                let text = result.bestTranscription.formattedString
                guard result.isFinal else {
                    accumulator.append(text, isFinal: false)
                    return
                }
                let segments = result.bestTranscription.segments
                let letters = segments.reduce(0) { $0 + $1.substring.count }
                let confidence = segments.reduce(0.0) { $0 + Double($1.confidence) * Double($1.substring.count) }
                accumulator.append(text, isFinal: true,
                                   confidence: (confidence, letters),
                                   words: segments.map { AppleWord(text: $0.substring, confidence: Double($0.confidence)) },
                                   spans: segments.map { AppleSpan(time: $0.timestamp...($0.timestamp + $0.duration), words: 1) })
            }
            // Silence ends with "no speech detected", which is just an empty result.
            if error != nil || result?.isFinal == true {
                Task { await done.resolve(with: true) }
            }
        }
    }

    func append(_ buffer: AVAudioPCMBuffer) -> Bool {
        request.append(buffer)
        return true
    }

    func endAudio() { request.endAudio() }

    func finish(finalizeWithin finalizeBudget: Duration, drainWithin _: Duration) async {
        let done = done
        let waiter = Task { _ = await done.value() }
        if !(await SpeechEngine.awaitCompletion(of: waiter, within: finalizeBudget)) {
            Log.speech.warning("Recognition timed out — cancelling")
            task?.cancel()
            waiter.cancel()
        }
    }

    func cancel() async {
        request.endAudio()
        task?.cancel()
        await done.resolve(with: false)
    }
}

/// Buffers yielded into the analyzer this session. Written only from the
/// realtime tap (one thread) and read after the tap is removed.
final class YieldCounter: @unchecked Sendable {
    var count = 0
}

/// Mic samples for one Whisper session: appended on the realtime tap thread,
/// drained once after the tap is removed.
final class SampleCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [Float] = []

    func append(_ chunk: UnsafeBufferPointer<Float>) {
        lock.lock()
        samples.append(contentsOf: chunk)
        lock.unlock()
    }

    func drain() -> [Float] {
        lock.lock()
        defer { lock.unlock() }
        return samples
    }

    var count: Int { lock.withLock { samples.count } }

    /// A copy of part of the recording so far (the chunker's look at it).
    func slice(from start: Int) -> [Float] {
        lock.withLock { start < samples.count ? Array(samples[start...]) : [] }
    }
}

/// Long Bangla dictations: while the user keeps talking, Whisper starts on
/// what was said before each pause, so letting go only waits for the last
/// stretch instead of the whole thing (a 40 s dictation used to wait for a
/// 40 s decode). Same model and memory — it just starts sooner. Nothing is
/// cut before `minChunk` seconds, so short dictations decode exactly as
/// before, and only ever at a pause, so no word is split.
final class WhisperChunker: @unchecked Sendable {
    /// ponytail: seconds of audio before a cut is considered. Shorter pieces
    /// give Whisper less context and cost accuracy.
    static let minChunk = 10.0
    /// Quiet this long, between words, is where a cut goes.
    static let pause = 0.4

    private let engine: any BanglaRecognizer
    private let collector: SampleCollector
    private let lock = NSLock()
    private var parts: [String] = []
    private var committed = 0
    private var stopping = false
    private var loop: Task<Void, Never>?

    init(engine: any BanglaRecognizer, collector: SampleCollector) {
        self.engine = engine
        self.collector = collector
        loop = Task.detached(priority: .utility) { [weak self] in
            while true {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, !Task.isCancelled, !self.lock.withLock({ self.stopping }) else { return }
                await self.cutAtPause()
            }
        }
    }

    /// Recording over: lets a piece in progress finish, starts no new one.
    func finish() async -> (parts: [String], committed: Int) {
        lock.withLock { stopping = true }
        await loop?.value
        return lock.withLock { (parts, committed) }
    }

    /// Dictation discarded: stop now, including a piece mid-decode.
    func cancel() {
        lock.withLock { stopping = true }
        loop?.cancel()
    }

    private func cutAtPause() async {
        let start = lock.withLock { committed }
        let rate = WhisperEngine.sampleRate
        guard Double(collector.count - start) / rate >= Self.minChunk else { return }
        let pending = collector.slice(from: start)
        guard let cut = Self.lastPause(in: pending, notBefore: Int(Self.minChunk * rate)) else { return }
        let piece = Array(pending[..<cut])
        // A long silent hold must not become Whisper's invented "Thank you".
        let audible = SpeechEngine.audibleSeconds(piece) >= 0.3
        let text = audible ? await engine.transcribe(piece) : ""
        guard !Task.isCancelled else { return }
        lock.withLock {
            if !text.isEmpty { parts.append(text) }
            committed = start + cut
        }
        Log.speech.info("Whisper piece \(String(format: "%.1f", Double(cut) / rate), privacy: .public) s decoded while recording")
    }

    /// Longest piece one decode gets; the models were trained on ≤ 30 s.
    static let maxPiece = 25.0

    /// Ranges covering `samples`, each at most `maxPiece` seconds, cut at the
    /// latest pause after 8 s (or, with no pause, the quietest moment after
    /// 15 s). Audio that fits in one piece stays one piece.
    /// How the live path cuts, for transcription. Debug builds read
    /// UFLOW_PIECE="min,max,first|last" for piece-length experiments.
    static var policy: (min: Double, max: Double, first: Bool) {
        #if DEBUG
        if let spec = ProcessInfo.processInfo.environment["UFLOW_PIECE"]?.split(separator: ","), spec.count == 3 {
            return (Double(spec[0]) ?? 8, Double(spec[1]) ?? maxPiece, spec[2] == "first")
        }
        #endif
        return (8, maxPiece, false)
    }

    static func pieces(of samples: [Float], sampleRate: Double = WhisperEngine.sampleRate,
                       policy: (min: Double, max: Double, first: Bool) = (8, maxPiece, false)) -> [Range<Int>] {
        let (minSeconds, maxSeconds, first) = policy
        let limit = Int(maxSeconds * sampleRate)
        var out: [Range<Int>] = []
        var start = 0
        while samples.count - start > limit {
            let window = Array(samples[start..<start + limit])
            let cut = (first ? firstPause(in: window, notBefore: Int(minSeconds * sampleRate), sampleRate: sampleRate)
                             : lastPause(in: window, notBefore: Int(minSeconds * sampleRate), sampleRate: sampleRate))
                ?? quietest(in: window, from: Int(min(15, maxSeconds * 0.6) * sampleRate), sampleRate: sampleRate)
            out.append(start..<start + cut)
            start += cut
        }
        out.append(start..<samples.count)
        return out
    }

    /// The middle of the earliest pause at or after `notBefore`.
    static func firstPause(in samples: [Float], notBefore: Int, sampleRate: Double = WhisperEngine.sampleRate) -> Int? {
        let window = Int(sampleRate * 0.02)
        guard window > 0, samples.count > notBefore + window else { return nil }
        let rms: [Float] = stride(from: 0, to: samples.count - window + 1, by: window).map { start in
            let chunk = samples[start..<start + window]
            return (chunk.reduce(0) { $0 + $1 * $1 } / Float(window)).squareRoot()
        }
        let loud = rms.sorted()[rms.count * 3 / 4]
        let quiet = max(0.0036, loud * 0.12)
        let needed = Int(Self.pause / 0.02)
        var run = 0
        for i in (notBefore / window)..<rms.count {
            if rms[i] < quiet {
                run += 1
            } else {
                if run >= needed { return (i - run / 2) * window }
                run = 0
            }
        }
        return run >= needed ? (rms.count - run / 2) * window : nil
    }

    /// The middle of the quietest 20 ms slice at or after `from`.
    static func quietest(in samples: [Float], from: Int, sampleRate: Double) -> Int {
        let window = max(1, Int(sampleRate * 0.02))
        var best = samples.count, bestRMS = Float.infinity
        for start in stride(from: from, to: samples.count - window, by: window) {
            let chunk = samples[start..<start + window]
            let rms = (chunk.reduce(0) { $0 + $1 * $1 } / Float(window)).squareRoot()
            if rms < bestRMS { bestRMS = rms; best = start + window / 2 }
        }
        return best
    }

    /// The middle of the latest pause at or after `notBefore` (sample index),
    /// nil when there is none. A pause is `pause` seconds of 20 ms slices
    /// much quieter than the speech around them — relative, so a noisy room
    /// still has pauses.
    static func lastPause(in samples: [Float], notBefore: Int, sampleRate: Double = WhisperEngine.sampleRate) -> Int? {
        let window = Int(sampleRate * 0.02)
        guard window > 0, samples.count > notBefore + window else { return nil }
        let rms: [Float] = stride(from: 0, to: samples.count - window + 1, by: window).map { start in
            let chunk = samples[start..<start + window]
            return (chunk.reduce(0) { $0 + $1 * $1 } / Float(window)).squareRoot()
        }
        let loud = rms.sorted()[rms.count * 3 / 4]
        let quiet = max(0.0036, loud * 0.12)
        let needed = Int(Self.pause / 0.02)
        var run = 0
        for i in stride(from: rms.count - 1, through: 0, by: -1) {
            if rms[i] < quiet {
                run += 1
                // The run's earlier end reached: a full pause, far enough in.
                if run >= needed, (i + run / 2) * window >= notBefore, i == 0 || rms[i - 1] >= quiet {
                    return (i + run / 2) * window
                }
            } else {
                if run >= needed, (i + 1 + run / 2) * window >= notBefore { return (i + 1 + run / 2) * window }
                run = 0
            }
        }
        return nil
    }
}

extension SpeechEngine {
    /// Converts one mic buffer into the analyzer's format.
    ///
    /// A FRESH output buffer per callback is mandatory, not wasteful: the
    /// buffer is handed to `AnalyzerInput` and queued in an unbounded stream
    /// the analyzer drains on its own schedule. Reusing one buffer aliases
    /// every queued input onto memory the audio thread immediately overwrites,
    /// so the analyzer reads whatever the microphone captured last rather than
    /// the recording — which is silence-shaped, and yields no transcript.
    static func converted(
        _ input: AVAudioPCMBuffer,
        with converter: AVAudioConverter?,
        to format: AVAudioFormat
    ) -> AVAudioPCMBuffer? {
        guard let converter else { return input }

        let ratio = format.sampleRate / input.format.sampleRate
        let capacity = AVAudioFrameCount(Double(max(input.frameLength, 1)) * ratio) + 1024
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }

        var conversionError: NSError?
        // Canonical AVAudioConverter pattern: serve the pending input exactly
        // once per convert() call. If the converter asks again (it needs more
        // data to fill its output), answer .noDataNow — returning the same
        // buffer twice would duplicate frames and corrupt recognition.
        var servedCurrentInput = false
        let inputBlock: AVAudioConverterInputBlock = { _, outStatus in
            if servedCurrentInput {
                outStatus.pointee = .noDataNow
                return nil
            }
            servedCurrentInput = true
            outStatus.pointee = .haveData
            return input
        }
        let result = converter.convert(to: output, error: &conversionError, withInputFrom: inputBlock)
        if conversionError != nil || (result == .error && output.frameLength == 0) {
            Log.speech.error("Audio conversion failed: \(conversionError?.localizedDescription ?? "unknown", privacy: .public)")
            return nil
        }
        return output.frameLength > 0 ? output : nil
    }
}

// MARK: - Audio files (voice notes)

extension SpeechEngine {
    /// Longest file accepted: a voice note, not a meeting. Whisper on a
    /// 10-minute file already takes a while on a base M1.
    static let maxFileSeconds: Double = 15 * 60
    /// Nobody is waiting at a cursor for a voice note: clean-up may take its time.
    static let fileCleanupBudget: Duration = .seconds(45)

    /// Runs a saved recording (a WhatsApp or Telegram voice note, a Voice
    /// Memo, any audio file macOS can read) through the same models,
    /// routing, clean-up and romanizing as a live dictation; only the
    /// microphone is replaced by the file. Also backs `--transcribe`.
    func transcribe(file url: URL) async throws -> String {
        guard !isSessionActive else { throw SpeechEngineError.sessionAlreadyActive }
        guard isPrepared else { throw SpeechEngineError.notPrepared }
        let file: AVAudioFile
        do {
            file = try AVAudioFile(forReading: url)
        } catch {
            throw SpeechEngineError.unreadableFile(url.lastPathComponent)
        }
        let seconds = Double(file.length) / file.processingFormat.sampleRate
        guard seconds <= Self.maxFileSeconds else {
            throw SpeechEngineError.fileTooLong(Int(Self.maxFileSeconds / 60))
        }
        guard let pcm = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
              let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: WhisperEngine.sampleRate,
                                       channels: 1, interleaved: false) else { return "" }
        try file.read(into: pcm)
        let converter = pcm.format == mono ? nil : AVAudioConverter(from: pcm.format, to: mono)
        let converted = Self.converted(pcm, with: converter, to: mono)
        let samples = converted.flatMap { buffer in
            buffer.floatChannelData.map { Array(UnsafeBufferPointer(start: $0[0], count: Int(buffer.frameLength))) }
        } ?? []

        guard language.usesWhisper else { return await finish(try await appleTranscript(of: url).text, mode: language, budget: Self.fileCleanupBudget) }
        let mode = language
        let whisperTask = Task { await self.transcribeWhisper(samples, mode: mode) }
        guard mode.usesEnglishCompanion, resolvedLocale != nil else {
            return await finish(route(heard: await whisperTask.value, english: AppleTranscript(), mode: mode), mode: mode, budget: Self.fileCleanupBudget)
        }
        return await finish(await pick(english: try await appleTranscript(of: url), whisper: whisperTask, samples: samples, mode: mode), mode: mode, budget: Self.fileCleanupBudget)
    }

    private func appleTranscript(of url: URL) async throws -> AppleTranscript {
        guard #available(macOS 26, *), !Self.forceLegacySpeech else { return try await legacyTranscript(of: url) }
        let backend = try makeBackend()
        let accumulator = TranscriptAccumulator()
        let consumer = Task {
            switch backend {
            case .transcriber(let t): await self.drain(t.results, into: accumulator)
            case .dictation(let d): await self.drain(d.results, into: accumulator)
            }
        }
        let analyzer = SpeechAnalyzer(modules: backend.modules,
                                      options: .init(priority: .userInitiated, modelRetention: .processLifetime))
        try await analyzer.start(inputAudioFile: AVAudioFile(forReading: url), finishAfterFile: true)
        await consumer.value
        return AppleTranscript(text: accumulator.finalText(), confidence: accumulator.meanConfidence(),
                               words: accumulator.words(), spans: accumulator.spans())
    }

    /// The file fed through `LegacyRecognizer` in mic-sized buffers, exactly
    /// as a live recording would be.
    private func legacyTranscript(of url: URL) async throws -> AppleTranscript {
        guard let legacy = legacyRecognizer else { throw SpeechEngineError.notPrepared }
        let accumulator = TranscriptAccumulator()
        let recognizer = LegacyRecognizer(recognizer: legacy, bias: biasTerms, accumulator: accumulator)
        let file = try AVAudioFile(forReading: url)
        while file.framePosition < file.length {
            guard let chunk = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4096) else { break }
            try file.read(into: chunk)
            _ = recognizer.append(chunk)
        }
        recognizer.endAudio()
        await recognizer.finish(finalizeWithin: .seconds(30), drainWithin: .seconds(30))
        return AppleTranscript(text: accumulator.finalText(), confidence: accumulator.meanConfidence(),
                               words: accumulator.words(), spans: accumulator.spans())
    }
}

#if DEBUG
extension SpeechEngine {
    /// `--chunk-sim <file>`: feeds a recording into a collector at real
    /// speed, as the microphone would, with the chunker running, then
    /// "releases" and reports how long the text took after the end —
    /// chunked and one-shot — so the gain can be measured without a mic.
    func simulateChunking(file url: URL) async throws -> (chunked: String, chunkedWait: Duration,
                                                          oneShot: String, oneShotWait: Duration) {
        let file = try AVAudioFile(forReading: url)
        guard let pcm = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
              let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: WhisperEngine.sampleRate,
                                       channels: 1, interleaved: false) else { throw SpeechEngineError.unreadableFile(url.lastPathComponent) }
        try file.read(into: pcm)
        let converter = pcm.format == mono ? nil : AVAudioConverter(from: pcm.format, to: mono)
        let samples = Self.converted(pcm, with: converter, to: mono).flatMap { b in
            b.floatChannelData.map { Array(UnsafeBufferPointer(start: $0[0], count: Int(b.frameLength))) }
        } ?? []
        let engine = whisperEngine(for: language)
        engine.preload()
        let collector = SampleCollector()
        let chunker = WhisperChunker(engine: engine, collector: collector)
        let step = Int(WhisperEngine.sampleRate / 10)
        for start in stride(from: 0, to: samples.count, by: step) {
            samples[start..<min(start + step, samples.count)].withUnsafeBufferPointer { collector.append($0) }
            try await Task.sleep(for: .milliseconds(100))
        }
        let released = ContinuousClock.now
        let chunked = await transcribeWhisper(samples, chunker: chunker, mode: language, ignoring: [])
        let chunkedWait = ContinuousClock.now - released
        let again = ContinuousClock.now
        let oneShot = await transcribeWhisper(samples, mode: language)
        return (chunked, chunkedWait, oneShot, ContinuousClock.now - again)
    }
}
#endif
