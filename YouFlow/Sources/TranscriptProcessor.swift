import Foundation

/// One correction that actually fired, recorded so the history can show what
/// the dictionary changed. `heard` is the text as the engine produced it —
/// not the stored pattern — so "claude-code -> Claude Code" reads truthfully.
struct AppliedCorrection: Codable, Hashable, Identifiable {
    var heard: String
    var written: String
    var count: Int

    var id: String { "\(heard)\u{1F}\(written)" }
}

/// The post-transcription correction pass.
///
/// This is the guaranteed half of the dictionary. Biasing the engine before it
/// listens is only a nudge; this pass is what actually makes the text right.
///
/// Rules, in order of importance:
/// - **Whole word only.** A rule for "Claude Code" can never touch "Cloudflare"
///   or the ordinary word "cloud": both halves of the phrase must be present.
/// - **Case-insensitive**, and the replacement is written in its canonical form.
/// - **Longest pattern wins.** Rules are ordered longest-first inside one
///   alternation, and ICU alternation is leftmost-first, so the longest rule
///   that can match at a position is the one that does.
/// - **Exactly one pass.** Text produced by a replacement is never re-examined,
///   so rules cannot cascade into each other and no rule can undo another.
/// - **Elastic separators.** The words of a phrase may be joined by any run of
///   whitespace or hyphens, or by nothing at all — "cloud code" also catches
///   "cloudcode", "Cloud-Code" and "CloudCode", which is exactly how these
///   models glue words together.
enum CorrectionEngine {

    /// A compiled dictionary. Building costs one regex compile; applying it is
    /// a single scan, so it is built once per dictionary change and reused.
    struct Ruleset {
        fileprivate let regex: NSRegularExpression?
        fileprivate let replacements: [String]

        var isEmpty: Bool { regex == nil }
    }

    // MARK: - Building

    /// Compiles enabled entries into one alternation, longest pattern first.
    static func build(from entries: [DictionaryEntry]) -> Ruleset {
        let usable = entries
            .filter(\.isEnabled)
            .compactMap { entry -> (pattern: String, replacement: String)? in
                guard let p = pattern(for: entry.match) else { return nil }
                return (p, entry.replacement)
            }
            // Longest source phrase first. Leftmost-first alternation then
            // yields longest-match semantics.
            .sorted { $0.pattern.count > $1.pattern.count }

        guard !usable.isEmpty else { return Ruleset(regex: nil, replacements: []) }

        // One capture group per rule, so the winning rule is identified by
        // which group matched rather than by re-testing the matched text.
        let combined = usable.map { "(\($0.pattern))" }.joined(separator: "|")
        let regex = try? NSRegularExpression(pattern: combined, options: [.caseInsensitive])
        if regex == nil {
            Log.app.error("Dictionary produced an invalid pattern; correction pass disabled")
        }
        return Ruleset(regex: regex, replacements: usable.map(\.replacement))
    }

    /// Turns a stored phrase into a whole-word, glue-tolerant pattern.
    ///
    /// Boundaries are lookarounds rather than `\b` because a phrase may legally
    /// end in punctuation ("GO!"), where `\b` would demand a word character
    /// immediately after and the entry would silently never match.
    static func pattern(for phrase: String) -> String? {
        let parts = phrase.split { $0.isWhitespace || $0 == "-" || $0 == "\u{2010}" }
        guard !parts.isEmpty else { return nil }

        let body = parts
            .map { NSRegularExpression.escapedPattern(for: String($0)) }
            .joined(separator: "[\\s\\-]*")

        let word = CharacterSet.alphanumerics
        let lead = phrase.unicodeScalars.first.map(word.contains) == true ? "(?<![0-9A-Za-z_])" : ""
        let tail = phrase.unicodeScalars.last.map(word.contains) == true ? "(?![0-9A-Za-z_])" : ""
        return lead + body + tail
    }

    // MARK: - Applying

    /// Rewrites `text` and reports every correction that fired.
    static func apply(_ ruleset: Ruleset, to text: String) -> (text: String, corrections: [AppliedCorrection]) {
        guard let regex = ruleset.regex, !text.isEmpty else { return (text, []) }

        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return (text, []) }

        var out = ""
        var cursor = 0
        var tally: [String: AppliedCorrection] = [:]
        var order: [String] = []

        for match in matches {
            // Which alternation branch won?
            guard let ruleIndex = (1...ruleset.replacements.count)
                .first(where: { match.range(at: $0).location != NSNotFound }) else { continue }

            let heard = ns.substring(with: match.range)
            let written = ruleset.replacements[ruleIndex - 1]

            out += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            out += written
            cursor = match.range.location + match.range.length

            // Only report a real change; a rule that matched text already in
            // its canonical form is not news.
            guard heard != written else { continue }
            let key = "\(heard)\u{1F}\(written)"
            if tally[key] == nil {
                tally[key] = AppliedCorrection(heard: heard, written: written, count: 1)
                order.append(key)
            } else {
                tally[key]?.count += 1
            }
        }
        out += ns.substring(from: cursor)

