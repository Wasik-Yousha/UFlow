import AppKit
import CoreML
import CryptoKit
import Foundation
import whisper

/// On-device Whisper for the Bangla modes. Apple's speech stack ships no
/// Bengali model at all, so Bangla runs on whisper.cpp (vendored:
/// YouFlow/Vendor, build b5130). Not streaming: the recording is transcribed
/// once, when the key is released. English utterances never need it — Apple's
/// model writes those (see SpeechEngine.route).
///
/// Models were chosen by benchmark (FLEURS bn 150 clips, MUCS 2021
/// Bengali-English code-mixed 150 clips, M4 Pro), against the stock
/// large-v3-turbo this replaced (FLEURS 65% WER, code-mixed 102%):
/// - Bangla only: Bengali.AI 2023 winner (whisper-medium) — FLEURS 7.4% WER.
///   Writes English words in Bangla script, which that mode wants.
/// - English + Bangla / Banglish: the same model fine-tuned on code-switched
///   speech — code-mixed 35% WER, the only one that keeps English words in
///   English letters mid-sentence (pure Bangla 15% WER: the price of that).
///
/// Decode settings, also measured:
/// - language forced to Bengali; beam search; no timestamps (Indic fine-tunes
///   never trained timestamp tokens).
/// - no initial prompt: the code-mixed style prompt raised the code-switch
///   model's code-mixed WER 35% → 40%.
/// - suppress_nst off: these models' custom vocabulary would lose its space.
/// - beam 3, no temperature retries: measured as accurate as beam 5 with
///   retries and 20–40% faster (see `decode`). Invented text is handled by the
///   silence gate, logprob/no-speech segment dropping and `WhisperOutputFilter`
///   (loops, non-speech tags, prompt echo).
///
/// All whisper calls run on one serial queue: the context is not thread-safe,
/// and a 1–3 s blocking decode must not sit on a Swift concurrency thread.
///
/// Memory: the model (~600 MB resident) is freed after `idleUnloadDelay`, or
/// at once when the user switches modes, and reloaded on the next key-down
/// while the user is still speaking.
final class WhisperEngine: BanglaRecognizer, @unchecked Sendable {
    /// The fine-tunes were trained on short clips; longer audio goes in pieces.
    let maxPieceSeconds = WhisperChunker.maxPiece

    static let sampleRate: Double = 16_000

    struct Model: Sendable {
        let file: String
        let url: URL
        let sha256: String
        let bytes: Int64
        /// Fastest beam with no measured accuracy loss for this model (1 = greedy).
        let beamSize: Int32

        static let bangla = Model(
            file: "ggml-bengali-whisper-medium-q6_k.bin",
            url: URL(string: "https://huggingface.co/SayedShaun/bengali-whisper-medium-ggml/resolve/main/ggml-model-q6_k.bin")!,
            sha256: "608e8eafd47c523b4a535c6c4ac3bc1c7a8441aedad37a3460be850d26919b13",
            bytes: 639_896_719,
            // Greedy matched beam 5 + retries (FLEURS 5.6% both) at half the
            // median time; the slowest 10% went 7.5 s → 1.2 s.
            beamSize: 1)

        /// kayees/whisper-medium-bn-en-cs (Apache-2.0), converted to ggml and
        /// quantized to q5_0 for UFlow — no public ggml build existed. q8_0
        /// scored within 0.4 WER points at 290 MB more.
        static let banglish = Model(
            file: "ggml-whisper-medium-bn-en-cs-q5_0.bin",
            url: URL(string: "https://github.com/Wasik-Yousha/UFlow/releases/download/models-v1/ggml-whisper-medium-bn-en-cs-q5_0.bin")!,
            sha256: "f559b0c997621a6212532525d90994bce82d5dba69c447df4a72bdd8961563b5",
            bytes: 539_257_671,
            // Beam 3: same accuracy as beam 5 + retries (Bangla 15.5 vs 15.4%,
            // code-mixed 34.5 vs 34.8%); greedy cost 0.8 points on Bangla.
            beamSize: 3)
    }

    /// ponytail: fixed at the Handy/OpenWhispr default; make it a setting if
    /// someone wants the model pinned in memory.
    private static let idleUnloadDelay: TimeInterval = MemoryTier.isSmall ? 90 : 5 * 60

    private let model: Model
    private var modelFile: URL {
        Store.directory.appendingPathComponent("models", isDirectory: true).appendingPathComponent(model.file)
    }

