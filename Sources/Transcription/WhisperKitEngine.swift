import Foundation
import WhisperKit

// MARK: - WhisperKit Engine
//
// Whisper running on this Mac through Core ML — the middle tier between Groq's hosted
// Whisper and Apple's built-in recognizer. Same model family as the cloud path, so names,
// accents and jargon come out far better than Apple's engine, with no network and no
// quota. The model is a one-time download (a few hundred MB) into Application Support;
// it is loaded lazily, kept warm while meetings run, and unloaded after a quiet spell.

actor WhisperKitEngine {

    static let shared = WhisperKitEngine()

    enum EngineError: LocalizedError {
        case notDownloaded, loading, noAudio
        var errorDescription: String? {
            switch self {
            case .notDownloaded: return "The WhisperKit model hasn't been downloaded yet."
            case .loading:       return "The WhisperKit model is still loading into memory."
            case .noAudio:       return "No audio to transcribe."
            }
        }
    }

    enum State: Equatable, Sendable {
        case notDownloaded
        case downloading(Double)
        case downloaded          // on disk, not loaded
        case loading
        case ready
        case failed(String)
    }

    private(set) var state: State = .notDownloaded
    private var pipeline: WhisperKit?
    private var loadedVariant: String?
    private var governor = WhisperKitGovernor()
    private var unloadTask: Task<Void, Never>?
    private var loadTask: Task<Void, Never>?

    /// Where models live — app-owned, so they're easy to find and delete.
    nonisolated static var modelsRoot: URL {
        let url = AppPaths.support().appendingPathComponent("WhisperModels", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// The folder WhisperKit downloads a variant into (`<root>/models/argmaxinc/whisperkit-coreml/<variant>`).
    nonisolated static func folder(for variant: String) -> URL {
        modelsRoot.appendingPathComponent("models/argmaxinc/whisperkit-coreml/\(variant)", isDirectory: true)
    }

    nonisolated static func isDownloaded(_ variant: String) -> Bool {
        let contents = try? FileManager.default.contentsOfDirectory(atPath: folder(for: variant).path)
        return (contents ?? []).contains { $0.hasSuffix(".mlmodelc") }
    }

    nonisolated static func diskUsage(of variant: String) -> Int64 {
        let url = folder(for: variant)
        guard let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.totalFileAllocatedSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in walker {
            total += Int64((try? file.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0)
        }
        return total
    }

    // MARK: Availability

    /// True when the tier should be tried for the next segment: downloaded, enabled, and not
    /// stepping aside after failures or slowness.
    func isUsable(variant: String) -> Bool {
        Self.isDownloaded(variant) && governor.isAvailable()
    }

    func refreshState(variant: String) {
        switch state {
        case .downloading, .loading: return
        default: break
        }
        if pipeline != nil, loadedVariant == variant { state = .ready }
        else { state = Self.isDownloaded(variant) ? .downloaded : .notDownloaded }
    }

    // MARK: Download & load

    /// Download the model (no-op when present). Progress is 0…1.
    func download(variant: String, progress: @escaping @Sendable (Double) -> Void) async throws {
        if Self.isDownloaded(variant) { state = .downloaded; return }
        state = .downloading(0)
        do {
            _ = try await WhisperKit.download(variant: variant, downloadBase: Self.modelsRoot) { p in
                progress(p.fractionCompleted)
            }
            state = .downloaded
        } catch {
            state = .failed(error.localizedDescription)
            throw error
        }
    }

    /// Load the model into memory in the background (no-op when already loaded or loading).
    /// Segments arriving meanwhile go to the next tier.
    func warmUp(variant: String) {
        guard pipeline == nil || loadedVariant != variant, loadTask == nil, Self.isDownloaded(variant) else { return }
        loadTask = Task { await load(variant: variant); loadTask = nil }
    }

    private func load(variant: String) async {
        state = .loading
        do {
            let config = WhisperKitConfig(modelFolder: Self.folder(for: variant).path,
                                          verbose: false, prewarm: true, load: true, download: false)
            pipeline = try await WhisperKit(config)
            loadedVariant = variant
            state = .ready
            Log.api.info("🎙️ WhisperKit ready (\(variant))")
        } catch {
            pipeline = nil
            state = .failed(error.localizedDescription)
            governor.noteFailure()
            Log.api.warning("⚠️ WhisperKit couldn't load (\(error.localizedDescription))")
        }
    }

    func unload() async {
        unloadTask?.cancel(); unloadTask = nil
        await pipeline?.unloadModels()
        pipeline = nil; loadedVariant = nil
        if state == .ready { state = .downloaded }
    }

    func delete(variant: String) async {
        await unload()
        try? FileManager.default.removeItem(at: Self.folder(for: variant))
        state = .notDownloaded
    }

    // MARK: Transcription

    /// Transcribe 16 kHz / 16-bit / mono PCM. Throws when the model isn't loaded (the caller
    /// then uses Apple's engine) — loading happens in the background, never mid-segment.
    func transcribe(pcm: Data, variant: String, language: String, glossary: [String],
                    idleUnloadMinutes: Int, translate: Bool = false,
                    filterUncertain: Bool = false) async throws -> String {
        guard Self.isDownloaded(variant) else { throw EngineError.notDownloaded }
        guard let pipe = pipeline, loadedVariant == variant else {
            warmUp(variant: variant)
            throw EngineError.loading
        }
        let samples = Self.floats(from: pcm)
        guard !samples.isEmpty else { throw EngineError.noAudio }

        // English output: decode as English whatever is spoken — what Groq does with the language
        // set to English. (Whisper's own translate task and per-segment language detection both
        // proved less reliable on mixed-language audio.) Otherwise use the chosen language, or
        // detect it when blank.
        let languageCode = translate ? "en" : Self.whisperLanguage(language)
        var options = DecodingOptions(task: .transcribe, language: languageCode,
                                      temperature: 0, usePrefillPrompt: true, detectLanguage: languageCode == nil,
                                      skipSpecialTokens: true, withoutTimestamps: false)
        // Whisper's confidence gates (no-speech, log-prob) throw away any segment it is unsure
        // of — which is most speech in a language the model is weak in, or a call that mixes
        // languages — leaving empty gaps. By default keep what it hears; the repetition guard (a
        // compression-ratio check that re-decodes at a higher temperature) still catches loops,
        // and `WhisperKitText.clean` drops silence hallucinations. `filterUncertain` restores
        // Whisper's own gates (its defaults) for fewer invented words at the cost of gaps.
        options.noSpeechThreshold = filterUncertain ? 0.6 : nil
        options.logProbThreshold = filterUncertain ? -1.0 : nil
        options.firstTokenLogProbThreshold = filterUncertain ? -1.5 : nil
        options.compressionRatioThreshold = 2.4
        options.temperatureFallbackCount = 5
        // Long audio (an imported recording) is split on silence instead of decoded as one run.
        if samples.count > 30 * 16_000 { options.chunkingStrategy = .vad }
        if let tokenizer = pipe.tokenizer {
            let prompt = WhisperKitText.prompt(glossary: glossary)
            if !prompt.isEmpty {
                let ids = tokenizer.encode(text: " " + prompt).filter { $0 < tokenizer.specialTokens.specialTokenBegin }
                options.promptTokens = [tokenizer.specialTokens.startOfPreviousToken] + ids.prefix(120)
            }
        }

        let seconds = Double(samples.count) / 16_000
        let started = Date()
        do {
            let results = try await pipe.transcribe(audioArray: samples, decodeOptions: options)
            let took = Date().timeIntervalSince(started)
            governor.noteSuccess(audioSeconds: seconds, tookSeconds: took)
            if !governor.isAvailable() { Log.api.warning("⚠️ WhisperKit is too slow for live use — stepping aside for 5 minutes") }
            scheduleUnload(minutes: idleUnloadMinutes)
            let text = WhisperKitText.clean(results.map(\.text).joined(separator: " "))
            APIUsageLog.shared.recordOnDevice(
                kind: .transcription, source: "On-device transcription", model: "whisperkit",
                audioSeconds: seconds, latencyMs: Int(took * 1000))
            return text
        } catch {
            governor.noteFailure()
            throw error
        }
    }

    private func scheduleUnload(minutes: Int) {
        unloadTask?.cancel()
        guard minutes > 0 else { return }
        unloadTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(minutes) * 60 * 1_000_000_000)
            guard !Task.isCancelled else { return }
            await self?.unload()
        }
    }

    // MARK: Helpers

    /// Whisper wants a bare ISO code ("en"), not "en-US". Empty = auto-detect.
    nonisolated static func whisperLanguage(_ identifier: String) -> String? {
        let code = identifier.trimmingCharacters(in: .whitespaces)
            .split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init)?.lowercased() ?? ""
        return code.isEmpty ? nil : code
    }

    nonisolated static func floats(from pcm: Data) -> [Float] {
        let count = pcm.count / MemoryLayout<Int16>.size
        guard count > 0 else { return [] }
        return pcm.withUnsafeBytes { raw in
            let ints = raw.bindMemory(to: Int16.self)
            return (0..<count).map { Float(ints[$0]) / 32768 }
        }
    }
}