        return (out, order.compactMap { tally[$0] })
    }

    // MARK: - Self check

    /// One runnable check covering every guarantee above. Runs on debug
    /// launches; a broken regex fails here loudly instead of quietly
    /// corrupting somebody's transcript.
    static func selfCheck() {
        func rules(_ pairs: [(String, String)]) -> Ruleset {
            build(from: pairs.map {
                DictionaryEntry(kind: .fix, match: $0.0, replacement: $0.1)
            })
        }

        let claude = rules([("cloud code", "Claude Code"), ("clawed code", "Claude Code")])

        // Glue tolerance: spaced, hyphenated, and fully glued all match.
        for input in ["cloud code", "Cloud-Code", "CloudCode", "cloud  code"] {
            assert(apply(claude, to: input).text == "Claude Code", "glue failed for \(input)")
        }

        // Never corrupt a real word that merely starts the same way.
        for safe in ["Cloudflare", "the cloud", "cloudy", "code cloud"] {
            assert(apply(claude, to: safe).text == safe, "corrupted \(safe)")
        }

        // Whole-word: no match inside a longer word.
        assert(apply(claude, to: "mycloudcodex").text == "mycloudcodex")

        // Longest match wins over a shorter overlapping rule.
        let overlap = rules([("cloud", "CLOUD"), ("cloud code", "Claude Code")])
        assert(apply(overlap, to: "cloud code").text == "Claude Code")

        // One pass only: the output of a rule is never re-matched by another.
        let cascade = rules([("a b", "b c"), ("b c", "WRONG")])
        assert(apply(cascade, to: "a b").text == "b c", "rules cascaded")

        // Terms normalise their own casing and report what was heard.
        let term = build(from: [DictionaryEntry(kind: .term, match: "Claude Code", replacement: "Claude Code")])
        let result = apply(term, to: "saying claude-code twice: claude-code")
        assert(result.text == "saying Claude Code twice: Claude Code")
        assert(result.corrections == [AppliedCorrection(heard: "claude-code", written: "Claude Code", count: 2)])

        // Punctuation-terminated phrases still match.
        let bang = rules([("youtube go!", "YouTube GO!")])
        assert(apply(bang, to: "our youtube go! is working").text == "our YouTube GO! is working")

        // Trailing possessives survive.
        let flow = rules([("wispr flow", "Wispr Flow")])
        assert(apply(flow, to: "wispr flow's speed").text == "Wispr Flow's speed")

        // The dictionary file is the format of record, so a round trip
        // through it has to be lossless — including disabled entries.
        let written = DictionaryStore.serialize([
            DictionaryEntry(kind: .term, match: "Anthropic"),
            DictionaryEntry(kind: .fix, match: "cloud code", replacement: "Claude Code"),
            DictionaryEntry(kind: .term, match: "Supabase", isEnabled: false),
        ])
        let readBack = DictionaryStore.parse(written)
        assert(readBack.count == 3, "dictionary round trip lost entries")
        assert(readBack[0].kind == .term && readBack[0].match == "Anthropic")
        assert(readBack[1].kind == .fix && readBack[1].match == "cloud code"
               && readBack[1].replacement == "Claude Code")
        assert(readBack[2].match == "Supabase" && !readBack[2].isEnabled, "disabled flag lost")
        // Voice shortcuts: "@said => typed", \n for a new line, round trip
        // through the file, expand in place, never biased.
        let shortcutFile = DictionaryStore.serialize([
            DictionaryEntry(kind: .shortcut, match: "my address", replacement: "12 Lake Road\nDhaka 1212"),
        ])
        let shortcut = DictionaryStore.parse(shortcutFile)
        assert(shortcut.count == 1 && shortcut[0].kind == .shortcut && shortcut[0].match == "my address"
               && shortcut[0].replacement == "12 Lake Road\nDhaka 1212", "shortcut round trip")
        assert(DictionaryStore.parse("@sig => Best,\\nYousha").first?.replacement == "Best,\nYousha")
        assert(apply(build(from: shortcut), to: "Send it to my address please").text
               == "Send it to 12 Lake Road\nDhaka 1212 please", "shortcut did not expand")
        // "->" is accepted as well as "=>", because people type it.
        assert(DictionaryStore.parse("vercell -> Vercel").first?.replacement == "Vercel")

        // Filler removal: fillers go, punctuation and capitals are repaired.
        for (input, expected) in [
            ("So, um, I think", "So I think"),
            ("The build is, uh, ready", "The build is ready"),
            ("Um, hello", "Hello"),
            ("I think, um.", "I think."),
            ("Uhhh, ummm, yes", "Yes"),
            ("Yes. Hmm. Okay", "Yes. Okay"),
            ("Wait... uh, what?", "Wait... what?"),
            ("Ah, I see", "I see"),
            ("Aa, I mean it, aah", "I mean it"),
            ("Um.", ""),
        ] {
            let got = FillerFilter.apply(to: input)
            assert(got == expected, "filler: \(input) -> \(got)")
        }
        // Real words that look like fillers survive untouched.
        for safe in ["uh-huh that's right", "The ER doctor, err on it", "5 mm and AA batteries",
                     "Ahmed said aha", "an umbrella, a hum", "Hello there. Okay"] {
            assert(FillerFilter.apply(to: safe) == safe, "filler corrupted: \(safe)")
        }

        // Whisper output filter: invented text goes, real speech stays.
        let prompt = "আমি কালকে office এ যাবো, then I will send the report. Supabase, Vercel"
        for (input, expected) in [
            ("[BLANK_AUDIO]", ""),
            ("hello (music) world ♪", "hello world"),
            ("আমি\u{FFFD} যাবো", "আমি যাবো"),
            ("ami jabo ami jabo ami jabo ami jabo", "ami jabo"),
            ("the the the end", "the end"),
            ("very very good, thank you thank you", "very very good, thank you thank you"),
            ("then I will send the report.", ""),
            ("Supabase, Vercel", "Supabase, Vercel"),
            ("আমি", "আমি"),
            ("I will send the report tomorrow", "I will send the report tomorrow"),
        ] {
            let got = WhisperOutputFilter.apply(to: input, prompt: prompt)
            assert(got == expected, "whisper filter: \(input) -> \(got)")
        }

        // Mixed sentences: English words take Apple's spelling, Bangla stays put.
        func words(_ pairs: [(String, Double)]) -> [AppleWord] { pairs.map { AppleWord(text: $0.0, confidence: $0.1) } }
        let mixed = EnglishSpelling.apply(
            to: "may name is yusha মানে আমার নাম ইউশা",
            apple: words([("My", 0.95), ("name", 0.97), ("is", 0.96), ("Yusha,", 0.7),
                          ("Mane", 0.3), ("amar", 0.2), ("nam", 0.3), ("Usha.", 0.4)]))
        assert(mixed == "My name is Yusha মানে আমার নাম ইউশা", "english spelling: \(mixed)")
        assert(EnglishSpelling.apply(to: "আমি ভালো আছি", apple: words([("Ami", 0.9), ("bhalo", 0.9), ("achi", 0.9)]))
               == "আমি ভালো আছি", "bangla word replaced")
        // A dropped English word comes back; near-identical spellings are fixed.
        let dropped = EnglishSpelling.apply(
            to: "আজকে এর সাথে কথা হয়েছে ওরা তা পছন্দ করেছে",
            apple: words([("Anjki,", 0.38), ("client,", 0.47), ("E", 0.21), ("Shake,", 0.08), ("Kotha,", 0.37),
                          ("Hoji,", 0.07), ("Hura.", 0.11), ("Design.", 0.35), ("Tapo,", 0.30), ("Chondo,", 0.30)]),
            realEnglish: ["client", "design", "shake", "e"])
        assert(dropped == "আজকে client এর সাথে কথা হয়েছে ওরা design তা পছন্দ করেছে", "dropped English: \(dropped)")
        let near = EnglishSpelling.apply(to: "আমি এখন meathing এ আছি",
                                         apple: words([("Ami", 0.2), ("Akon?", 0.23), ("Meeting.", 0.49), ("Eachi,", 0.22)]))
        assert(near == "আমি এখন meeting এ আছি", "near spelling: \(near)")
        let dash = EnglishSpelling.apply(to: "please check the dashbord আর আমাকে জানাও",
                                         apple: words([("Please", 1), ("check", 1), ("the", 0.99), ("dashboard.", 0.95)]))
        assert(dash == "Please check the dashboard আর আমাকে জানাও", "span across Bangla: \(dash)")
        let hey = EnglishSpelling.apply(to: "হে how are you কেমন আছো",
                                        apple: words([("Hey,", 0.9), ("how", 0.97), ("are", 0.99), ("you?", 0.94),
                                                      ("Camo", 0.67), ("nacho.", 0.78)]),
                                        realEnglish: ["hey", "how", "are", "you", "camo", "nacho"])
        assert(hey == "Hey how are you কেমন আছো", "English word in Bangla letters: \(hey)")
        assert(EnglishSpelling.apply(to: "send the reprt", apple: words([("Send", 0.3), ("the", 0.3), ("report", 0.3)]))
               == "send the reprt", "unsure apple word used")
        assert(EnglishSpelling.apply(to: "please send the reprt.", apple: words([("Please", 0.9), ("send", 0.9), ("the", 0.9), ("report", 0.9)]))
               == "Please send the report.", "sentence punctuation lost")

        // Apple's chunks: collided sentences get a space, punctuation stays attached.
        for (parts, expected) in [
            (["and create something else", "So, here I was"], "and create something else So, here I was"),
            (["How can I detect that?", "Problem."], "How can I detect that? Problem."),
            (["Hello", " there"], "Hello there"),
            (["Yusha", "'s laptop", ", okay"], "Yusha's laptop, okay"),
            (["send it", "."], "send it."),
            (["I need to check that", "and then send it"], "I need to check that and then send it"),
            (["The total was 5.", "10 more came later"], "The total was 5. 10 more came later"),
            (["I need 1, 2,", "3 copies"], "I need 1, 2, 3 copies"),
            (["room 12", "34"], "room 1234"),
            (["send 3 files.", "Then call"], "send 3 files. Then call"),
        ] {
            let got = TranscriptAccumulator.join(parts)
            assert(got == expected, "chunk join: \(parts) -> \(got)")
        }

        // Short English replies: real English words only, no Bangla lookalikes.
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                for yes in ["No.", "Cool.", "Got it.", "Sounds good.", "Call me."] {
                    assert(SpeechEngine.isShortEnglish(yes), "short English rejected: \(yes)")
                }
                for no in ["Bolo.", "Cholo?", "Pikachi.", "Ancha.", "Please send the report now.", "", "জি"] {
                    assert(!SpeechEngine.isShortEnglish(no), "Bangla read as short English: \(no)")
                }
            }
        }

        // Clean-up runs only when there is something to fix.
        for clean in ["Please send me the updated proposal by Friday afternoon.",
                      "What time does the store close today?",
                      "Can you check the invoice and tell me if anything is missing?"] {
            assert(!TextCleaner.mightNeedCleanup(clean), "clean English sent to the model: \(clean)")
        }
        for messy in ["I think, I think we should wait.", "Send it to John, no wait, send it to Sarah.",
                      "There are 3 steps. 1st download the app.", "ami kalke office e jabo",
                      "he how are you kemon acho", "আমি কালকে যাবো", "please check the dashboard"] {
            assert(TextCleaner.mightNeedCleanup(messy), "messy text skipped: \(messy)")
        }

        // Kept recordings are valid 16 kHz mono 16-bit WAV.
        let wav = Recordings.wav([0, 1, -1, 0.5])
        assert(wav.count == 44 + 8 && wav.prefix(4) == Data("RIFF".utf8) && wav[8..<12] == Data("WAVE".utf8), "bad WAV header")

        // Automatic mode's English test, on the Apple numbers measured for real clips.
        func apple(_ pairs: [(String, Double)]) -> AppleTranscript {
            let words = pairs.map { AppleWord(text: $0.0, confidence: $0.1) }
            return AppleTranscript(text: pairs.map(\.0).joined(separator: " "),
                                   confidence: pairs.map(\.1).reduce(0, +) / Double(pairs.count), words: words)
        }
        let englishClip = apple([("Push", 0.17), ("the", 0.79), ("latest", 0.90), ("changes", 0.96), ("to", 0.93),
                                 ("GitHub", 0.92), ("and", 0.84), ("open", 0.97), ("a", 0.98), ("poll", 0.78), ("request.", 0.44)])
        let banglaClip = apple([("Walekum", 0.51), ("Assalam,", 0.40), ("Armadullah,", 0.30)])
        let mixedClip = apple([("Okay,", 0.72), ("so", 0.69), ("the", 0.99), ("plan", 0.99), ("is...", 0.39), ("Kalki", 0.14),
                               ("Shokale", 0.12), ("report,", 0.12), ("Tota,", 0.03), ("Batha,", 0.07)])
        assert(SpeechEngine.autoIsEnglish(englishClip, unheard: 0), "English clip sent to the Bangla model")
        assert(!SpeechEngine.autoIsEnglish(banglaClip, unheard: 0.82), "Bangla clip typed as English")
        assert(!SpeechEngine.autoIsEnglish(mixedClip, unheard: 0), "mixed clip typed as English")
        assert(!SpeechEngine.autoIsEnglish(englishClip, unheard: 1.0), "unheard speech ignored")

        // Chunker: cut in the middle of a real pause, never before minChunk,
        // never inside speech.
        let rate = 16_000
        func tone(_ seconds: Double) -> [Float] { (0..<Int(seconds * Double(rate))).map { 0.05 * sin(Float($0) * 0.3) } }
        let speech = tone(11) + [Float](repeating: 0.0005, count: rate * 6 / 10) + tone(3)
        let cut = WhisperChunker.lastPause(in: speech, notBefore: rate * 10)
        assert(cut.map { $0 > rate * 11 && $0 < rate * 116 / 10 } == true, "pause not found: \(String(describing: cut))")
        assert(WhisperChunker.lastPause(in: tone(14), notBefore: rate * 10) == nil, "cut inside speech")
        let early = tone(4) + [Float](repeating: 0.0005, count: rate) + tone(8)
        assert(WhisperChunker.lastPause(in: early, notBefore: rate * 10) == nil, "cut before minChunk")

        // Spoken padding: dropped when more follows, never the message itself.
        for (input, expected) in [
            ("কিন্তু ধরো তোমাকে একটা কথা বলতে চাচ্ছি সেটা হচ্ছে যে আচ্ছা শোনো যেটা বলতেছিলাম আমাদের কালকে একটা ইভেন্ট আছে",
             "কিন্তু ধরো আমাদের কালকে একটা ইভেন্ট আছে"),
            ("তোমাকে একটা কথা বলি সেটা হচ্ছে আচ্ছা শোনো কালকে আমাদের একটা event আছে",
             "কালকে আমাদের একটা event আছে"),
            ("আমি যেটা বলছিলাম সেটা ভুল ছিল", "আমি যেটা বলছিলাম সেটা ভুল ছিল"),
            ("সেটা হচ্ছে না আজকে", "সেটা হচ্ছে না আজকে"),
            ("আচ্ছা শোনো", "আচ্ছা শোনো"),
            ("The thing is, we need more time.", "We need more time."),
            ("Let me tell you something, the build is green.", "The build is green."),
        ] {
            let got = PaddingFilter.apply(to: input)
            assert(got == expected, "padding: \(input) -> \(got)")
        }
        assert(PunctuationTidy.apply(to: "That's okay,,, plus the punctuation,. okay.") == "That's okay, plus the punctuation. okay.")
        assert(PunctuationTidy.apply(to: "আমি যাব , তুমি আসো ।") == "আমি যাব, তুমি আসো।")

        // Long audio: pieces of at most 25 s that cover everything, in order.
        let long = tone(20) + [Float](repeating: 0.0005, count: rate / 2) + tone(20) + [Float](repeating: 0.0005, count: rate / 2) + tone(15)
        let pieces = WhisperChunker.pieces(of: long)
        assert(pieces.first?.lowerBound == 0 && pieces.last?.upperBound == long.count, "pieces don't cover the audio")
        assert(zip(pieces, pieces.dropFirst()).allSatisfy { $0.upperBound == $1.lowerBound }, "pieces overlap or gap")
        assert(pieces.allSatisfy { $0.count <= 25 * rate }, "piece over 25 s")
        assert(pieces.count == 3, "expected cuts at the two pauses, got \(pieces.count)")
        assert(WhisperChunker.pieces(of: tone(20)).count == 1, "short audio split")

        // Phantom phrases go only when Whisper doubted there was speech.
        assert(WhisperOutputFilter.apply(to: "Thank you.", prompt: "", noSpeech: 0.6) == "", "phantom kept")
        assert(WhisperOutputFilter.apply(to: "ধন্যবাদ।", prompt: "", noSpeech: 0.4) == "", "Bangla phantom kept")
        assert(WhisperOutputFilter.apply(to: "Thank you.", prompt: "", noSpeech: 0.02) == "Thank you.", "real thanks dropped")
        assert(WhisperOutputFilter.apply(to: "Thank you, see you tomorrow.", prompt: "", noSpeech: 0.6)
               == "Thank you, see you tomorrow.", "sentence with thanks dropped")

        // Cursor context: a dictation into the middle of a sentence fits it.
        let knownWords: (String) -> Bool = { ["send", "the", "and"].contains($0) }
        for (text, before, expected) in [
            ("Send it today.", "and ", "send it today."),
            ("Send it today.", "and", " send it today."),
            ("Send it today.", "done. ", "Send it today."),
            ("Send it today.", "done.", " Send it today."),
            ("Send it today.", "", "Send it today."),
            ("Send it today.", "ok\n", "Send it today."),
            ("Sarah will call.", "and ", "Sarah will call."),
            ("API keys rotate.", "the ", "API keys rotate."),
            ("I agree.", "and ", "I agree."),
            ("আমি আসবো", "ok", " আমি আসবো"),
            ("Send it today.", "(", "Send it today."),
        ] as [(String, String, String)] {
            let got = CursorContext.fit(text, after: before, isOrdinary: knownWords)
            assert(got == expected, "cursor \(before.debugDescription) + \(text) -> \(got)")
        }
        assert(CursorContext.fit("Send it.", after: nil, isOrdinary: knownWords) == "Send it.", "unknown cursor changed text")

        // Update check: numeric, never "newer" for a non-version tag.
        assert(UpdateChecker.isNewer("1.5", than: "1.4.1") && UpdateChecker.isNewer("1.4.2", than: "1.4.1"))
        assert(!UpdateChecker.isNewer("1.4", than: "1.4.1") && !UpdateChecker.isNewer("1.4.1", than: "1.4.1"))
        assert(!UpdateChecker.isNewer("models-v1", than: "1.4.1"))

        // Per-app style: layout and the closing period only, never a word.
        assert(AppStyle.forApp(bundleID: "com.apple.Terminal") == .terminal)
        assert(AppStyle.forApp(bundleID: "com.jetbrains.intellij") == .code)
        assert(AppStyle.forApp(bundleID: "com.tinyspeck.slackmacgap") == .chat)
        assert(AppStyle.forApp(bundleID: "com.apple.mail") == .standard)
        assert(AppStyle.forApp(bundleID: nil) == .standard)
        assert(!AppStyle.terminal.allowsLayout && !AppStyle.code.allowsLayout && AppStyle.chat.allowsLayout)
        for (style, input, expected) in [
            (AppStyle.chat, "Sounds good, see you at 6.", "Sounds good, see you at 6"),
            (.chat, "আমি কালকে আসবো।", "আমি কালকে আসবো"),
            (.chat, "Are you coming?", "Are you coming?"),
            (.chat, "Done. Sending it now.", "Done. Sending it now."),
            (.chat, "Wait for it...", "Wait for it..."),
            (.chat, "Apples, pears, etc.", "Apples, pears, etc."),
            (.chat, "She moved to the U.S.", "She moved to the U.S."),
            (.chat, "Hi team,\n\nThe build is green.", "Hi team,\n\nThe build is green."),
            (.code, "Rename the variable to user count.", "Rename the variable to user count"),
            (.terminal, "git status\nthen push.", "git status then push"),
            (.terminal, "Fix the failing test.", "Fix the failing test"),
            (.standard, "See you at 6.", "See you at 6."),
        ] {
            let got = style.apply(to: input)
            assert(got == expected, "style \(style): \(input) -> \(got)")
        }
        assert(TextCleaner.mightNeedCleanup("There are 3 steps. 1st download the app.", layout: false),
               "ordinal list still needs pass 1")

        // Silence gate: a short word in a long hold is speech; faint hiss and
        // the 120 ms start click on their own are not.
        let gate = SpeechEngine.minimumAudibleSeconds
        var longHold = [Float](repeating: 0, count: 16_000 * 10)
        for i in 0..<6_400 { longHold[i + 40_000] = 0.05 * sin(Float(i) * 0.3) }           // 0.4 s word
        assert(SpeechEngine.audibleSeconds(longHold) >= gate, "short word in long hold read as silence")
        assert(SpeechEngine.audibleSeconds([Float](repeating: 0.0005, count: 16_000)) < gate, "hiss read as speech")
        var click = [Float](repeating: 0, count: 16_000 * 2)
        for i in 0..<1_920 { click[i + 1_500] = 0.3 * sin(Float(i) * 0.04) * exp(-Float(i) / 700) }  // 0.12 s burst
        assert(SpeechEngine.audibleSeconds(click, ignoring: [1_200..<5_500]) < gate, "start click read as speech")
        var quickYes = [Float](repeating: 0, count: 16_000)
        for i in 0..<2_560 { quickYes[i + 8_000] = 0.05 * sin(Float(i) * 0.3) }           // 0.16 s "হ্যাঁ"
        assert(SpeechEngine.audibleSeconds(quickYes, ignoring: [1_200..<5_500]) >= gate, "quick word read as silence")

        // Banglish: Bangla script romanized the way people type it; English untouched.
        for (input, expected) in [
            ("আমি ভালো আছি, তুমি কেমন আছো?", "ami bhalo achi, tumi kemon acho?"),
            ("আমরা কালকে অফিসে যাবো", "amra kalke ofishe jabo"),
            ("ধন্যবাদ ভাই", "dhonnobad bhai"),
            ("This project টা আজকে শেষ করতে হবে, okay?", "This project ta ajke shesh korte hobe, okay?"),
            ("আমি একটু পরে কল করবো।", "ami ektu pore kol korbo."),
            ("আমি যাব তারপর দিব", "ami jabo taropor dibo"),
            ("করব বলব খাব পাব", "korbo bolbo khabo pabo"),
            ("ভাব সব হিসাব জবাব নবাব শিব জীব গজব তলব দেব", "bhab shob hishab jobab nobab shib jib gojob tolob deb"),
            ("সামনে সামনের জীবনে", "shamne shamner jibone"),
            ("কেন হবে না", "keno hobe na"),
            ("১২৩ টাকা", "123 taka"),
            ("meeting-এ যাচ্ছি", "meeting-e jachchi"),
            ("সময় নেই, আমি আসবো", "shomoy nei, ami ashbo"),
            ("স্কুলের রাস্তা", "skuler rasta"),
            ("পরীক্ষা", "porikha"),
            ("ব্যবসা নিয়ে ব্যস্ত ব্যক্তি", "bebsha niye besto bekti"),
            ("ব্যবহার ব্যবস্থা ব্যথা", "bebohar bebostha betha"),
            ("ব্যাংকের ব্যাগ", "bangker bag"),
            ("জীবনে জীবনের শহরে সময়ে", "jibone jiboner shohore shomoye"),
            ("লোকদের বলতে হবে কালকের কথা", "lokder bolte hobe kalker kotha"),
            ("Please send the report.", "Please send the report."),
        ] {
            let got = BanglaRomanizer.apply(to: input)
            assert(got == expected, "banglish: \(input) -> \(got)")
        }

        // Learning from corrections: (field after paste, field later, dictated) → fixes.
        let ordinary: Set = ["daily", "weekly", "there", "their", "great", "awesome", "it's", "its"]
        func learned(_ before: String, _ after: String, _ dictated: String) -> [LearnedFix] {
            CorrectionLearner.suggestions(before: before, after: after, dictated: dictated,
                                          isOrdinaryWord: ordinary.contains)
        }
        let said = "I use cloud code daily."
        let fixed = [LearnedFix(heard: "cloud code", written: "Claude Code")]
        for (before, after, expected) in [
            // The example: the neighbour that only changed case joins the fix.
            ("Notes: \(said)", "Notes: I use Claude Code daily.", fixed),
            // Found inside a field the user also edited elsewhere, and typed on after.
            ("Dear team, \(said)", "Hi all, I use Claude Code daily. More later.", fixed),
            // Two words merged into one.
            ("We deploy on super base today", "We deploy on Supabase today",
             [LearnedFix(heard: "super base", written: "Supabase")]),
            // Not learnable: unchanged, casing only, punctuation only.
            (said, said, []),
            (said, "I use Cloud Code daily.", []),
            (said, "I use cloud code, daily!", []),
            // Not learnable: unrelated word, plain-English swap, added word, rewrite.
            (said, "I use cloud code awesome.", []),
            (said, "I use cloud code weekly.", []),
            (said, "I use cloud code nearly daily.", []),
            (said, "Totally different sentence here now.", []),
        ] {
            let dictated = before.hasSuffix(said) ? said : before
            let got = learned(before, after, dictated)
            assert(got == expected, "learn: \(after) -> \(got)")
        }
        // A one-word dictation has nothing to anchor it.
        assert(learned("Vercell", "Vercel", "Vercell").isEmpty, "learned from an unanchored word")

        // Clean-up guard: the model suggests, the guard decides (full parity: --cleanup-replay).
        for (said, model, expected) in [
            // a word the model changed (here: transliterated) is reverted to the spoken word
            ("আমার urgent কাজ আছে", "আমার अर्जেন্ট কাজ আছে।", "আমার urgent কাজ আছে।"),
            // the name after শোনো is never deleted
            ("শোনো রাফি আজকে মিটিং আছে", "শোনো, আজকে মিটিং আছে।", "শোনো, রাফি আজকে মিটিং আছে।"),
            // "না না" is emphasis, not a stutter
            ("না না আমি রাগ করিনি", "আমি রাগ করিনি।", "না না আমি রাগ করিনি।"),
            // a real stutter and a proven self-correction are removed
            ("সে সে আজকে আসবে না", "সে আজকে আসবে না।", "সে আজকে আসবে না।"),
            ("call him at three no wait at four", "Call him at four.", "Call him at four."),
            // quotation marks the model wraps around its answer are dropped
            ("start a new paragraph after the quote", "\"Start a new paragraph after the quote.\"",
             "Start a new paragraph after the quote."),
        ] {
            let got = CleanupGuard.finalize(spoken: said, cleanRaw: model, layoutRaw: nil)
            assert(got == expected, "cleanup guard: \(said) / \(model) -> \(got)")
        }
        // `?` without a question cue becomes । or .; real questions keep it.
        for (input, expected) in [
            ("আমি কালকে যাবো?", "আমি কালকে যাবো।"),
            ("I will send it?", "I will send it."),
            ("তুমি কি কালকে আসবে?", "তুমি কি কালকে আসবে?"),
            ("Can you send it?", "Can you send it?"),
            ("It works, right?", "It works, right?"),
            ("Done।", "Done."),
        ] {
            let got = CleanupGuard.fixQuestions(input)
            assert(got == expected, "fix questions: \(input) -> \(got)")
        }
        assert(CleanupGuard.applyCommands("Hi team new paragraph the report is ready new line thanks")
               == "Hi team,\n\nThe report is ready.\nThanks", "spoken commands")
        assert(CleanupGuard.applyCommands("we need a new line of code") == "we need a new line of code",
               "spoken command inside a sentence")

        Log.app.info("CorrectionEngine self-check passed")
        if CommandLine.arguments.contains("--self-check") {
            print("CorrectionEngine self-check: PASS")
        }
    }
}