    init(model: Model) {
        self.model = model
        // A model still loaded at exit crashes the process on the way out:
        // ggml's Metal device is a static that asserts all its buffers are
        // gone when it is destroyed (GGML_ASSERT rsets count == 0). Free it
        // first, synchronously — termination does not wait for async work.
        // Seen on every `--transcribe` run, and on quitting within the idle
        // window after a Bangla dictation.
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: nil
        ) { [weak self] _ in self?.freeNow() }
    }

    /// Frees the model before returning. A decode in progress is told to
    /// stop first, so quitting waits for whisper to notice, not for the
    /// whole transcription.
    func freeNow() {
        lock.withLock { inFlight.forEach { $0.set() } }
        queue.sync {
            idleUnload?.cancel()
            guard let context else { return }
            whisper_free(context)
            self.context = nil
        }
    }

    private let queue = DispatchQueue(label: "com.youflow.whisper", qos: .userInitiated)
    private var context: OpaquePointer?         // queue-confined
    private var idleUnload: DispatchWorkItem?   // queue-confined
    private let lock = NSLock()
    /// Abort flags of decodes queued or running, so quitting can stop them.
    private var inFlight: [AbortFlag] = []
    private var preparing: Task<Void, Error>?
    private var installed = false

    /// Speed on any Apple Silicon Mac (M1 GPUs are ~3–4x slower than M4 Pro):
    /// a beam-search model (the code-switch one) drops to greedy for good once
    /// two real dictations in a row decode slower than 0.3x their length.
    /// Greedy there is ~20% faster again, code-mixed WER unchanged (34.4 vs
    /// 34.5%), pure Bangla ~0.7 points worse. Queue-confined.
    /// ponytail: one-way switch per launch; add a way back if a Mac that was
    /// only briefly loaded should regain beam search.
    private var greedy = false
    private var slowDecodes = 0
    #if DEBUG
    /// UFLOW_SLOW_RTF=0.01 makes this Mac count as slow, to exercise the switch.
    private static let slowRealTimeFactor = ProcessInfo.processInfo.environment["UFLOW_SLOW_RTF"].flatMap(Double.init) ?? 0.3
    #else
    private static let slowRealTimeFactor = 0.3
    #endif

    /// The model is downloaded, verified and has loaded once. It may be
    /// unloaded right now; `decode` reloads it on demand.
    var isReady: Bool { lock.withLock { installed } }

    // MARK: - Preparation

    /// Downloads (once) and verifies the model, loads it, and runs a silent
    /// warm-up so Metal compiles its shaders now — ~15 s the first time on
    /// this machine — rather than on the user's first dictation. Concurrent
    /// callers share one preparation.
    func prepare(progress: (@Sendable (Double) -> Void)?) async throws {
        let task = lock.withLock {
            if let running = preparing { return running }
            let task = Task { try await self.load(progress: progress) }
            preparing = task
            return task
        }
        do {
            try await task.value
        } catch {
            // A failed attempt (offline, bad download) must be retryable.
            lock.withLock { if preparing == task { preparing = nil } }
            throw error
        }
    }

    private func load(progress: (@Sendable (Double) -> Void)?) async throws {
        let file = modelFile
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int64) ?? nil
        if size != model.bytes {
            try await download(to: file, progress: progress)
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                guard self.loadContext() else {
                    continuation.resume(throwing: SpeechEngineError.analysisFailed("Whisper model failed to load"))
                    return
                }
                _ = self.decode([Float](repeating: 0, count: Int(Self.sampleRate)))
                continuation.resume()
            }
        }
        lock.withLock { installed = true }
        Log.speech.info("Whisper model loaded and warmed")
    }

    /// Reloads an idle-unloaded model while the user is still speaking, so
    /// the release doesn't wait on it. Cheap no-op when it is loaded.
    func preload() {
        // Rescheduled here too: an accidental tap or a silent clip never
        // reaches decode, and the model must still go after the idle delay.
        queue.async { if self.loadContext() { self.scheduleIdleUnload() } }
    }

    /// Queue-confined. Loads the model unless it already is, and holds off
    /// the idle unload while it is in use.
    private func loadContext() -> Bool {
        idleUnload?.cancel()
        if context != nil { return true }
        // whisper.cpp logs every layer to stderr; nothing there is for the user.
        whisper_log_set({ _, _, _ in }, nil)
        var params = whisper_context_default_params()
        params.use_gpu = true
        params.flash_attn = true
        context = whisper_init_from_file_with_params(modelFile.path, params)
        if context == nil {
            Log.speech.error("Whisper model failed to load")
            // The file was deleted after setup: make the next prepare fetch it
            // again instead of reporting ready and typing nothing.
            if !FileManager.default.fileExists(atPath: modelFile.path) {
                lock.withLock { installed = false; preparing = nil }
            }
        }
        return context != nil
    }

    /// Queue-confined. Frees the model after a quiet spell; any later
    /// queue work (preload, decode) cancels it first.
    private func scheduleIdleUnload() {
        idleUnload?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, let context = self.context else { return }
            whisper_free(context)
            self.context = nil
            Log.speech.info("Whisper model unloaded after idle")
        }
        idleUnload = item
        queue.asyncAfter(deadline: .now() + Self.idleUnloadDelay, execute: item)
    }

    // MARK: - Transcription

    /// Transcribes 16 kHz mono samples. Returns Whisper's raw text in Bangla
    /// script (English letters too, for the code-switch model) — romanizing
    /// is the caller's job.
    /// Cancelling the calling task stops the decode — before it starts if it
    /// is still queued, mid-decode otherwise — so a transcript nobody will
    /// use (Apple already wrote the English) can't hold up the next one.
    func transcribe(_ samples: [Float]) async -> String {
        let abort = AbortFlag()
        lock.withLock { inFlight.append(abort) }
        defer { lock.withLock { inFlight.removeAll { $0 === abort } } }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                queue.async { continuation.resume(returning: self.decode(samples, abort: abort, timed: true)) }
            }
        } onCancel: {
            abort.set()
        }
    }

    /// Frees the model now (mode switch) instead of after the idle delay.
    func unload() {
        queue.async {
            self.idleUnload?.cancel()
            guard let context = self.context else { return }
            whisper_free(context)
            self.context = nil
        }
    }

    /// Queue-confined.
    private func decode(_ samples: [Float], abort: AbortFlag = AbortFlag(), timed: Bool = false) -> String {
        guard !abort.isSet else { return "" }
        guard loadContext(), let context else { return "" }
        defer { scheduleIdleUnload() }
        let started = ContinuousClock.now
        // No temperature retries: they never improved accuracy here and made
        // the slowest dictations several seconds slower.
        let useGreedy = greedy || model.beamSize <= 1
        var params = whisper_full_default_params(useGreedy ? WHISPER_SAMPLING_GREEDY : WHISPER_SAMPLING_BEAM_SEARCH)
        params.beam_search.beam_size = model.beamSize
        params.greedy.best_of = 1
        params.temperature_inc = 0
        params.no_timestamps = true
        params.no_context = true
        params.suppress_nst = false
        params.logprob_thold = -1.25   // with no_speech_thold, drops silent segments
        params.n_threads = 4
        params.print_progress = false
        params.print_realtime = false
        params.print_timestamps = false
        params.print_special = false
        // `abort` outlives the call: this frame holds it until whisper_full returns.
        params.abort_callback = { data in Unmanaged<AbortFlag>.fromOpaque(data!).takeUnretainedValue().isSet }
        params.abort_callback_user_data = Unmanaged.passUnretained(abort).toOpaque()

        let status: Int32 = "bn".withCString { language in
            params.language = language
            return samples.withUnsafeBufferPointer {
                whisper_full(context, params, $0.baseAddress, Int32($0.count))
            }
        }
        guard status == 0, !abort.isSet else {
            if !abort.isSet { Log.speech.error("Whisper decode failed (\(status, privacy: .public))") }
            return ""
        }
        // Segment texts are byte runs that can split a Bangla character, so
        // join the bytes first and decode once; a stray invalid byte becomes
        // U+FFFD, which the filter drops.
        var bytes: [UInt8] = []
        var noSpeech: Float = 0
        for segment in 0..<whisper_full_n_segments(context) {
            noSpeech = max(noSpeech, whisper_full_get_segment_no_speech_prob(context, segment))
            let text = whisper_full_get_segment_text(context, segment)!
            bytes += UnsafeBufferPointer(start: UnsafeRawPointer(text).assumingMemoryBound(to: UInt8.self),
                                         count: strlen(text))
        }
        let raw = String(decoding: bytes, as: UTF8.self)
        let ms = Int((ContinuousClock.now - started) / .milliseconds(1))
        Log.speech.info("Whisper decode: \(ms, privacy: .public) ms for \(samples.count / 16, privacy: .public) ms of audio")
        // Clips under 3 s are dominated by the fixed 30 s encoder pass, so
        // only longer ones say anything about this Mac's speed.
        let audioMs = samples.count / 16
        if timed, !greedy, model.beamSize > 1, audioMs >= 3000 {
            slowDecodes = Double(ms) > Double(audioMs) * Self.slowRealTimeFactor ? slowDecodes + 1 : 0
            if slowDecodes >= 2 {
                greedy = true
                Log.speech.notice("Whisper is slow on this Mac — switching to greedy decoding")
            }
        }
        return WhisperOutputFilter.apply(to: raw, prompt: "", noSpeech: noSpeech)
    }

    // MARK: - Download

    private func download(to destination: URL, progress: (@Sendable (Double) -> Void)?) async throws {
        Log.speech.info("Downloading Whisper model")
        let downloaded = try await ModelDownload(progress: progress).run(model.url)
        defer { try? FileManager.default.removeItem(at: downloaded) }

        // A truncated or corrupted file would load as garbage or crash
        // whisper.cpp, so nothing is installed unless it matches exactly.
        guard try Self.sha256(of: downloaded) == model.sha256 else {
            throw SpeechEngineError.analysisFailed("Whisper model download was corrupted — try again")
        }
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        _ = try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: downloaded, to: destination)
        Log.speech.info("Whisper model installed")
    }

    static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        // One pool per chunk: FileHandle's Data is autoreleased, and without
        // this the whole model stays resident until the loop ends (~600 MB
        // peak; the same pattern measured 4.6 GB on the clean-up model).
        while try autoreleasepool(invoking: {
            guard let chunk = try handle.read(upToCount: 8 << 20), !chunk.isEmpty else { return false }
            hasher.update(data: chunk)
            return true
        }) {}
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// One file download with progress. URLSession's async `download` reports no
/// progress, so this is the delegate form wrapped in a continuation.
///
/// Survives a bad connection: the Bangla encoder alone is 800 MB, and a single
/// stall (no data for `stallTimeout`) used to throw the whole download away,
/// so on a slow or flaky line it never finished. A failed attempt now resumes
/// from where it stopped, up to `maxAttempts` times.
private final class ModelDownload: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let progress: (@Sendable (Double) -> Void)?
    private var continuation: CheckedContinuation<URL, Error>?
    private var resumeData: Data?

    private static let maxAttempts = 8
    private static let stallTimeout: TimeInterval = 60

    init(progress: (@Sendable (Double) -> Void)?) { self.progress = progress }

    func run(_ url: URL) async throws -> URL {
        var attempt = 1
        while true {
            do {
                return try await once(url)
            } catch {
                let resumable = resumeData != nil
                guard !(error is CancellationError), Self.isTransient(error) else { throw error }
                guard attempt < Self.maxAttempts else {
                    // Out of retries on a network error: say so plainly; the
                    // app resumes the download once the Mac is back online.
                    throw SpeechEngineError.offline
                }
                Log.speech.warning("Model download interrupted (attempt \(attempt, privacy: .public)): \(error.localizedDescription, privacy: .public) — \(resumable ? "resuming" : "retrying", privacy: .public)")
                try await Task.sleep(for: .seconds(min(2 * attempt, 15)))
                attempt += 1
            }
        }
    }

    private func once(_ url: URL) async throws -> URL {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = Self.stallTimeout
        config.timeoutIntervalForResource = 6 * 60 * 60
        // Fail fast when offline instead of waiting silently (with a 6 h
        // resource timeout that looked like a download stuck at 0%); the
        // retries above and the app's reconnect watcher cover the rest.
        config.waitsForConnectivity = false
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        return try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            let task = resumeData.map { session.downloadTask(withResumeData: $0) } ?? session.downloadTask(with: url)
            resumeData = nil
            task.resume()
        }
    }

    /// Network trouble worth another try; a bad HTTP status or a full disk is not.
    private static func isTransient(_ error: Error) -> Bool {
        let error = error as NSError
        guard error.domain == NSURLErrorDomain else { return false }
        return ![NSURLErrorCancelled, NSURLErrorBadURL, NSURLErrorUnsupportedURL,
                 NSURLErrorCannotCreateFile, NSURLErrorCannotWriteToFile].contains(error.code)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData _: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        progress?(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // The system deletes `location` when this returns, so move it now.
        let kept = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        do {
            if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                throw SpeechEngineError.analysisFailed("Model download failed (HTTP \(http.statusCode))")
            }
            try FileManager.default.moveItem(at: location, to: kept)
            continuation?.resume(returning: kept)
        } catch {
            continuation?.resume(throwing: error)
        }
        continuation = nil
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        resumeData = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        continuation?.resume(throwing: error)
        continuation = nil
    }
}

