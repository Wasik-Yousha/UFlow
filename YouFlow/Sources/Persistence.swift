import AppKit
import Carbon.HIToolbox
import Foundation
import ServiceManagement

// =============================================================================
// MARK: - Where things live
// =============================================================================

/// The app is not sandboxed, so this is a real path the user can open, edit in
/// any text editor, and keep in version control if they want to.
///
///     ~/Library/Application Support/UFlow/
///         dictionary.txt      plain text, hand-editable
///         transcripts.json    history
///         suggestions.json    proposed fixes from your corrections (word pairs only)
enum Store {
    static let directory: URL = {
        // A snapshot or test run points this somewhere disposable so it can
        // never write over somebody's real dictionary or history.
        let base = ProcessInfo.processInfo.environment["UFLOW_STORE_DIR"].map { URL(filePath: $0) }
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("UFlow", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }()

    static var dictionaryFile: URL { directory.appendingPathComponent("dictionary.txt") }
    static var transcriptsFile: URL { directory.appendingPathComponent("transcripts.json") }
    static var suggestionsFile: URL { directory.appendingPathComponent("suggestions.json") }

    static func reveal(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}

// =============================================================================
// MARK: - Dictionary
// =============================================================================

/// One thing the user has taught the app.
///
/// - `.term` is a word or phrase it should know: "Anthropic", "Supabase".
///   It is fed to the engine as bias, and it also normalises its own spelling
///   afterwards (so "anthropic" and "Anthropic" both land as "Anthropic").
/// - `.fix` is a correction pair: when you hear X, write Y.
/// - `.shortcut` is a voice shortcut: say a phrase, get saved text (an email
///   address, a signature, an address over several lines). Never fed to the
///   engine as bias — the expansion isn't something anyone says.
struct DictionaryEntry: Identifiable, Hashable, Codable {
    enum Kind: String, Codable, CaseIterable {
        case term, fix, shortcut
        var label: String {
            switch self {
            case .term: return "TERM"
            case .fix: return "FIX"
            case .shortcut: return "SHORTCUT"
            }
        }
        /// For pickers and filters.
        var name: String {
            switch self {
            case .term: return "Word or phrase"
            case .fix: return "Correction"
            case .shortcut: return "Shortcut"
            }
        }
    }

    var id = UUID()
    var kind: Kind
    /// What to look for in the transcript.
    var match: String
    /// What to write instead. For a `.term` this is the canonical spelling.
    var replacement: String
    var isEnabled = true

    init(id: UUID = UUID(), kind: Kind, match: String, replacement: String? = nil, isEnabled: Bool = true) {
        self.id = id
        self.kind = kind
        self.match = match
        self.replacement = replacement ?? match
        self.isEnabled = isEnabled
    }

    /// What the engine should be biased toward — always the canonical spelling.
    var biasTerm: String { replacement }
}

// MARK: Risk check

extension DictionaryEntry {
    /// Why an entry might do damage. Surfaced in the UI before it is saved.
    ///
    /// Multi-word phrases are inherently safe: the correction pass requires the
    /// whole phrase, so "Claude Code" cannot reach "Cloudflare". The real
    /// hazard is a single ordinary word, which would be rewritten every time it
    /// legitimately appears.
    enum Risk: Equatable {
        case tooShort
        case ordinaryWord(String)
        case noop

        var message: String {
            switch self {
            case .tooShort:
                return "Very short entries match constantly. Two characters will fire on almost any sentence."
            case .ordinaryWord(let word):
                return "\u{201C}\(word)\u{201D} is an ordinary English word. Every time you say it normally, it will be rewritten."
            case .noop:
                return "This finds and writes the same thing, so it will never change anything."
            }
        }
    }

    /// Checks an entry before it is saved. Uses the system spelling dictionary
    /// rather than a hand-kept word list, so it stays right without maintenance.
    @MainActor
    static func risk(kind: Kind, match: String, replacement: String) -> Risk? {
        let source = match.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = (kind == .term ? source : replacement).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !source.isEmpty else { return nil }

        if kind != .term, source.compare(target, options: .caseInsensitive) == .orderedSame {
            return .noop
        }
        if source.count < 3 { return .tooShort }

        // Only a single bare word is dangerous; a phrase needs all of its parts.
        let words = source.split { $0.isWhitespace || $0 == "-" }
        guard words.count == 1, let word = words.first else { return nil }
        guard word.allSatisfy(\.isLetter) else { return nil }

        let checker = NSSpellChecker.shared
        let range = checker.checkSpelling(of: String(word), startingAt: 0)
        // A correctly spelled word comes back with no misspelling range.
        if range.location == NSNotFound, word.count > 2 {
            return .ordinaryWord(String(word))
        }
        return nil
    }
}

// MARK: Store

/// Owns the dictionary and keeps the plain-text file and the UI in step.
///
/// The file is the format of record. Everything the UI does is written straight
/// back out, and the file is re-read whenever the app comes forward, so editing
/// it in a text editor and switching back to UFlow just works.
///
/// ponytail: reload-on-activate rather than an FSEvents watcher. Upgrade to a
/// DispatchSource on the parent directory if live external edits matter.
@MainActor
final class DictionaryStore: ObservableObject {
    @Published private(set) var entries: [DictionaryEntry] = []
    @Published private(set) var ruleset = CorrectionEngine.build(from: [])

    /// Bumped whenever the engine should be re-biased.
    @Published private(set) var revision = 0

    private var lastLoadedText = ""

    init() { load() }

    var fileURL: URL { Store.dictionaryFile }

    // MARK: Editing

    func add(_ entry: DictionaryEntry) {
        entries.insert(entry, at: 0)
        commit()
    }

    func update(_ entry: DictionaryEntry) {
        guard let index = entries.firstIndex(where: { $0.id == entry.id }) else { return }
        entries[index] = entry
        commit()
    }

    func delete(_ entry: DictionaryEntry) {
        entries.removeAll { $0.id == entry.id }
        commit()
    }

    func toggle(_ entry: DictionaryEntry) {
        guard let index = entries.firstIndex(where: { $0.id == entry.id }) else { return }
        entries[index].isEnabled.toggle()
        commit()
    }

    private func commit() {
        ruleset = CorrectionEngine.build(from: entries)
        revision &+= 1
        save()
    }

    // MARK: Bias list

    /// The short list handed to the speech engine.
    ///
    /// Deliberately capped: a long contextual list makes these models drift and
    /// invent text on quiet audio, which is far worse than a missed term. The
    /// correction pass is the guaranteed path, so this only has to nudge.
    func biasTerms(limit: Int = 40) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for entry in entries where entry.isEnabled && entry.kind != .shortcut {
            let term = entry.biasTerm.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !term.isEmpty, seen.insert(term.lowercased()).inserted else { continue }
            out.append(term)
            if out.count == limit { break }
        }
        return out
    }

    // MARK: File I/O

    /// Re-reads the file if it changed underneath us. Cheap enough to call on
    /// every app activation.
    func reloadIfChanged() {
        let text = (try? String(contentsOf: fileURL, encoding: .utf8)) ?? ""
        guard text != lastLoadedText else { return }
        Log.app.info("dictionary.txt changed on disk — reloading")
        load()
    }

    func load() {
        guard let text = try? String(contentsOf: fileURL, encoding: .utf8) else {
            entries = Self.starterEntries
            ruleset = CorrectionEngine.build(from: entries)
            save()
            return
        }
        lastLoadedText = text
        entries = Self.parse(text)
        ruleset = CorrectionEngine.build(from: entries)
        revision &+= 1
    }

    private func save() {
        let text = Self.serialize(entries)
        lastLoadedText = text
        do {
            try text.write(to: fileURL, atomically: true, encoding: .utf8)
        } catch {
            Log.app.error("Could not write dictionary.txt: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: Plain-text format

    nonisolated static let header = """
    # UFlow dictionary
    #
    # One entry per line.
    #   A word or phrase to recognise:   Anthropic
    #   A correction, heard => written:  cloud code => Claude Code
    #   A voice shortcut, @said => typed: @my email => me@example.com
    #     (\\n in a shortcut starts a new line: @my address => 12 Road\\nDhaka)
    #
    # Matching is whole-word and case-insensitive, and the words of a phrase may
    # be joined by spaces, hyphens or nothing at all — "cloud code" also catches
    # "cloudcode" and "Cloud-Code". A phrase never matches part of another word,
    # so "Claude Code" leaves "Cloudflare" alone.
    #
    # Prefix a line with ! to keep an entry without applying it.

    """

    nonisolated static func serialize(_ entries: [DictionaryEntry]) -> String {
        var out = header
        for entry in entries {
            let prefix = entry.isEnabled ? "" : "!"
            switch entry.kind {
            case .term: out += "\(prefix)\(entry.match)\n"
            case .fix:  out += "\(prefix)\(entry.match) => \(entry.replacement)\n"
            case .shortcut:
                let typed = entry.replacement.replacingOccurrences(of: "\n", with: "\\n")
                out += "\(prefix)@\(entry.match) => \(typed)\n"
            }
        }
        return out
    }

    nonisolated static func parse(_ text: String) -> [DictionaryEntry] {
        text.split(separator: "\n", omittingEmptySubsequences: false).compactMap { rawLine in
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { return nil }

            var enabled = true
            if line.hasPrefix("!") {
                enabled = false
                line = String(line.dropFirst()).trimmingCharacters(in: .whitespaces)
                guard !line.isEmpty else { return nil }
            }

            // "=>" is the documented separator; "->" is accepted because people
            // type it and there is no reason to punish them for it.
            for arrow in ["=>", "->", "\u{2192}"] where line.contains(arrow) {
                let parts = line.components(separatedBy: arrow)
                let from = parts[0].trimmingCharacters(in: .whitespaces)
                let to = parts.dropFirst().joined(separator: arrow).trimmingCharacters(in: .whitespaces)
                guard !from.isEmpty, !to.isEmpty else { return nil }
                if from.hasPrefix("@") {
                    let said = String(from.dropFirst()).trimmingCharacters(in: .whitespaces)
                    guard !said.isEmpty else { return nil }
                    return DictionaryEntry(kind: .shortcut, match: said,
                                           replacement: to.replacingOccurrences(of: "\\n", with: "\n"),
                                           isEnabled: enabled)
                }
                return DictionaryEntry(kind: .fix, match: from, replacement: to, isEnabled: enabled)
            }
            return DictionaryEntry(kind: .term, match: line, isEnabled: enabled)
        }
    }

    /// Written once, on first launch, so the file is self-explanatory when the
    /// user opens it and the feature is not a blank page.
    static let starterEntries: [DictionaryEntry] = [
        DictionaryEntry(kind: .term, match: "Anthropic"),
        DictionaryEntry(kind: .term, match: "Claude Code"),
        DictionaryEntry(kind: .term, match: "Vercel"),
        DictionaryEntry(kind: .term, match: "Supabase"),
        DictionaryEntry(kind: .fix, match: "cloud code", replacement: "Claude Code"),
        DictionaryEntry(kind: .fix, match: "clawed code", replacement: "Claude Code"),
    ]
}

// =============================================================================
// MARK: - Transcripts
// =============================================================================

struct TranscriptRecord: Identifiable, Hashable, Codable {
    var id = UUID()
    var date: Date
    var engine: String
    var duration: TimeInterval
    var text: String
    var corrections: [AppliedCorrection] = []
    /// Set when this came from an audio file (a voice note), not the mic.
    /// Optional so history saved before it existed still loads.
    var fileName: String?
    /// "Keep recordings" on: the saved audio (a file in `Recordings.directory`).
    var audioFile: String?
    /// The language mode it was dictated in (`SpeechLanguage.rawValue`).
    var mode: String?
    /// What the user says the text should have been ("Correct text…"): the
    /// right answer for measuring accuracy on their own speech.
    var correctedText: String?

    /// What to show and copy: the user's correction when there is one.
    var displayText: String { correctedText ?? text }

    var timeLabel: String {
        let f = DateFormatter()
        f.dateFormat = "h:mma"
        f.amSymbol = "AM"; f.pmSymbol = "PM"
        return f.string(from: date)
    }

    var durationLabel: String { String(format: "%.2fs", duration) }
}

/// History, persisted as JSON. Capped so the file cannot grow without bound.
@MainActor
final class TranscriptStore: ObservableObject {
    @Published private(set) var records: [TranscriptRecord] = []

    private static let cap = 1000

    init() { load() }

    func add(_ record: TranscriptRecord) {
        records.append(record)
        // Newest first, regardless of the order things were appended in.
        records.sort { $0.date > $1.date }
        if records.count > Self.cap { records.removeLast(records.count - Self.cap) }
        save()
    }

    func delete(_ record: TranscriptRecord) {
        records.removeAll { $0.id == record.id }
        Recordings.delete(record.audioFile)
        save()
    }

    /// "Correct text…": nil or the same as the transcript clears it.
    func setCorrection(_ text: String?, for id: UUID) {
        guard let i = records.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines)
        records[i].correctedText = (trimmed?.isEmpty ?? true) || trimmed == records[i].text ? nil : trimmed
        save()
    }

    func deleteAll() {
        records.forEach { Recordings.delete($0.audioFile) }
        records.removeAll()
        save()
    }

    /// Clears one tab's worth: dictations or voice notes.
    func deleteAll(where shouldDelete: (TranscriptRecord) -> Bool) {
        records.filter(shouldDelete).forEach { Recordings.delete($0.audioFile) }
        records.removeAll(where: shouldDelete)
        save()
    }

    /// Dictations only (not voice notes): what "Paste Last Dictation" means.
    var dictations: [TranscriptRecord] { records.filter { $0.fileName == nil } }
    var voiceNotes: [TranscriptRecord] { records.filter { $0.fileName != nil } }

    private func load() {
        guard let data = try? Data(contentsOf: Store.transcriptsFile),
              let decoded = try? JSONDecoder().decode([TranscriptRecord].self, from: data) else { return }
        records = decoded.sorted { $0.date > $1.date }
    }

    private func save() {
        do {
            let data = try JSONEncoder().encode(records)
            try data.write(to: Store.transcriptsFile, options: .atomic)
        } catch {
            Log.app.error("Could not write transcripts.json: \(error.localizedDescription, privacy: .public)")
        }
    }
}

// =============================================================================
// MARK: - Suggestions from corrections
// =============================================================================

/// A dictionary fix proposed because the user corrected a dictation by hand.
/// Only the word pair is kept — never the text it was found in.
struct CorrectionSuggestion: Identifiable, Hashable, Codable {
    var id = UUID()
    var heard: String
    var written: String
    var date: Date
    /// How many dictations the same correction turned up in.
    var count = 1

    var key: String { Self.key(heard: heard, written: written) }
    static func key(heard: String, written: String) -> String { "\(heard.lowercased())\u{1F}\(written)" }
}

/// Proposed fixes waiting for Add or Dismiss in the Dictionary tab. Nothing is
/// added to the dictionary without the user's say-so: a misread correction
/// would otherwise rewrite their dictations silently, forever.
@MainActor
final class SuggestionStore: ObservableObject {
    @Published private(set) var suggestions: [CorrectionSuggestion] = []
    /// Dismissed pairs, so the same correction isn't proposed again.
    private var dismissed: [String] = []

    private static let cap = 50
    private static let dismissedCap = 500

    private struct File: Codable {
        var suggestions: [CorrectionSuggestion]
        var dismissed: [String]
    }

    init() { load() }

    /// Adds fixes the dictionary doesn't already make. A repeat moves to the
    /// top with its count raised: seen twice is a stronger case than once.
    func record(_ fixes: [LearnedFix], ruleset: CorrectionEngine.Ruleset) {
        var changed = false
        for fix in fixes {
            let key = CorrectionSuggestion.key(heard: fix.heard, written: fix.written)
            guard !dismissed.contains(key),
                  CorrectionEngine.apply(ruleset, to: fix.heard).text != fix.written else { continue }
            if let index = suggestions.firstIndex(where: { $0.key == key }) {
                var existing = suggestions.remove(at: index)
                existing.count += 1
                existing.date = .now
                suggestions.insert(existing, at: 0)
            } else {
                suggestions.insert(CorrectionSuggestion(heard: fix.heard, written: fix.written, date: .now), at: 0)
            }
            changed = true
        }
        guard changed else { return }
        if suggestions.count > Self.cap { suggestions.removeLast(suggestions.count - Self.cap) }
        save()
    }

    /// Removes a suggestion that was turned into a dictionary entry.
    func remove(_ suggestion: CorrectionSuggestion) {
        suggestions.removeAll { $0.id == suggestion.id }
        save()
    }

    func dismiss(_ suggestion: CorrectionSuggestion) {
        suggestions.removeAll { $0.id == suggestion.id }
        dismissed.append(suggestion.key)
        if dismissed.count > Self.dismissedCap { dismissed.removeFirst(dismissed.count - Self.dismissedCap) }
        save()
    }

    private func load() {
        guard let data = try? Data(contentsOf: Store.suggestionsFile),
              let file = try? JSONDecoder().decode(File.self, from: data) else { return }
        suggestions = file.suggestions
        dismissed = file.dismissed
    }

    private func save() {
        do {
            let data = try JSONEncoder().encode(File(suggestions: suggestions, dismissed: dismissed))
            try data.write(to: Store.suggestionsFile, options: .atomic)
        } catch {
            Log.app.error("Could not write suggestions.json: \(error.localizedDescription, privacy: .public)")
        }
    }
}

// =============================================================================
// MARK: - Settings
// =============================================================================

/// Which look the app wears.
///
/// Every colour token is already a light/dark pair, so this decides nothing
/// about the palette itself — only which half of each pair resolves. Setting
/// `NSApp.appearance` covers every window the app owns, the floating HUD
/// included, so nothing has to be told about the change individually.
/// How the hotkey chord behaves.
enum HotkeyMode: String, CaseIterable, Codable, Sendable {
    /// Tap once to start, talk freely, tap again to stop.
    case toggle
    /// Classic push-to-talk — hold the chord while speaking, release to stop.
    case hold

    var label: String {
        switch self {
        case .toggle: "Tap to toggle"
        case .hold: "Hold to talk"
        }
    }

    var detail: String {
        switch self {
        case .toggle: "Tap once to start, tap again to stop."
        case .hold: "Hold the shortcut while you talk; let go to stop."
        }
    }
}

enum AppearancePreference: String, CaseIterable, Codable, Sendable {
    case system, light, dark

    var label: String {
        switch self {
        case .system: "Match system"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    var detail: String {
        switch self {
        case .system: "Follow the macOS appearance setting."
        case .light: "Cream chassis, always."
        case .dark: "Graphite chassis, always."
        }
    }

    /// `nil` hands the decision back to macOS.
    var nsAppearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}

/// User preferences, backed by UserDefaults. Small enough that a property list
/// of its own would be ceremony.
@MainActor
final class AppSettings: ObservableObject {
    private enum Key {
        static let modifier = "hotkey.modifierKeyCode"   // before 1.5.1: one modifier
        static let trigger = "hotkey.triggerKeyCode"     // before 1.5.1: -1 = none
        static let shortcut = "hotkey.shortcut"          // JSON HotkeyManager.Trigger
        static let mode = "hotkey.mode"
        static let backend = "engine.backend"
        static let language = "engine.language"
        static let sound = "ui.soundEnabled"
        static let menuBar = "ui.menuBarItem"
        static let appearance = "ui.appearance"
        static let launchAtLogin = "ui.launchAtLogin"
        static let learnFromCorrections = "dictionary.learnFromCorrections"
        static let cleanupEnabled = "cleanup.enabled"
        static let formatForApp = "cleanup.formatForApp"
        static let checkForUpdates = "ui.checkForUpdates"
        static let chunkWhileTalking = "engine.chunkWhileTalking"
        static let keepRecordings = "history.keepRecordings"
        static let dropPadding = "cleanup.dropPadding"
        static let polishCleanup = "cleanup.polish"
        static let languageShortcut = "shortcut.language"
    }

    private let defaults = UserDefaults.standard

    /// The recorded push-to-talk shortcut.
    @Published var hotkey: HotkeyManager.Trigger {
        didSet { defaults.set(try? JSONEncoder().encode(hotkey), forKey: Key.shortcut) }
    }
    @Published var hotkeyMode: HotkeyMode { didSet { defaults.set(hotkeyMode.rawValue, forKey: Key.mode) } }

    /// The mode actually used at trigger time. Modifiers alone are forced to
    /// hold-to-talk: a toggle would fire on every incidental tap of Fn or
    /// Option, since there's no other key to mark an intentional press.
    var effectiveHotkeyMode: HotkeyMode { hotkey.key == nil ? .hold : hotkeyMode }
    @Published var backend: BackendPreference { didSet { defaults.set(backend.rawValue, forKey: Key.backend) } }
    @Published var language: SpeechLanguage { didSet { defaults.set(language.rawValue, forKey: Key.language) } }
    @Published var showMenuBarItem: Bool { didSet { defaults.set(showMenuBarItem, forKey: Key.menuBar) } }

    /// The global shortcut that steps to the next dictation language.
    @Published var languageShortcut: LanguageShortcut {
        didSet { defaults.set(languageShortcut.rawValue, forKey: Key.languageShortcut) }
    }

    /// The microphone to record from, by CoreAudio device UID; nil follows
    /// the system default. Applied at the start of each recording.
    @Published var microphoneUID: String? {
        didSet { defaults.set(microphoneUID, forKey: AudioInput.preferenceKey) }
    }

    /// Opt-in, off by default: it reads the text field a dictation went into
    /// (once after the paste, once after the user had time to fix it).
    @Published var learnFromCorrections: Bool {
        didSet { defaults.set(learnFromCorrections, forKey: Key.learnFromCorrections) }
    }

    /// On-device clean-up (stutters, restarts, punctuation, lists). On by
    /// default, but it does nothing until the model is downloaded in Settings.
    @Published var cleanupEnabled: Bool {
        didSet { defaults.set(cleanupEnabled, forKey: Key.cleanupEnabled) }
    }

    /// Layout and the closing period follow the app the text lands in
    /// (`AppStyle`). On by default; works with or without the clean-up model.
    @Published var formatForApp: Bool {
        didSet { defaults.set(formatForApp, forKey: Key.formatForApp) }
    }

    /// Clean-up polishes like an editor (filler, padding, abandoned starts
    /// cut; meaning checked). Off: only proven slips go.
    @Published var polishCleanup: Bool {
        didSet { defaults.set(polishCleanup, forKey: Key.polishCleanup) }
    }

    /// Spoken padding ("আচ্ছা শোনো, তোমাকে একটা কথা বলি…") is left out.
    @Published var dropPadding: Bool {
        didSet { defaults.set(dropPadding, forKey: Key.dropPadding) }
    }

    /// Opt-in: each dictation's audio is saved locally beside its text.
    @Published var keepRecordings: Bool {
        didSet { defaults.set(keepRecordings, forKey: Key.keepRecordings) }
    }

    /// Bangla modes: Whisper starts on long dictations at each pause.
    @Published var chunkWhileTalking: Bool {
        didSet { defaults.set(chunkWhileTalking, forKey: Key.chunkWhileTalking) }
    }

    /// Once a day, an anonymous request to GitHub for the latest release.
    @Published var checkForUpdates: Bool {
        didSet { defaults.set(checkForUpdates, forKey: Key.checkForUpdates) }
    }

    @Published var appearance: AppearancePreference {
        didSet {
            defaults.set(appearance.rawValue, forKey: Key.appearance)
            applyAppearance()
        }
    }

    @Published var soundEnabled: Bool {
        didSet {
            defaults.set(soundEnabled, forKey: Key.sound)
            SoundKit.isEnabled = soundEnabled
        }
    }

    /// Keeps the process resident across reboots, which is what makes Fn+Y
    /// work "without opening the app" — nobody opens anything; it is simply
    /// always there. The system records the running bundle's location.
    @Published var launchAtLogin: Bool {
        didSet {
            defaults.set(launchAtLogin, forKey: Key.launchAtLogin)
            reconcileLoginItem()
        }
    }

    init() {
        hotkey = Self.storedHotkey(defaults)
        hotkeyMode = (defaults.string(forKey: Key.mode).flatMap(HotkeyMode.init(rawValue:))) ?? .hold
        backend = (defaults.string(forKey: Key.backend).flatMap(BackendPreference.init(rawValue:))) ?? .automatic
        language = (defaults.string(forKey: Key.language).flatMap(SpeechLanguage.init(rawValue:))) ?? .english
        soundEnabled = defaults.object(forKey: Key.sound) as? Bool ?? true
        showMenuBarItem = defaults.object(forKey: Key.menuBar) as? Bool ?? true
        microphoneUID = defaults.string(forKey: AudioInput.preferenceKey)
        languageShortcut = defaults.string(forKey: Key.languageShortcut)
            .flatMap(LanguageShortcut.init(rawValue:)) ?? .default
        learnFromCorrections = defaults.object(forKey: Key.learnFromCorrections) as? Bool ?? false
        cleanupEnabled = defaults.object(forKey: Key.cleanupEnabled) as? Bool ?? true
        formatForApp = defaults.object(forKey: Key.formatForApp) as? Bool ?? true
        checkForUpdates = defaults.object(forKey: Key.checkForUpdates) as? Bool ?? true
        chunkWhileTalking = defaults.object(forKey: Key.chunkWhileTalking) as? Bool ?? true
        keepRecordings = defaults.object(forKey: Key.keepRecordings) as? Bool ?? false
        dropPadding = defaults.object(forKey: Key.dropPadding) as? Bool ?? true
        polishCleanup = defaults.object(forKey: Key.polishCleanup) as? Bool ?? true
        launchAtLogin = defaults.object(forKey: Key.launchAtLogin) as? Bool ?? true
        appearance = (defaults.string(forKey: Key.appearance)
            .flatMap(AppearancePreference.init(rawValue:))) ?? .system
        SoundKit.isEnabled = soundEnabled
        applyAppearance()
    }

    /// Makes the system's login-item state agree with the stored preference.
    /// Safe to call repeatedly; each call is a cheap status check in the common
    /// already-in-agreement case.
    func reconcileLoginItem() {
        let service = SMAppService.mainApp
        do {
            switch service.status {
            case .notRegistered where launchAtLogin:
                try service.register()
                Log.app.info("Registered as login item")
            case .enabled where !launchAtLogin:
                try service.unregister()
                Log.app.info("Unregistered login item")
            default:
                break
            }
        } catch {
            // A refused registration must never block launch or dictation.
            Log.app.error("Login item update failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Applies the chosen look to every window the app owns.
    ///
    /// Called again from `applicationDidFinishLaunching`, because during
    /// `init` this runs before NSApplication exists and the assignment would
    /// be silently dropped.
    func applyAppearance() {
        guard let app = NSApp else { return }
        app.appearance = appearance.nsAppearance
    }

    /// The saved shortcut; settings from before 1.5.1 (one modifier plus an
    /// optional key) carry over. Default: Fn held alone.
    private static func storedHotkey(_ defaults: UserDefaults) -> HotkeyManager.Trigger {
        if let data = defaults.data(forKey: Key.shortcut),
           let saved = try? JSONDecoder().decode(HotkeyManager.Trigger.self, from: data),
           saved.problem == nil {
            return saved
        }
        let modifier = defaults.object(forKey: Key.modifier) as? Int ?? kVK_Function
        let key = defaults.object(forKey: Key.trigger) as? Int ?? -1
        let old = HotkeyManager.Trigger(modifiers: [modifier], key: key < 0 ? nil : key)
        return old.problem == nil && HotkeyManager.Trigger.modifierKey(modifier) != nil ? old : .default
    }
}


// MARK: - Recordings (opt-in)

/// Dictation audio kept on the Mac when "Keep recordings to improve accuracy"
/// is on: 16-bit 16 kHz mono WAV, named by the transcript's id, newest
/// `limit` kept. Never uploaded; deleted with its history entry.
enum Recordings {
    static let limit = 300
    static var directory: URL { Store.directory.appendingPathComponent("recordings", isDirectory: true) }

    /// Writes the samples and returns the file name, nil on failure.
    static func save(_ samples: [Float], id: UUID) -> String? {
        guard !samples.isEmpty else { return nil }
        let name = "\(id.uuidString).wav"
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try wav(samples).write(to: directory.appendingPathComponent(name), options: .atomic)
            prune()
            return name
        } catch {
            Log.app.error("Could not save recording: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    static func delete(_ name: String?) {
        guard let name else { return }
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
    }

    static var count: Int {
        (try? FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".wav") }.count) ?? 0
    }

    static func deleteAll() { try? FileManager.default.removeItem(at: directory) }

    /// Oldest files beyond `limit` go.
    private static func prune() {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey]),
              files.count > limit else { return }
        let dated = files.map { ($0, (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) }
        for (url, _) in dated.sorted(by: { $0.1 < $1.1 }).prefix(files.count - limit) { try? fm.removeItem(at: url) }
    }

    /// 16-bit PCM WAV, 16 kHz mono.
    static func wav(_ samples: [Float], sampleRate: Int = 16_000) -> Data {
        var data = Data()
        func put<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        let bytes = samples.count * 2
        data.append(contentsOf: Array("RIFF".utf8)); put(UInt32(36 + bytes)); data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8)); put(UInt32(16)); put(UInt16(1)); put(UInt16(1))
        put(UInt32(sampleRate)); put(UInt32(sampleRate * 2)); put(UInt16(2)); put(UInt16(16))
        data.append(contentsOf: Array("data".utf8)); put(UInt32(bytes))
        data.reserveCapacity(44 + bytes)
        for s in samples { put(Int16(max(-1, min(1, s)) * 32767)) }
        return data
    }
}