// MARK: - Learning from corrections

/// A word or two the user fixed by hand right after dictating: "cloud code"
/// was pasted, "Claude Code" is what the field says now.
struct LearnedFix: Hashable {
    var heard: String
    var written: String
}

/// Finds the fixes worth proposing for the dictionary by comparing the text
/// field before and after the user had a chance to edit it. Pure — strings in,
/// pairs out — so it is checked without a text field (see the self-check).
///
/// What counts: one or two dictated words replaced by one or two words that
/// look or sound alike ("cloud" → "Claude", "super base" → "Supabase").
/// What doesn't, because the dictionary can't or shouldn't help: casing- or
/// punctuation-only edits, added or deleted words, unrelated rewrites
/// ("great" → "awesome"), plain-English word swaps ("their" → "there"), and
/// everything when most of the dictation was rewritten — that is editing,
/// not correcting.
enum CorrectionLearner {
    /// ponytail: calibration knobs. Raise `minSimilarity` if suggestions are
    /// noise, lower it if real fixes are missed. `maxChangedFraction` is where
    /// "fixed a word" turns into "rewrote it".
    static let minSimilarity = 0.5
    static let maxChangedFraction = 0.5
    static let maxFixesPerDictation = 3
    /// A long document is only searched this many characters either side of
    /// where the dictation was pasted.
    static let searchMargin = 2_000