/// Set from any thread to stop one decode; read by whisper.cpp between steps.
final class AbortFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}


// MARK: - Common interface

/// One on-device Bangla recognizer. `SpeechEngine` holds whichever suits the
/// mode and the Mac: Whisper (any macOS) or Indic-Transcribe-Flex (macOS 15+).
protocol BanglaRecognizer: AnyObject, Sendable {
    /// Downloaded, verified and loaded once; may be idle-unloaded right now.
    var isReady: Bool { get }
    /// Longest stretch of audio one decode takes; longer audio is cut at pauses.
    var maxPieceSeconds: Double { get }
    func prepare(progress: (@Sendable (Double) -> Void)?) async throws
    /// Loads while the user is still speaking; cheap no-op when loaded.
    func preload()
    func unload()
    /// 16 kHz mono in, raw text in Bangla script out ("" for nothing heard).
    /// Cancelling the calling task stops the decode.
    func transcribe(_ samples: [Float]) async -> String
}

// MARK: - Indic-Transcribe-Flex

/// Bangla speech recognition with Indic-Transcribe-Flex (Bodhan AI / AI4Bharat,
/// a 1.2B Canary fine-tune) through CoreML: a mel front-end, a FastConformer
/// encoder (on the Neural Engine) and a Transformer decoder with a CoreML
/// State KV cache (GPU), int8 weights, ~1 GB resident.
///
/// Chosen by measurement on a real 55 s Bangladeshi voice note against
/// Gemini's transcript: character error 5.2%, against 17.8% for the
/// Bengali.AI Whisper it replaces and 9.9% for Hishab's Titu (which also
/// turned the first 5–10 s of short clips into junk). 0.5 s for a 3 s clip,
/// ~3.3 s per 30 s piece on M4 Pro.
///
/// Every piece is exactly 30 s (padded with silence; the true length goes in
/// `sample_lens`), as the model was trained. Needs macOS 15 (CoreML State).
///
/// Licence: Indic Open Model License v1.0 — free on-device use with the
/// attribution "Built with Indic-Transcribe-Flex from Bodhan AI / AI4Bharat."
/// (shown in Settings); the licence text is downloaded alongside the model.
@available(macOS 15, *)
final class FlexEngine: BanglaRecognizer, @unchecked Sendable {
    static let attribution = "Built with Indic-Transcribe-Flex from Bodhan AI / AI4Bharat."
    /// Pinned to one commit, so the files and their checksums never move.
    static let base = "https://huggingface.co/sookie90/indic-transcribe-flex-coreml/resolve/c7bf7a566a555083466399b0c9072db2202486a1/int8/"

    struct File {
        let path: String
        let bytes: Int64
        let sha256: String?
    }

    static let files: [File] = [
        File(path: "indic_flex_preprocessor.mlpackage/Manifest.json", bytes: 617, sha256: nil),
        File(path: "indic_flex_preprocessor.mlpackage/Data/com.apple.CoreML/model.mlmodel", bytes: 13_672,
             sha256: "bdb71d635bbf9e348294fe4f2c135f7057e6623f732526ffb75b6ac7c241d19e"),
        File(path: "indic_flex_preprocessor.mlpackage/Data/com.apple.CoreML/weights/weight.bin", bytes: 2_733_184,
             sha256: "286782d4067ee1f548db154356e797c39c75fcba0fac571d3858f7493b4e156a"),
        File(path: "indic_flex_encoder.mlpackage/Manifest.json", bytes: 617, sha256: nil),
        File(path: "indic_flex_encoder.mlpackage/Data/com.apple.CoreML/model.mlmodel", bytes: 872_548,
             sha256: "1e7eac793c4b06f9262c8cf4554a195bf38085ffcd957c87e961eaf48aae398d"),
        File(path: "indic_flex_encoder.mlpackage/Data/com.apple.CoreML/weights/weight.bin", bytes: 804_291_072,
             sha256: "7b245b15dc784fcfae7c2653963ce29e04d00e82121a3ee2e6755d2ab4e8184b"),
        File(path: "indic_flex_decoder_stateful.mlpackage/Manifest.json", bytes: 617, sha256: nil),
        File(path: "indic_flex_decoder_stateful.mlpackage/Data/com.apple.CoreML/model.mlmodel", bytes: 589_695,
             sha256: "4cf5dfd9b83e6569f2c116fd4b01721a0b2ba2cd06976e69a37d12ed622faef5"),
        File(path: "indic_flex_decoder_stateful.mlpackage/Data/com.apple.CoreML/weights/weight.bin", bytes: 412_693_088,
             sha256: "62e6555828e5f985c97ef70dcd7380c16d88380bad669388ca2e99c7f0673779"),
        File(path: "vocab.json", bytes: 86_885, sha256: nil),
        File(path: "tokenizer_config.json", bytes: 1_552, sha256: nil),
        File(path: "Indic_Open_Model_License.md", bytes: 25_546, sha256: nil),
    ]
    static var downloadBytes: Int64 { files.reduce(0) { $0 + $1.bytes } }