    private struct Token {
        /// The word as written, minus surrounding punctuation.
        let text: String
        /// What two words must share to count as unchanged.
        let key: String
    }

    private enum Op { case same(Int, Int), changed(Int?, Int?) }

    /// - Parameters:
    ///   - before: the field right after the paste landed.
    ///   - after: the same field once the user had time to fix things.
    ///   - dictated: exactly what was pasted.
    ///   - isOrdinaryWord: true for a plain dictionary word; a fix made only
    ///     of lowercase ordinary words is a word choice, not a vocabulary gap.
    static func suggestions(
        before: String,
        after: String,
        dictated: String,
        isOrdinaryWord: (String) -> Bool = { _ in false }
    ) -> [LearnedFix] {
        guard before != after else { return [] }
        let spoken = tokens(dictated)
        let field = tokens(window(of: after, near: before, dictated: dictated))
        guard !spoken.isEmpty, !field.isEmpty else { return [] }

        let ops = align(spoken, field)
        // The dictation has to still be recognisably there. Also rejects a
        // one-word dictation, which has nothing around it to anchor it.
        let unchanged = ops.filter { if case .same = $0 { return true }; return false }.count
        guard unchanged > 0, Double(unchanged) >= Double(spoken.count) * (1 - maxChangedFraction) else { return [] }

        var fixes: [LearnedFix] = []
        var index = 0
        while index < ops.count {
            guard case .changed = ops[index] else { index += 1; continue }
            var end = index
            while end + 1 < ops.count, case .changed = ops[end + 1] { end += 1 }
            defer { index = end + 1 }

            var heard: [Int] = [], written: [Int] = []
            for case .changed(let i, let j) in ops[index...end] {
                if let i { heard.append(i) }
                if let j { written.append(j) }
            }
            guard (1...2).contains(heard.count), (1...2).contains(written.count) else { continue }

            let heardKey = heard.map { spoken[$0].key }.joined()
            let writtenKey = written.map { field[$0].key }.joined()
            let heardLetters = lettersOnly(heardKey), writtenLetters = lettersOnly(writtenKey)
            guard !heardLetters.isEmpty, !writtenLetters.isEmpty else { continue }
            // "its" → "it's": punctuation inside a word, not a new word. A
            // regrouping ("next JS" → "Next.js") changes the word count and stays.
            if heardLetters == writtenLetters, heard.count == written.count { continue }
            guard similarity(heardLetters, writtenLetters) >= minSimilarity else { continue }
            guard !written.allSatisfy({ field[$0].text == field[$0].key && isOrdinaryWord(field[$0].text) }) else { continue }

            // A neighbour that only changed case belongs to the same name:
            // "cloud code" → "Claude Code" is one fix, and far safer than
            // rewriting every "cloud".
            if index > 0, case .same(let i, let j) = ops[index - 1], spoken[i].text != field[j].text {
                heard.insert(i, at: 0); written.insert(j, at: 0)
            }
            if end + 1 < ops.count, case .same(let i, let j) = ops[end + 1], spoken[i].text != field[j].text {
                heard.append(i); written.append(j)
            }

            let fix = LearnedFix(
                heard: heard.map { spoken[$0].text }.joined(separator: " "),
                written: written.map { field[$0].text }.joined(separator: " "))
            if !fixes.contains(fix) { fixes.append(fix) }
        }
        return Array(fixes.prefix(maxFixesPerDictation))
    }

    private static func tokens(_ text: String) -> [Token] {
        let edges = CharacterSet.punctuationCharacters.union(.symbols)
        return text.split(whereSeparator: \.isWhitespace).compactMap { raw in
            let word = raw.replacingOccurrences(of: "\u{2019}", with: "'").trimmingCharacters(in: edges)
            return word.isEmpty ? nil : Token(text: word, key: word.lowercased())
        }
    }

    private static func lettersOnly(_ s: String) -> String {
        String(s.unicodeScalars.filter(CharacterSet.alphanumerics.contains))
    }

    /// Spelling and sound, averaged: either alone lets through pairs like
    /// "daily"/"weekly", which merely share a few letters or a crude sound key.
    private static func similarity(_ a: String, _ b: String) -> Double {
        let spelling = EnglishSpelling.similarity(a, b)
        let ka = EnglishSpelling.key(a), kb = EnglishSpelling.key(b)
        // Non-Latin script has no sound key; spelling is all there is.
        guard !ka.isEmpty, !kb.isEmpty else { return spelling }
        return (spelling + EnglishSpelling.similarity(ka, kb)) / 2
    }

    /// The part of a long field worth aligning against: around where the
    /// dictation sat right after the paste. Short fields are used whole.
    private static func window(of after: String, near before: String, dictated: String) -> String {
        let text = after as NSString
        guard text.length > (dictated as NSString).length + 2 * searchMargin else { return after }
        let at = (before as NSString).range(of: dictated, options: .backwards)
        // A long document the dictation can't be found in: too little to go on.
        guard at.location != NSNotFound else { return "" }
        // `at` is an offset into the field as it was; the user may have
        // deleted a lot above it since, so clamp to the field as it is.
        let start = min(max(0, at.location - searchMargin), text.length)
        let end = min(text.length, at.location + at.length + searchMargin)
        guard end > start else { return "" }
        return text.substring(with: NSRange(location: start, length: end - start))
    }

    /// Word-level edit alignment of the whole dictation against any stretch
    /// of the field (text before and after the dictation is free to skip).
    /// A substitution costs a little less than a gap, so a fixed word lines
    /// up with its replacement instead of reading as a deletion plus an
    /// unrelated insertion. A match earns credit rather than costing nothing,
    /// or at the end of the dictation "daily" → "nearly daily" would read as
    /// "daily" replaced by "nearly", the real "daily" left in the free tail.
    private static func align(_ spoken: [Token], _ field: [Token]) -> [Op] {
        let n = spoken.count, m = field.count, width = m + 1
        let match = -1.0, substitution = 0.9, gap = 1.0
        var cost = [Double](repeating: 0, count: (n + 1) * width)
        // 0 diagonal, 1 dictated word dropped, 2 field word added.
        var move = [UInt8](repeating: 0, count: (n + 1) * width)
        for i in 1...n {
            cost[i * width] = Double(i) * gap
            move[i * width] = 1
            for j in 1...m {
                let same = spoken[i - 1].key == field[j - 1].key
                var best = cost[(i - 1) * width + j - 1] + (same ? match : substitution), step: UInt8 = 0
                if cost[(i - 1) * width + j] + gap < best { best = cost[(i - 1) * width + j] + gap; step = 1 }
                if cost[i * width + j - 1] + gap < best { best = cost[i * width + j - 1] + gap; step = 2 }
                cost[i * width + j] = best
                move[i * width + j] = step
            }
        }
        var j = (0...m).min { cost[n * width + $0] < cost[n * width + $1] } ?? m
        var i = n
        var ops: [Op] = []
        while i > 0 {
            switch move[i * width + j] {
            case 0:
                ops.append(spoken[i - 1].key == field[j - 1].key ? .same(i - 1, j - 1) : .changed(i - 1, j - 1))
                i -= 1; j -= 1
            case 1:
                ops.append(.changed(i - 1, nil)); i -= 1
            default:
                ops.append(.changed(nil, j - 1)); j -= 1
            }
        }
        return ops.reversed()
    }
}

// MARK: - Filler words

/// Strips hesitation sounds ("um", "uh", "ah", "aa", "hmm") before the
/// dictionary pass. Written as patterns rather than a word list, so stretched
/// forms ("ummm", "uhhh", "aaah") need no entries of their own.
///
/// Approach follows VoiceInk / Handy / FluidVoice, minus their known misses:
/// stray commas, lost capitals, "uh-huh" becoming "-huh", and "mm" eating
/// millimetres. Deliberately left alone because they are real words:
/// "er"/"err", "mm", "uh-huh", capital "AA" (batteries), and "ah" inside a
/// word ("Ahmed", "aha").
enum FillerFilter {
    private static let filler = try! NSRegularExpression(
        // The comma on either side goes too: the engine writes fillers as
        // ", uh," so "the build is, uh, ready" must not keep one of them.
        pattern: #"(?:[,;]\s*)?(?<![\w'-])(?:u+h+|u+h*m+|e+r+m+|h+m+|m{3,}|a+h+|(?-i:[Aa]a+h*))(?![\w'-])[,;]?\s*"#,
        options: [.caseInsensitive]
    )