    let maxPieceSeconds = 29.5
    private static let chunkSamples = 480_000
    private static let encoderFrames = 3001, encoderStates = 376, cacheLength = 320
    private static let maxTokens = 300
    private static let negative: Float = -1e4
    private static let idleUnloadDelay: TimeInterval = MemoryTier.isSmall ? 90 : 5 * 60

    private var directory: URL {
        Store.directory.appendingPathComponent("models/indic-transcribe-flex-int8", isDirectory: true)
    }

    private struct Models {
        let pre: MLModel, enc: MLModel, dec: MLModel
        let vocab: [String]
        let prompt: [Int32]
        let eos: Int
    }

    private let queue = DispatchQueue(label: "com.youflow.flex", qos: .userInitiated)
    private var models: Models?                  // queue-confined
    private var idleUnload: DispatchWorkItem?    // queue-confined
    private let lock = NSLock()
    private var preparing: Task<Void, Error>?
    private var installed = false

    var isReady: Bool { lock.withLock { installed } }

    // MARK: Preparation

    func prepare(progress: (@Sendable (Double) -> Void)?) async throws {
        let task = lock.withLock {
            if let running = preparing { return running }
            let task = Task { try await self.install(progress: progress) }
            preparing = task
            return task
        }
        do {
            try await task.value
        } catch {
            lock.withLock { if preparing == task { preparing = nil } }
            throw error
        }
    }

    private func install(progress: (@Sendable (Double) -> Void)?) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        // Download what is missing or the wrong size; progress is by bytes over all files.
        let missing = Self.files.filter { file in
            let size = (try? fm.attributesOfItem(atPath: directory.appendingPathComponent(file.path).path)[.size] as? Int64) ?? nil
            return size != file.bytes
        }
        let total = Double(missing.reduce(0) { $0 + $1.bytes })
        var done = 0.0
        for file in missing {
            let base = done
            let downloaded = try await ModelDownload(progress: { fraction in
                progress?((base + fraction * Double(file.bytes)) / max(total, 1))
            }).run(URL(string: Self.base + file.path)!)
            defer { try? fm.removeItem(at: downloaded) }
            let size = (try? fm.attributesOfItem(atPath: downloaded.path)[.size] as? Int64) ?? nil
            guard size == file.bytes, try file.sha256.map({ try WhisperEngine.sha256(of: downloaded) == $0 }) ?? true else {
                throw SpeechEngineError.analysisFailed("Bangla model download was corrupted — try again")
            }
            let target = directory.appendingPathComponent(file.path)
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            _ = try? fm.removeItem(at: target)
            try fm.moveItem(at: downloaded, to: target)
            done += Double(file.bytes)
        }
        if !missing.isEmpty { Log.speech.info("Bangla model (Indic-Transcribe-Flex) downloaded") }