    /// Punctuation orphaned by a removal, repaired in this order.
    private static let tidy: [(NSRegularExpression, String)] = [
        (#"([.!?])\s+[.!?](?=\s|$)"#, "$1"), // "Yes. . Okay" -> "Yes. Okay"
        (#"\s+([,.;:!?])"#, "$1"),           // "think ."     -> "think."
        (#"[,;]+([.!?])"#, "$1"),            // "think,."     -> "think."
        (#"^[\s,;.!?]+"#, ""),               // ". Hello"     -> "Hello"
        (#"[\s,;]+$"#, ""),                  // "mean it, "   -> "mean it"
        (#" {2,}"#, " "),
    ].map { (try! NSRegularExpression(pattern: $0.0), $0.1) }

    static func apply(to text: String) -> String {
        let ns = text as NSString
        let matches = filler.matches(in: text, range: NSRange(location: 0, length: ns.length))
        // No filler, no rewrite: tidying is never applied to clean text.
        guard !matches.isEmpty else { return text }

        var out = ""
        var cursor = 0
        var capitalizeNext = false
        for match in matches {
            append(ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor)),
                   to: &out, capitalizing: &capitalizeNext)
            // A filler that opened a sentence hands its capital to the next
            // word. An ellipsis ("Wait... um, what?") does not end a sentence.
            let before = out.trimmingCharacters(in: .whitespaces)
            if before.isEmpty || (".!?".contains(before.last!) && !before.hasSuffix("..")) {
                capitalizeNext = true
            }
            // A space stands in for the removed filler; the tidy pass collapses doubles.
            out += " "
            cursor = NSMaxRange(match.range)
        }
        append(ns.substring(from: cursor), to: &out, capitalizing: &capitalizeNext)

        return tidy.reduce(out) { text, rule in
            rule.0.stringByReplacingMatches(
                in: text, range: NSRange(location: 0, length: (text as NSString).length), withTemplate: rule.1)
        }.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func append(_ segment: String, to out: inout String, capitalizing flag: inout Bool) {
        guard flag, let i = segment.firstIndex(where: \.isLetter) else { out += segment; return }
        out += String(segment[..<i]) + segment[i].uppercased() + String(segment[segment.index(after: i)...])
        flag = false
    }
}

// MARK: - Spoken padding

/// Phrases that announce speech instead of saying anything: "আচ্ছা শোনো,
/// তোমাকে একটা কথা বলি, সেটা হচ্ছে যে, যেটা বলছিলাম — কালকে আমাদের একটা
/// event আছে" is, written down, "কালকে আমাদের একটা event আছে". Removed only
/// when more speech follows, so a phrase is never the whole message. Only
/// deletes: every word that stays is exactly as spoken.
///
/// Phrases with an ordinary meaning are matched only in their padding form:
/// "সেটা হচ্ছে যে" (not "সেটা হচ্ছে না", that's not happening), and
/// "যেটা বলছিলাম" only right after other padding or at the start ("আমি যেটা
/// বলছিলাম সেটা ভুল" keeps it).
enum PaddingFilter {
    /// Always padding when more follows.
    static let phrases: [[String]] = [
        "তোমাকে একটা কথা বলতে চাচ্ছি", "তোমাকে একটা কথা বলতে চাই", "তোমাকে একটা কথা বলার ছিল",
        "তোমাকে একটা জিনিস বলতে চাচ্ছি", "তোমাকে একটা জিনিস বলার ছিল", "তোমাকে একটা কথা বলি",
        "তোমাকে একটা জিনিস বলি", "তোমাকে এটার কথা বলতে চাচ্ছি", "একটা কথা বলি",
        "আপনাকে একটা কথা বলি", "আপনাকে একটা কথা বলতে চাচ্ছি",
        "সেটা হচ্ছে আচ্ছা শোনো", "সেটা হচ্ছে আচ্ছা শুনো", "সেটা হচ্ছে যে", "ব্যাপারটা হচ্ছে যে", "কথাটা হচ্ছে যে", "কথা হচ্ছে যে",
        "আমার কথাটা খেয়াল করছ", "আমার কথাটা খেয়াল করছো", "আমার কথাটা খেয়াল করো", "আমার কথাটা খেয়াল করেছ",
        "আমার কথাটা খেয়াল করেছো", "আমার কথাটা শোনো", "আমার কথাটা শুনো",
        "আচ্ছা শোনো", "আচ্ছা শুনো", "আচ্ছা শোন", "আচ্ছা শুন",
        "let me tell you something", "the thing is that", "the thing is", "what i'm trying to say is",
        "you know what i mean", "as i was saying",
    ].map { $0.split(separator: " ").map(String.init) }.sorted { $0.count > $1.count }

    /// Padding only right after other padding, or at the very start.
    static let resumes: [[String]] = [
        "যেটা বলছিলাম", "যেটা বলতেছিলাম", "যেটা বলতেছি", "যা বলছিলাম", "যেটা বলতেছিলাম যে",
    ].map { $0.split(separator: " ").map(String.init) }.sorted { $0.count > $1.count }

    /// Speech that must follow a phrase for it to go.
    static let minFollowing = 2

    static func apply(to text: String) -> String {
        var words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard words.count > minFollowing else { return text }
        let key = { (w: String) in w.lowercased().trimmingCharacters(in: .punctuationCharacters.union(.symbols)) }
        var out: [String] = []
        var i = 0
        var lastWasPadding = true            // the start counts as "after padding"
        while i < words.count {
            func matches(_ phrase: [String]) -> Bool {
                i + phrase.count + minFollowing <= words.count
                    && zip(phrase, words[i..<i + phrase.count]).allSatisfy { $0 == key($1) }
            }
            if let phrase = phrases.first(where: matches)
                ?? (lastWasPadding ? resumes.first(where: matches) : nil) {
                // A sentence end on the phrase's last word belongs to the text before it.
                if let end = words[i + phrase.count - 1].last, ".?!।".contains(end), let prev = out.indices.last {
                    out[prev] = out[prev].trimmingCharacters(in: CharacterSet(charactersIn: ",;:")) + String(end)
                }
                i += phrase.count
                lastWasPadding = true
                continue
            }
            out.append(words[i])
            lastWasPadding = false
            i += 1
        }
        guard out.count != words.count else { return text }
        words = out
        // An English sentence start left lower-case by the cut gets its capital.
        if let first = words.first, let c = first.first, c.isLowercase, c.isASCII,
           text.first.map({ $0.isUppercase }) == true {
            words[0] = first.prefix(1).uppercased() + first.dropFirst()
        }
        return words.joined(separator: " ")
    }
}

/// Tidies punctuation the pipeline can leave behind: ",,," → ",", ",." → ".",
/// " ," → ",". Never touches a word.
enum PunctuationTidy {
    static func apply(to text: String) -> String {
        text
            .replacingOccurrences(of: #"\s+([,;:.!?।])"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(of: #"[,;:]+([.!?।])"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(of: #",{2,}"#, with: ",", options: .regularExpression)
            .replacingOccurrences(of: #"([.!?।])[,;:]+"#, with: "$1", options: .regularExpression)
    }
}

// MARK: - Whisper output filter

/// Drops what Whisper writes that nobody said. Three known failure modes,
/// each seen in the open-source dictation apps' issue trackers:
/// - non-speech annotations: "[BLANK_AUDIO]", "(music)", "♪" (VoiceInk strips these);
/// - repetition loops on short clips, which whisper.cpp's own entropy check
///   skips below 32 tokens ("ami jabo ami jabo ami jabo…");
/// - prompt echo: on near-silence Whisper can return its initial prompt,
///   dictionary terms included (OpenWhispr #1454).
enum WhisperOutputFilter {
    /// What Whisper writes over near-silence (its training subtitles). A
    /// dictation that is exactly one of these is dropped only when Whisper
    /// itself doubted there was speech, so a real "thank you" still types.
    static let phantoms: Set<String> = [
        "thank you", "thanks", "thank you so much", "thanks for watching", "thank you for watching",
        "please subscribe", "subscribe", "like and subscribe", "you", "bye", "bye bye",
        "ধন্যবাদ", "সাবস্ক্রাইব", "সাবস্ক্রাইব করুন",
    ]
    /// ponytail: FreeFlow drops at 0.1 on Groq's large-v3; these fine-tunes
    /// are uncalibrated, so this sits higher. Lower it if phantoms get through.
    static let phantomNoSpeech: Float = 0.25

    /// `noSpeech`: the highest no-speech probability over the segments.
    static func apply(to text: String, prompt: String, noSpeech: Float = 0) -> String {
        let stripped = text
            .replacingOccurrences(of: #"\[[^\]]*\]|\([^)]*\)|[♪♫\x{FFFD}]"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+([,.!?।])"#, with: "$1", options: .regularExpression)
        let out = collapseRepeats(stripped.split(whereSeparator: \.isWhitespace).map(String.init))
            .joined(separator: " ")
        // Three words or more found verbatim in the prompt is an echo; a lone
        // "ভাই" that happens to be in it is just the user talking.
        let core = out.trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
        if core.split(separator: " ").count >= 3, prompt.contains(core) { return "" }
        let bare = core.lowercased().replacingOccurrences(of: #"[^\p{L}\p{M}\s]"#, with: "", options: .regularExpression)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if noSpeech >= phantomNoSpeech, phantoms.contains(bare) { return "" }
        return out
    }

    /// Any run of 1–8 words repeated three or more times in a row keeps one copy.
    /// ponytail: a deliberate "no no no" also becomes "no"; raise `minRepeats`
    /// if real speech gets trimmed.
    static func collapseRepeats(_ words: [String], minRepeats: Int = 3) -> [String] {
        let key = words.map { $0.lowercased().trimmingCharacters(in: .punctuationCharacters) }
        var words = words, keys = key
        for n in 1...8 {
            var i = 0
            while i + n * minRepeats <= keys.count {
                var reps = 1
                while i + (reps + 1) * n <= keys.count,
                      keys[(i + reps * n)..<(i + (reps + 1) * n)] == keys[i..<(i + n)] {
                    reps += 1
                }
                if reps >= minRepeats {
                    words.removeSubrange((i + n)..<(i + reps * n))
                    keys.removeSubrange((i + n)..<(i + reps * n))
                }
                i += 1
            }
        }
        return words
    }
}

// MARK: - English spelling in mixed sentences

/// The code-switch model writes English words in English letters, but by ear
/// ("fridy afternoune"); Apple's English model hears the same recording and
/// spells them properly. Each English (Latin-letter) word the code-switch
/// model wrote takes Apple's spelling when the two line up in order, sound
/// alike, and Apple was confident. Bangla-script words are never touched.
///
/// Measured on 150 Bengali-English code-mixed clips (MUCS 2021) and the
/// English set: code-mixed WER 35.0% → 34.6%, English stretches 30.9% → 4.3%,
/// pure Bangla unchanged (it has no Latin words to replace).
enum EnglishSpelling {
    /// Tuned on those sets; confidence below this is Apple guessing.
    static let minConfidence = 0.6
    static let minSimilarity = 0.4

    /// `realEnglish`: Apple's words (lowercased, bare) that are real English
    /// words, checked by the caller on the main thread with the system
    /// dictionary. Those may be put back where Whisper dropped them.
    static func apply(to heard: String, apple: [AppleWord], realEnglish: Set<String> = []) -> String {
        let h = heard.split(whereSeparator: \.isWhitespace).map(String.init)
        // Nothing to respell and no English word to put back: as heard.
        guard !h.isEmpty, !apple.isEmpty, h.contains(where: isLatinWord) || !realEnglish.isEmpty else { return heard }
        let hk = h.map { key(BanglaRomanizer.apply(to: $0)) }
        let ak = apple.map { key($0.text) }
        let n = h.count, m = apple.count

        // Monotonic alignment by sound. Skipping a word on either side costs
        // 0.6, so Apple's noise over Bangla speech is skipped, not matched.
        struct Step { var i, j: Int; var span: (h: Int, a: Int, sim: Double)? }
        var cost = Array(repeating: Array(repeating: Double.infinity, count: m + 1), count: n + 1)
        var back = Array(repeating: Array(repeating: Step?.none, count: m + 1), count: n + 1)
        cost[0][0] = 0
        for i in 0...n {
            for j in 0...m where cost[i][j] < .infinity {
                func relax(_ ni: Int, _ nj: Int, _ c: Double, _ span: (Int, Int, Double)?) {
                    if cost[i][j] + c < cost[ni][nj] {
                        cost[ni][nj] = cost[i][j] + c
                        back[ni][nj] = Step(i: i, j: j, span: span)
                    }
                }
                if i < n { relax(i + 1, j, 0.6, nil) }
                if j < m { relax(i, j + 1, 0.6, nil) }
                for (hn, an) in [(1, 1), (2, 1), (1, 2), (3, 1), (1, 3)] where i + hn <= n && j + an <= m {
                    // Several heard words against one Apple word only when all
                    // are English: "dashbord আর" must not pair with "dashboard".
                    if hn > 1, !h[i..<i + hn].allSatisfy(isLatinWord) { continue }
                    let s = similarity(hk[i..<i + hn].joined(), ak[j..<j + an].joined())
                    relax(i + hn, j + an, (1 - s) * Double(max(hn, an)), (hn, an, s))
                }
            }
        }

        // Apple capitalised word `k` because it took it for a sentence start.
        func startsSentence(_ k: Int) -> Bool {
            k == 0 || apple[k - 1].text.last.map { ".?!".contains($0) } == true
        }
        var out = h.map(Optional.some)
        var inserted: [Int: [String]] = [:]     // before heard word i
        var i = n, j = m
        while i > 0 || j > 0, let step = back[i][j] {
            // An Apple word nothing heard lines up with: an English word
            // Whisper dropped ("আজকে client এর সাথে" came back without
            // "client"). Put back only real English words Apple was not
            // merely guessing at, and only inside a sentence Whisper heard.
            if step.span == nil, step.i == i, step.j == j - 1, i > 0, i < n {
                let word = apple[step.j]
                let bare = word.text.trimmingCharacters(in: .punctuationCharacters)
                if word.confidence >= Self.insertConfidence, bare.count >= 4,
                   realEnglish.contains(bare.lowercased()) {
                    inserted[i, default: []].insert(midSentence(bare, startsAppleSentence: startsSentence(step.j)), at: 0)
                }
            }
            let sure: (AppleWord, Double) -> Bool = { word, sim in
                word.confidence >= minConfidence
                    // Sounds nearly the same and Apple is somewhat sure:
                    // "meathing" → "meeting" (Apple 0.49 inside Bangla).
                    || (word.confidence >= Self.closeMatchConfidence && sim >= Self.closeMatch)
            }
            // One English word Whisper wrote in Bangla letters inside English
            // ("হে how are you" for "Hey, how are you"): Apple's word when it
            // is very sure, it sounds the same, and English stands beside it.
            let englishInBangla: Bool = {
                guard let span = step.span, span.h == 1, span.a == 1, !isLatinWord(h[step.i]) else { return false }
                let word = apple[step.j]
                let bare = word.text.trimmingCharacters(in: .punctuationCharacters).lowercased()
                let besideEnglish = (step.i > 0 && isLatinWord(h[step.i - 1]))
                    || (step.i + 1 < n && isLatinWord(h[step.i + 1]))
                return word.confidence >= Self.englishInBanglaConfidence && span.sim >= Self.closeMatch
                    && realEnglish.contains(bare) && besideEnglish
            }()
            if let span = step.span,
               span.sim >= minSimilarity,
               englishInBangla || h[step.i..<step.i + span.h].allSatisfy(isLatinWord),
               apple[step.j..<step.j + span.a].allSatisfy({ sure($0, span.sim) }) {
                let words = apple[step.j..<step.j + span.a].enumerated().map { offset, word -> String in
                    let bare = word.text.trimmingCharacters(in: .punctuationCharacters)
                    return step.i == 0 && offset == 0 ? bare : midSentence(bare, startsAppleSentence: startsSentence(step.j + offset))
                }
                if !words.contains(where: \.isEmpty) {
                    // Keep the sentence's own punctuation, not Apple's.
                    let last = h[step.i + span.h - 1]
                    let trail = String(last.reversed().prefix { ".,!?;:।".contains($0) }.reversed())
                    out[step.i] = words.joined(separator: " ") + trail
                    for k in 1..<span.h { out[step.i + k] = nil }
                }
            }
            i = step.i
            j = step.j
        }
        var result: [String] = []
        for (k, word) in out.enumerated() {
            result += inserted[k] ?? []
            if let word { result.append(word) }
        }
        return result.joined(separator: " ")
    }

    /// Apple capitalises what it takes for a sentence start ("Akon? Meeting."
    /// over Bangla speech); placed inside the heard sentence that capital is
    /// wrong. A capital Apple gave mid-sentence is a name ("Yusha") and stays,
    /// as do mixed-case names ("GitHub").
    private static func midSentence(_ word: String, startsAppleSentence: Bool) -> String {
        let rest = word.dropFirst()
        guard startsAppleSentence, rest == rest.lowercased() else { return word }
        return word.lowercased()
    }

    /// Bar for replacing a Bangla-letter word with Apple's English one.
    static let englishInBanglaConfidence = 0.85

    /// Bar for using Apple's spelling of a word that sounds nearly the same.
    static let closeMatchConfidence = 0.45
    static let closeMatch = 0.75
    /// Bar for putting back an English word Whisper dropped (Apple's
    /// "client" was 0.47, "Design" 0.35 in a Bangla sentence; its made-up
    /// English for Bangla words sits lower: "Shake" 0.08, "Cole" 0.12).
    static let insertConfidence = 0.3

    private static func isLatinWord(_ word: String) -> Bool {
        word.unicodeScalars.contains { ("A"..."Z").contains($0) || ("a"..."z").contains($0) }
            && !word.unicodeScalars.contains { (0x0980...0x09FF).contains($0.value) }
    }

    /// Crude phonetic key shared by English spellings and romanized Bangla,
    /// so "may nem ij" and "My name is" compare by sound.
    static func key(_ word: String) -> String {
        var w = String(word.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) && $0.isASCII })
        for (a, b) in [("tion", "shon"), ("ph", "f"), ("sh", "s"), ("ch", "c"), ("th", "t"), ("dh", "d"),
                       ("bh", "b"), ("kh", "k"), ("gh", "g"), ("jh", "j"), ("ck", "k"), ("q", "k"), ("x", "ks"),
                       ("z", "j"), ("v", "b"), ("w", "o"), ("y", "i"), ("c", "k"), ("ee", "i"), ("oo", "u"),
                       ("e", "i"), ("a", "o")] {
            w = w.replacingOccurrences(of: a, with: b)
        }
        return w.reduce(into: "") { if $0.last != $1 { $0.append($1) } }
    }

    /// 1 − edit distance / longer length.
    static func similarity(_ a: String, _ b: String) -> Double {
        let a = Array(a), b = Array(b)
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        var prev = Array(0...b.count)
        for i in 1...a.count {
            var cur = [i]
            for j in 1...b.count {
                cur.append(min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1)))
            }
            prev = cur
        }
        return 1 - Double(prev[b.count]) / Double(max(a.count, b.count))
    }
}

// MARK: - Automatic mode merge

/// Automatic mode's merge of the two transcripts of one dictation.
///
/// The Bangla model (Indic-Transcribe-Flex) writes everything in Bangla
/// script, English included ("লেট মি চেক"). Apple's English model is sure of
/// the English it hears and unsure of the Bangla, for which it invents words
/// ("asobai" 0.10 for "আছো ভাই"). Lined up by sound, each stretch takes
/// whichever side heard it: Apple's English words where it was sure and they
/// sound like what the Bangla model wrote, the Bangla model's words elsewhere.
///
/// Measured on one speaker's 25 s English/Bangla/mixed recording: English at
/// 0.80–1.00 per word (a few 0.40–0.65), Bangla's invented English at
/// 0.03–0.42, with a handful of confident traps ("to become" 0.96/0.89 for
/// "তুমি কেমন", "shut" 0.91 for "সাথে") that sound unlike the Bangla. Those
/// are why a lone English word between Bangla ones needs a near-perfect match.
enum AutoMerge {
    struct Result { let text: String; let englishWords: Int; let totalWords: Int }

    static let minSimilarity = 0.4
    static let runConfidence = 0.4
    static let loneConfidence = 0.9
    static let loneSimilarity = 0.75
    /// Every run needs one word that clearly is English: sounds alike and
    /// Apple fairly sure. Two weak matches side by side are Bangla
    /// ("সাথে মিটিং" → "shut@0.91 meeting@0.41").
    static let anchorSimilarity = 0.75
    static let anchorConfidence = 0.6
    /// Growing a run into a neighbour Apple heard as English.
    static let growConfidence = 0.5
    /// Apple is unsure of a sentence's last word even in plain English
    /// ("last.@0.32" after nine words at 0.97 or more), so a last word that
    /// sounds like the Bangla model's needs only this beside English.
    static let lastWordConfidence = 0.25
    static let lastWordSimilarity = 0.6
    /// A word paired with several of Apple's needs every one of them fairly
    /// sure: "ক্লায়েন্টের" against "client@0.98 is@0.44" is not "client is".
    static let multiWordConfidence = 0.6

    /// Very common Bangla words, never replaced: the Bangla model writes
    /// them only for Bangla speech, and Apple sometimes hears English in them
    /// with confidence ("shut@0.71" for সাথে).
    static let banglaWords: Set<String> = [
        "আমি", "আমরা", "আমার", "আমাদের", "তুমি", "তোমার", "তোমরা", "আপনি", "আপনার", "সে", "তার", "তারা",
        "ও", "এ", "এই", "ওই", "সেই", "এটা", "ওটা", "সেটা", "কোনটা", "কেউ", "কিছু", "সব",
        "আছে", "আছি", "আছো", "আছেন", "ছিল", "ছিলাম", "হবে", "হয়", "হয়েছে", "হচ্ছে", "করবে", "করব", "করবো",
        "করো", "করেন", "করছি", "করছে", "যাবো", "যাব", "যাবে", "যাও", "যান", "আসবো", "আসব", "দাও", "দেন", "বলো", "বলেন",
        "না", "নাই", "নেই", "হ্যাঁ", "কি", "কী", "কেন", "কেমন", "কোথায়", "কখন", "কত", "কে",
        "আর", "এবং", "কিন্তু", "তাই", "তো", "যে", "যদি", "তাহলে", "মানে", "শুধু", "আরো", "আরও", "খুব", "অনেক",
        "সাথে", "সঙ্গে", "জন্য", "থেকে", "পরে", "আগে", "মধ্যে", "উপর", "নিচে", "কাছে",
        "আজ", "আজকে", "কাল", "কালকে", "এখন", "তখন", "সকালে", "বিকালে", "রাতে", "দিন",
        "ভাই", "আপু", "ভালো", "খারাপ", "কাজ", "বাসা", "বাড়ি", "অফিস", "অফিসে",
    ]

    /// Common English words as the Bangla model spells them. Used only to
    /// fill a gap next to English already found, where Apple misheard ("so I
    /// used to be late" for "সো আই উইল বি লেট"). Words that are also Bangla
    /// (আর, না, কি, তো, সে, যে) are left out.
    static let spelledEnglish: [String: String] = [
        "আই": "I", "মি": "me", "মাই": "my", "ইউ": "you", "উই": "we", "দে": "they", "হি": "he", "শি": "she",
        "ইট": "it", "ইটস": "it's", "দিস": "this", "দ্যাট": "that", "দ্য": "the", "অ্যান": "an",
        "ইজ": "is", "অ্যাম": "am", "এম": "am", "ওয়াজ": "was", "বি": "be", "বিন": "been",
        "হ্যাভ": "have", "হ্যাজ": "has", "উইল": "will", "উড": "would", "শুড": "should", "ক্যান": "can",
        "কুড": "could", "ডু": "do", "ডোন্ট": "don't", "নট": "not", "টু": "to", "অফ": "of", "অন": "on",
        "ইন": "in", "অ্যাট": "at", "ফর": "for", "উইথ": "with", "ফ্রম": "from", "বাই": "by",
        "অ্যান্ড": "and", "বাট": "but", "সো": "so", "ইফ": "if", "দেন": "then", "অ্যাজ": "as",
        "জাস্ট": "just", "অলসো": "also", "নাউ": "now", "হোয়াট": "what", "হাউ": "how", "হোয়েন": "when",
        "ওকে": "okay", "ইয়েস": "yes", "প্লিজ": "please", "থ্যাংক": "thank",
    ]

    /// `guess`: an English spelling for a romanized word (the system spell
    /// checker), used only for leftovers in an otherwise English dictation.
    static func apply(heard: String, apple: [AppleWord], realEnglish: Set<String>,
                      guess: (String) -> String? = { _ in nil }) -> Result {
        let h = heard.split(whereSeparator: \.isWhitespace).map(String.init)
        let n = h.count, m = apple.count
        guard n > 0, m > 0 else { return Result(text: heard, englishWords: 0, totalWords: n) }
        let hk = h.map { EnglishSpelling.key(BanglaRomanizer.apply(to: $0)) }
        let ak = apple.map { EnglishSpelling.key($0.text) }

        // Monotonic alignment by sound. Pairing one word with several costs
        // extra, so Apple's stray word beside a match ("morning. I") is skipped.
        struct Step { var i, j: Int; var span: (h: Int, a: Int, sim: Double)? }
        var cost = Array(repeating: Array(repeating: Double.infinity, count: m + 1), count: n + 1)
        var back = Array(repeating: Array(repeating: Step?.none, count: m + 1), count: n + 1)
        cost[0][0] = 0
        for i in 0...n {
            for j in 0...m where cost[i][j] < .infinity {
                func relax(_ ni: Int, _ nj: Int, _ c: Double, _ span: (Int, Int, Double)?) {
                    if cost[i][j] + c < cost[ni][nj] { cost[ni][nj] = cost[i][j] + c; back[ni][nj] = Step(i: i, j: j, span: span) }
                }
                if i < n { relax(i + 1, j, 0.6, nil) }
                if j < m { relax(i, j + 1, 0.6, nil) }
                for (hn, an) in [(1, 1), (2, 1), (1, 2), (3, 1), (1, 3)] where i + hn <= n && j + an <= m {
                    let s = EnglishSpelling.similarity(hk[i..<i + hn].joined(), ak[j..<j + an].joined())
                    let size = max(hn, an)
                    relax(i + hn, j + an, (1 - s) * Double(size) + 0.4 * Double(size - 1), (hn, an, s))
                }
            }
        }
        // One unit per heard word or group of heard words, in order; units
        // nothing on Apple's side lined up with have an empty range there.
        struct Unit { let h: Range<Int>; let a: Range<Int>; let sim: Double }
        var units: [Unit] = []
        var i = n, j = m
        while i > 0 || j > 0, let step = back[i][j] {
            if let span = step.span {
                units.append(Unit(h: step.i..<step.i + span.h, a: step.j..<step.j + span.a, sim: span.sim))
            } else if step.i < i {
                units.append(Unit(h: step.i..<i, a: step.j..<step.j, sim: 0))
            }
            i = step.i; j = step.j
        }
        units.reverse()

        func real(_ w: AppleWord) -> Bool {
            let bare = w.text.trimmingCharacters(in: .punctuationCharacters).lowercased()
            return realEnglish.contains(bare) || bare == "i" || bare == "a"
        }
        func conf(_ u: Unit) -> Double { apple[u.a].map(\.confidence).min() ?? 0 }
        func isBangla(_ u: Unit) -> Bool { u.h.contains { banglaWords.contains(strip(h[$0])) } }
        func appleSays(_ u: Unit, confidence: Double) -> Bool {
            guard !u.a.isEmpty, !isBangla(u), u.sim >= minSimilarity, apple[u.a].allSatisfy(real) else { return false }
            return conf(u) >= (u.a.count > 1 ? max(confidence, multiWordConfidence) : confidence)
        }
        /// Apple's sentence-final word, which it is unsure of even in English.
        func endsSentence(_ u: Unit) -> Bool {
            guard u.a.count == 1, let last = apple[u.a.lowerBound].text.last else { return false }
            return u.a.upperBound == m || ".?!".contains(last)
        }

        // 1. Candidates; 2. keep runs that hold a clear English word, and
        //    lone ones only when near-certain.
        let candidate = units.map { appleSays($0, confidence: runConfidence) }
        func anchor(_ k: Int) -> Bool { units[k].sim >= anchorSimilarity && conf(units[k]) >= anchorConfidence }
        var english = [String?](repeating: nil, count: units.count)
        var k = 0
        while k < units.count {
            guard candidate[k] else { k += 1; continue }
            var end = k
            while end + 1 < units.count, candidate[end + 1] { end += 1 }
            let run = k...end
            let keep = run.count > 1
                ? run.contains(where: anchor)
                : units[k].sim >= loneSimilarity && conf(units[k]) >= loneConfidence
            if keep { for r in run { english[r] = apple[units[r].a].map(\.text).joined(separator: " ") } }
            k = end + 1
        }
        // 3. Grow runs into neighbours Apple heard as English, or that are
        //    common English words spelled in Bangla letters.
        var grew = true
        while grew {
            grew = false
            for k in units.indices where english[k] == nil {
                let besideEnglish = (k > 0 && english[k - 1] != nil) || (k + 1 < units.count && english[k + 1] != nil)
                guard besideEnglish else { continue }
                let u = units[k]
                if appleSays(u, confidence: growConfidence)
                    || (endsSentence(u) && u.sim >= lastWordSimilarity && appleSays(u, confidence: lastWordConfidence)) {
                    english[k] = apple[u.a].map(\.text).joined(separator: " ")
                } else if u.h.allSatisfy({ spelledEnglish[strip(h[$0])] != nil }) {
                    english[k] = u.h.map { spelledEnglish[strip(h[$0])]! + trail(h[$0]) }.joined(separator: " ")
                } else { continue }
                grew = true
            }
        }

        // 4. Everything else English: a leftover is an English word Apple
        //    missed ("প্রপারলি" after "working."), spelled back from its sound.
        let leftovers = units.indices.filter { english[$0] == nil }
        if !leftovers.isEmpty, leftovers.count * 5 <= units.count, !leftovers.contains(where: { isBangla(units[$0]) }) {
            var spelled: [Int: String] = [:]
            for k in leftovers {
                let words = units[k].h.map { strip(h[$0]) }
                let guesses = words.map { spelledEnglish[$0] ?? guess(BanglaRomanizer.apply(to: $0)) }
                guard guesses.allSatisfy({ $0 != nil }) else { spelled = [:]; break }
                spelled[k] = zip(guesses, units[k].h).map { $0! + trail(h[$1]) }.joined(separator: " ")
            }
            for (k, word) in spelled { english[k] = word }
        }

        // 5. A closing "ওকে" after English is the English tag: "…, okay?".
        if let k = units.indices.last, english[k] == nil, english.contains(where: { $0 != nil }),
           units[k].h.count == 1, strip(h[units[k].h.lowerBound]) == "ওকে" {
            english[k] = "okay" + trail(h[units[k].h.lowerBound])
        }

        let englishCount = units.indices.filter { english[$0] != nil }.reduce(0) { $0 + units[$1].h.count }
        var out: [String] = []
        for (k, u) in units.enumerated() {
            if var word = english[k] {
                // The Bangla model's sentence end belongs to the sentence.
                let end = trail(h[u.h.upperBound - 1])
                if end.contains("।") { word = word.trimmingCharacters(in: .punctuationCharacters) + end }
                out.append(word)
            } else {
                out += h[u.h]
            }
        }
        // Apple's sentence end is not one when the sentence goes on in
        // lower case ("working. properly").
        for k in out.indices.dropLast() where out[k + 1].first?.isLowercase == true {
            while let last = out[k].last, ".?!".contains(last) { out[k].removeLast() }
        }
        if let first = out.first, let c = first.first, c.isLowercase { out[0] = c.uppercased() + first.dropFirst() }
        return Result(text: out.joined(separator: " "), englishWords: englishCount, totalWords: n)
    }

    private static func strip(_ w: String) -> String { w.trimmingCharacters(in: .punctuationCharacters.union(CharacterSet(charactersIn: "।"))) }
    private static func trail(_ w: String) -> String { String(w.reversed().prefix { ".,!?;:।".contains($0) }.reversed()) }
}

// MARK: - Banglish romanization

/// Turns Bangla script into the romanized Banglish people actually type
/// ("আমরা কালকে যাবো" → "amra kalke jabo"). Everything that is not Bangla
/// script — the English words Whisper already writes in English, digits,
/// punctuation — passes through untouched, so a code-switched sentence keeps
/// its English exactly as spoken.
///
/// Colloquial values rather than a scholarly transliteration: শ/ষ/স → sh,
/// য → j, অ → o. The inherent vowel is dropped where speech drops it: at the
/// end of a word, and between two syllables that already carry a vowel
/// ("kal-ke", not "kalake"; "kor-bo", not "karabo").
/// ponytail: rules plus a short exception list, not a lexicon — a loanword
/// Whisper spells in Bangla script comes out phonetic ("miting").
enum BanglaRomanizer {
    private static let virama: Unicode.Scalar = "\u{09CD}"

    private static let consonants: [Unicode.Scalar: String] = [
        "\u{0995}": "k", "\u{0996}": "kh", "\u{0997}": "g", "\u{0998}": "gh", "\u{0999}": "ng",
        "\u{099A}": "ch", "\u{099B}": "ch", "\u{099C}": "j", "\u{099D}": "jh", "\u{099E}": "n",
        "\u{099F}": "t", "\u{09A0}": "th", "\u{09A1}": "d", "\u{09A2}": "dh", "\u{09A3}": "n",
        "\u{09A4}": "t", "\u{09A5}": "th", "\u{09A6}": "d", "\u{09A7}": "dh", "\u{09A8}": "n",
        "\u{09AA}": "p", "\u{09AB}": "f", "\u{09AC}": "b", "\u{09AD}": "bh", "\u{09AE}": "m",
        "\u{09AF}": "j", "\u{09B0}": "r", "\u{09B2}": "l", "\u{09B6}": "sh", "\u{09B7}": "sh",
        "\u{09B8}": "sh", "\u{09B9}": "h", "\u{09DC}": "r", "\u{09DD}": "r", "\u{09DF}": "y",
        "\u{09CE}": "t",
    ]
    private static let independentVowels: [Unicode.Scalar: String] = [
        "\u{0985}": "o", "\u{0986}": "a", "\u{0987}": "i", "\u{0988}": "i", "\u{0989}": "u",
        "\u{098A}": "u", "\u{098B}": "ri", "\u{098F}": "e", "\u{0990}": "oi", "\u{0993}": "o",
        "\u{0994}": "ou",
    ]
    private static let vowelSigns: [Unicode.Scalar: String] = [
        "\u{09BE}": "a", "\u{09BF}": "i", "\u{09C0}": "i", "\u{09C1}": "u", "\u{09C2}": "u",
        "\u{09C3}": "ri", "\u{09C7}": "e", "\u{09C8}": "oi", "\u{09CB}": "o", "\u{09CC}": "ou",
    ]
    /// Anusvara and visarga voice the vowel before them; chandrabindu (nasal) is dropped.
    private static let modifiers: [Unicode.Scalar: String] = [
        "\u{0982}": "ng", "\u{0983}": "h", "\u{0981}": "",
    ]
    /// High-frequency words whose final vowel is spoken, which no simple
    /// schwa rule gets right.
    private static let exceptions: [String: String] = [
        "কেন": "keno", "কত": "koto", "এত": "eto", "যত": "joto", "তত": "toto",
        "মত": "moto", "বড়": "boro", "ছোট": "choto", "ভাল": "bhalo", "হ্যাঁ": "ha",
        // The -e / -er suffix rule keeps the stem's vowel (জীবনে "jibone");
        // these stems drop it in speech.
        "সামনে": "shamne", "সামনের": "shamner", "কেমনে": "kemne", "আপনে": "apne",
    ]

    private enum Vowel { case inherent, none, sign(String) }
    private enum Unit {
        case vowel(String)
        case consonant(sound: String, vowel: Vowel, joined: Bool)
        case modifier(String)
    }

    static func apply(to text: String) -> String {
        // Nukta forms arrive decomposed (NFC keeps them apart), so fold them first.
        let folded = text
            .replacingOccurrences(of: "\u{09AF}\u{09BC}", with: "\u{09DF}")
            .replacingOccurrences(of: "\u{09A1}\u{09BC}", with: "\u{09DC}")
            .replacingOccurrences(of: "\u{09A2}\u{09BC}", with: "\u{09DD}")
        guard folded.unicodeScalars.contains(where: isBangla) else { return text }

        var out = ""
        var word = String.UnicodeScalarView()
        func flush() {
            guard !word.isEmpty else { return }
            out += romanize(word: String(word))
            word.removeAll()
        }
        for scalar in folded.unicodeScalars {
            switch scalar.value {
            case 0x09E6...0x09EF: flush(); out.unicodeScalars.append(Unicode.Scalar(scalar.value - 0x09E6 + 0x30)!)
            case 0x0964, 0x0965: flush(); out += "."
            case 0x200C, 0x200D, 0x09BC: continue
            default:
                if isBangla(scalar) { word.append(scalar) } else { flush(); out.unicodeScalars.append(scalar) }
            }
        }
        flush()
        return out
    }

    /// The first-person future ("I'll go") is spoken -bo, but Whisper often
    /// writes it without its ো: যাব, দিব, করব. Read literally those come out
    /// "jab", "dib", "korob"; spelled with the ো they come out right. A list,
    /// not a shape rule: the same shapes are nouns and names that really end
    /// in a silent b (শিব, জীব, গজব, ভাব, and দেব, which is also "Dev").
    private static let futureStems: Set<String> = [
        "যাব", "দিব", "নিব", "নেব", "করব", "বলব", "খাব", "পাব", "দেখব", "শুনব", "আসব",
        "থাকব", "লিখব", "পড়ব", "রাখব", "ধরব", "ভাবব", "বসব", "উঠব", "খেলব", "কিনব",
        "বুঝব", "জানব", "চিনব", "ফেলব", "পারব", "শিখব", "বানাব", "পাঠাব", "দেখাব",
        "চালাব", "ঘুমাব", "হাঁটব", "ছাড়ব", "মারব", "চাইব", "খুঁজব", "নামব", "হাসব",
    ]

    private static func futureWithoutO(_ word: String) -> String? {
        futureStems.contains(word) ? word + "\u{09CB}" : nil
    }

    private static func isBangla(_ s: Unicode.Scalar) -> Bool { (0x0980...0x09FF).contains(s.value) }

    private static func romanize(word: String) -> String {
        if let known = exceptions[word] { return known }
        if let future = futureWithoutO(word) { return romanize(word: future) }

        // Pass 1: letters into units.
        var units: [Unit] = []
        var afterVirama = false
        let scalars = Array(word.unicodeScalars)
        for (i, s) in scalars.enumerated() {
            if var sound = consonants[s] {
                var joined = false
                if afterVirama, case .consonant(let prev, _, _)? = units.last {
                    joined = true
                    let clusterStartsWord = units.count == 1
                    switch s {
                    case "\u{09B7}" where prev == "k":                  // ক্ষ
                        units[units.count - 1] = .consonant(sound: "kh", vowel: .none, joined: false)
                        units.append(.consonant(sound: "", vowel: .inherent, joined: true))
                        afterVirama = false
                        continue
                    case "\u{09AF}":                                     // ya-phala
                        let next = i + 1 < scalars.count ? scalars[i + 1] : nil
                        // Word-initial with no vowel sign it is spoken "e" (æ):
                        // ব্যবসা "bebsha", ব্যস্ত "besto".
                        if clusterStartsWord, next.map({ vowelSigns[$0] == nil && $0 != virama }) ?? true {
                            units.append(.consonant(sound: "", vowel: .sign("e"), joined: true))
                            afterVirama = false
                            continue
                        }
                        let nextIsAa = next == "\u{09BE}"
                        sound = clusterStartsWord ? (nextIsAa ? "" : "y") : (prev.count == 1 ? prev : "")
                    case "\u{09AC}":                                     // ba-phala
                        sound = clusterStartsWord ? "" : (prev.count == 1 ? prev : "")
                    default: break
                    }
                }
                // স before a virama starts a cluster ("school", "rasta"): plain s.
                if s == "\u{09B8}", i + 1 < scalars.count, scalars[i + 1] == virama { sound = "s" }
                units.append(.consonant(sound: sound, vowel: s == "\u{09CE}" ? .none : .inherent, joined: joined))
                afterVirama = false
            } else if s == virama {
                if case .consonant(let sound, _, let joined)? = units.last {
                    units[units.count - 1] = .consonant(sound: sound, vowel: .none, joined: joined)
                }
                afterVirama = true
            } else if let sign = vowelSigns[s] {
                if case .consonant(let sound, _, let joined)? = units.last {
                    units[units.count - 1] = .consonant(sound: sound, vowel: .sign(sign), joined: joined)
                } else {
                    units.append(.vowel(sign))
                }
                afterVirama = false
            } else if let vowel = independentVowels[s] {
                units.append(.vowel(vowel)); afterVirama = false
            } else if let mod = modifiers[s] {
                units.append(.modifier(mod)); afterVirama = false
            }
        }

        // Pass 2: decide each inherent vowel and render.
        let letterIndices = units.indices.filter { if case .modifier = units[$0] { return false }; return true }
        var out = ""
        var previousVoiced = false
        for (position, index) in letterIndices.enumerated() {
            let modifierFollows: Bool = {
                guard index + 1 < units.count, case .modifier(let m) = units[index + 1] else { return false }
                return !m.isEmpty
            }()
            switch units[index] {
            case .vowel(let v):
                out += v; previousVoiced = true
            case .consonant(let sound, .sign(let v), _):
                out += sound + v; previousVoiced = true
            case .consonant(let sound, .none, _):
                out += sound; previousVoiced = false
            case .consonant(let sound, .inherent, let joined):
                let isLast = position == letterIndices.count - 1
                let next: (sound: String, sign: String)? = {
                    guard !isLast, case .consonant(let s, .sign(let v), false) = units[letterIndices[position + 1]] else { return nil }
                    return (s, v)
                }()
                let nextHasSign = next != nil
                // Dropping the vowel would fuse with a following h into a
                // digraph that reads as another letter: ব্যবহার "bebohar", not "bebhar".
                let wouldFormDigraph = ["k", "g", "j", "t", "d", "p", "b", "s"].contains(sound)
                    && next?.sound.hasPrefix("h") == true
                // A vowel suffix -e / -er on a consonant-final stem keeps the
                // stem's last vowel: জীবনে "jibone", শহরে "shohore", সময়ের "shomoyer".
                // Only after n/r/m/y/j (and d for bare -e): -te, -le, -ke, -be,
                // -che, -der are consonant suffixes on a bare stem ("bolte",
                // "korle", "kalke", "korbe", "lokder").
                let vowelSuffixFollows: Bool = {
                    guard let next, next.sign == "e", ["n", "r", "m", "y", "j", "d"].contains(next.sound) else { return false }
                    let rest = letterIndices.count - position - 2
                    if rest == 0 { return true }
                    guard rest == 1 else { return false }
                    switch units[letterIndices[position + 2]] {
                    case .consonant("r", .inherent, _): return next.sound != "d"   // -er, but not plural -der
                    case .vowel: return true                                       // emphatic -eo / -ei
                    default: return false
                    }
                }()
                let voiced: Bool
                if modifierFollows || letterIndices.count == 1 || wouldFormDigraph || vowelSuffixFollows {
                    voiced = true
                } else if isLast {
                    voiced = joined                     // "shob-do", "jach-cho"; else silent
                } else if position == 0 {
                    voiced = true
                } else {
                    voiced = !(previousVoiced && nextHasSign && !joined)
                }
                out += sound + (voiced ? "o" : "")
                previousVoiced = voiced
            case .modifier:
                break
            }
            if index + 1 < units.count, case .modifier(let m) = units[index + 1] { out += m }
        }
        return out
    }
}