        // Compile each package once; the compiled form is kept beside it.
        for name in ["indic_flex_preprocessor", "indic_flex_encoder", "indic_flex_decoder_stateful"] {
            let compiled = directory.appendingPathComponent("\(name).mlmodelc")
            guard !fm.fileExists(atPath: compiled.path) else { continue }
            let temp = try await MLModel.compileModel(at: directory.appendingPathComponent("\(name).mlpackage"))
            _ = try? fm.removeItem(at: compiled)
            try fm.moveItem(at: temp, to: compiled)
            Log.speech.info("Compiled \(name, privacy: .public)")
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                do {
                    try self.loadModels()
                    _ = try self.decode([Float](repeating: 0, count: 16_000), abort: AbortFlag())
                    self.scheduleIdleUnload()
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
        lock.withLock { installed = true }
        Log.speech.info("Bangla model (Indic-Transcribe-Flex) loaded and warmed")
    }

    /// Queue-confined.
    private func loadModels() throws {
        idleUnload?.cancel()
        guard models == nil else { return }
        let config = MLModelConfiguration()
        config.computeUnits = .all
        func load(_ name: String) throws -> MLModel {
            try MLModel(contentsOf: directory.appendingPathComponent("\(name).mlmodelc"), configuration: config)
        }
        let vocab = try JSONDecoder().decode([String].self, from: Data(contentsOf: directory.appendingPathComponent("vocab.json")))
        struct Tokenizer: Decodable {
            let prompt_ids_by_lang: [String: [Int32]]
            let eos_id: Int
        }
        let tok = try JSONDecoder().decode(Tokenizer.self, from: Data(contentsOf: directory.appendingPathComponent("tokenizer_config.json")))
        guard let prompt = tok.prompt_ids_by_lang["bn"] else { throw SpeechEngineError.localeUnsupported }
        models = Models(pre: try load("indic_flex_preprocessor"), enc: try load("indic_flex_encoder"),
                        dec: try load("indic_flex_decoder_stateful"), vocab: vocab, prompt: prompt, eos: tok.eos_id)
    }

    func preload() {
        queue.async {
            do { try self.loadModels(); self.scheduleIdleUnload() } catch {
                Log.speech.error("Bangla model failed to load: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func unload() {
        queue.async { self.idleUnload?.cancel(); self.models = nil }
    }

    /// Queue-confined.
    private func scheduleIdleUnload() {
        idleUnload?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.models != nil else { return }
            self.models = nil
            Log.speech.info("Bangla model unloaded after idle")
        }
        idleUnload = item
        queue.asyncAfter(deadline: .now() + Self.idleUnloadDelay, execute: item)
    }

    // MARK: Transcription

    func transcribe(_ samples: [Float]) async -> String {
        let abort = AbortFlag()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                queue.async {
                    defer { self.scheduleIdleUnload() }
                    do {
                        try self.loadModels()
                        let started = ContinuousClock.now
                        let text = try self.decode(samples, abort: abort)
                        let ms = Int((ContinuousClock.now - started) / .milliseconds(1))
                        Log.speech.info("Flex decode: \(ms, privacy: .public) ms for \(samples.count / 16, privacy: .public) ms of audio")
                        continuation.resume(returning: WhisperOutputFilter.apply(to: text, prompt: ""))
                    } catch {
                        Log.speech.error("Flex decode failed: \(error.localizedDescription, privacy: .public)")
                        continuation.resume(returning: "")
                    }
                }
            }
        } onCancel: {
            abort.set()
        }
    }

    /// Queue-confined. One piece of at most 30 s.
    private func decode(_ samples: [Float], abort: AbortFlag) throws -> String {
        guard let m = models, !abort.isSet else { return "" }
        let n = min(samples.count, Self.chunkSamples)

        let audio = try Self.array([1, Self.chunkSamples], .float32)
        let audioPtr = audio.dataPointer.bindMemory(to: Float.self, capacity: Self.chunkSamples)
        audioPtr.update(repeating: 0, count: Self.chunkSamples)
        samples.withUnsafeBufferPointer { audioPtr.update(from: $0.baseAddress!, count: n) }
        let lens = try Self.array([1], .int32)
        lens.dataPointer.bindMemory(to: Int32.self, capacity: 1).pointee = Int32(n)
        let pre = try m.pre.prediction(from: MLDictionaryFeatureProvider(dictionary: ["audio": audio, "sample_lens": lens]))
        guard let features = pre.featureValue(for: "features")?.multiArrayValue,
              let featLens = pre.featureValue(for: "feat_lens")?.multiArrayValue else { return "" }

        let mask = try Self.array([1, Self.encoderFrames], .int32)
        let maskPtr = mask.dataPointer.bindMemory(to: Int32.self, capacity: Self.encoderFrames)
        let frames = min(featLens[0].intValue, Self.encoderFrames)
        for i in 0..<Self.encoderFrames { maskPtr[i] = i < frames ? 1 : 0 }
        let enc = try m.enc.prediction(from: MLDictionaryFeatureProvider(dictionary: ["input_features": features, "attention_mask": mask]))
        guard let states = enc.featureValue(for: "encoder_states")?.multiArrayValue,
              let encLens = enc.featureValue(for: "encoder_lengths")?.multiArrayValue else { return "" }

        let cross = try Self.array([1, 1, 1, Self.encoderStates], .float32)
        let crossPtr = cross.dataPointer.bindMemory(to: Float.self, capacity: Self.encoderStates)
        let valid = min(encLens[0].intValue, Self.encoderStates)
        for i in 0..<Self.encoderStates { crossPtr[i] = i < valid ? 0 : Self.negative }

        let state = m.dec.makeState()
        var ids = m.prompt
        var position = 0
        var output: [Int] = []
        // The prompt in one step (causal mask), then one token per step.
        var q = ids.count
        var selfMask = try Self.array([1, 1, q, q], .float32)
        let promptMask = selfMask.dataPointer.bindMemory(to: Float.self, capacity: q * q)
        for r in 0..<q { for c in 0..<q { promptMask[r * q + c] = c > r ? Self.negative : 0 } }
        while output.count < Self.maxTokens, position + q < Self.cacheLength, !abort.isSet {
            let inputIDs = try Self.array([1, q], .int32)
            let positions = try Self.array([1, q], .int32)
            let idPtr = inputIDs.dataPointer.bindMemory(to: Int32.self, capacity: q)
            let posPtr = positions.dataPointer.bindMemory(to: Int32.self, capacity: q)
            for i in 0..<q { idPtr[i] = ids[i]; posPtr[i] = Int32(position + i) }
            let out = try m.dec.prediction(from: MLDictionaryFeatureProvider(dictionary: [
                "input_ids": inputIDs, "position_ids": positions, "encoder_states": states,
                "cross_mask": cross, "self_attn_mask": selfMask,
            ]), using: state)
            guard let logits = out.featureValue(for: "logits")?.multiArrayValue else { break }
            let next = Self.argmaxLastRow(logits)
            position += q
            if next == m.eos { break }
            output.append(next)
            ids = [Int32(next)]
            q = 1
            selfMask = try Self.array([1, 1, 1, position + 1], .float32)
            selfMask.dataPointer.bindMemory(to: Float.self, capacity: position + 1).update(repeating: 0, count: position + 1)
        }
        let pieces = output.compactMap { $0 >= 1152 && $0 < m.vocab.count ? m.vocab[$0] : nil }
        return pieces.joined().replacingOccurrences(of: "\u{2581}", with: " ").trimmingCharacters(in: .whitespaces)
    }

    private static func array(_ shape: [Int], _ type: MLMultiArrayDataType) throws -> MLMultiArray {
        try MLMultiArray(shape: shape.map { NSNumber(value: $0) }, dataType: type)
    }

    /// Index of the largest logit in the last row of [1, Q, V], any strides, fp32 or fp16.
    private static func argmaxLastRow(_ logits: MLMultiArray) -> Int {
        let shape = logits.shape.map(\.intValue), strides = logits.strides.map(\.intValue)
        let rows = shape[1], vocab = shape[2]
        let base = (rows - 1) * strides[1], step = strides[2]
        var best = 0
        switch logits.dataType {
        case .float16:
            let p = logits.dataPointer.bindMemory(to: Float16.self, capacity: logits.count)
            var top = -Float.infinity
            for j in 0..<vocab { let v = Float(p[base + j * step]); if v > top { top = v; best = j } }
        default:
            let p = logits.dataPointer.bindMemory(to: Float.self, capacity: logits.count)
            var top = -Float.infinity
            for j in 0..<vocab { let v = p[base + j * step]; if v > top { top = v; best = j } }
        }
        return best
    }
}

/// Macs under 16 GB free models sooner when idle.
enum MemoryTier {
    static let isSmall = ProcessInfo.processInfo.physicalMemory < 15 * 1_073_741_824
}

#if DEBUG
/// `--download-test <url>`: one model download through `ModelDownload`, for
/// checking resume-after-drop against a local server. Prints the file's size.
enum DownloadTest {
    static func bangla(_ url: URL) async -> String {
        do {
            let file = try await ModelDownload(progress: nil).run(url)
            let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int64) ?? -1
            let sum = (try? WhisperEngine.sha256(of: file)) ?? "?"
            try? FileManager.default.removeItem(at: file)
            return "OK \(size) \(sum)"
        } catch {
            return "ERROR \(error.localizedDescription)"
        }
    }
}
#endif
