import Foundation
import Speech
import AVFoundation

// MARK: - Offline Transcriber
//
// Fallback when Groq is unreachable or its quota is spent: Apple's on-device speech
// recognition. Lower accuracy than Whisper, but transcription keeps working with no
// network and no limits. On macOS 26+ it uses `SpeechAnalyzerEngine` (45 locales, built
// for meetings, ~60× realtime); older systems — or a language it lacks — use the older
// `SFSpeechRecognizer` path below.

final class OfflineTranscriber {

    enum OfflineError: LocalizedError {
        case unavailable, notAuthorized, noResult
        /// "Nothing was said" — a real answer, not an engine failure, so no other tier is tried.
        var isNoSpeech: Bool { if case .noResult = self { return true }; return false }
        var errorDescription: String? {
            switch self {
            case .unavailable:   return "On-device speech recognition is not available."
            case .notAuthorized: return "Speech recognition permission was not granted."
            case .noResult:      return "On-device recognition produced no text."
            }
        }
    }

    /// On-device Whisper for one segment. Throws when it's off, not downloaded, still
    /// loading, stepping aside, or failed — the caller moves to the next tier.
    func transcribeWhisperKit(audioData: Data, context: String = "") async throws -> (text: String, model: String) {
        let settings = AppSettings.shared
        let variant = settings.whisperKitModel
        guard settings.whisperKitEnabled, await WhisperKitEngine.shared.isUsable(variant: variant) else {
            throw WhisperKitEngine.EngineError.notDownloaded
        }
        // Glossary only: words scraped from the recent transcript derail Whisper's prompt (see WhisperKitText.prompt).
        let glossary = Self.contextualStrings(vocabulary: settings.vocabulary, context: "")
        let text = try await WhisperKitEngine.shared.transcribe(
            pcm: audioData, variant: variant, language: settings.transcriptionLanguage.trimmingCharacters(in: .whitespaces),
            glossary: glossary, idleUnloadMinutes: settings.whisperKitUnloadMinutes,
            translate: settings.translateToEnglish, filterUncertain: settings.whisperKitFilterUncertain)
        guard !text.isEmpty else { throw OfflineError.noResult }
        return (settings.applyReplacements(to: text), variant)
    }

    /// Apple's recognizer for one segment (SpeechAnalyzer on macOS 26+, else `SFSpeechRecognizer`).
    func transcribeApple(audioData: Data, context: String = "") async throws -> String {
        try await transcribeWithApple(audioData: audioData, context: context,
                                      language: AppSettings.shared.transcriptionLanguage.trimmingCharacters(in: .whitespaces))
    }

    private func transcribeWithApple(audioData: Data, context: String, language: String) async throws -> String {

        // Preferred: the newer engine. Success with no speech means "nothing said", not
        // "engine failed", so it doesn't fall through to the old one.
        if SpeechAnalyzerEngine.isSupported, let locale = await SpeechAnalyzerEngine.locale(for: language) {
            do {
                let hints = Self.contextualStrings(vocabulary: AppSettings.shared.vocabulary, context: context)
                let started = Date()
                let raw = try await SpeechAnalyzerEngine.transcribe(pcm: audioData, locale: locale, hints: hints)
                let text = SpeechAnalyzerEngine.stripFillers(raw)
                guard !text.isEmpty else { throw OfflineError.noResult }
                APIUsageLog.shared.recordOnDevice(
                    kind: .transcription, source: "On-device transcription", model: "apple-speechanalyzer",
                    audioSeconds: AudioTranscoder.seconds(ofPCMBytes: audioData.count),
                    latencyMs: Int(Date().timeIntervalSince(started) * 1000))
                return AppSettings.shared.applyReplacements(to: text)
            } catch let error as OfflineError {
                throw error
            } catch {
                Log.api.warning("⚠️ SpeechAnalyzer failed (\(error.localizedDescription)) — trying the older on-device recognizer")
            }
        }
        let preferred = SFSpeechRecognizer(locale: Locale(identifier: language.isEmpty ? Locale.current.identifier : language))
        let recognizer: SFSpeechRecognizer
        if let preferred, preferred.isAvailable, preferred.supportsOnDeviceRecognition {
            recognizer = preferred
        } else if let fallback = SFSpeechRecognizer(locale: Locale(identifier: "en-US")),
                  fallback.isAvailable, fallback.supportsOnDeviceRecognition {
            Log.api.warning("⚠️ No on-device recognizer for '\(language)' — falling back to en-US")
            recognizer = fallback
        } else {
            throw OfflineError.unavailable
        }

        guard await Self.requestAuthorization() else { throw OfflineError.notAuthorized }

        guard let buffer = Self.pcmBuffer(from: audioData) else { throw OfflineError.noResult }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false
        // Bias toward the user's glossary and recent proper nouns, mirroring
        // the Whisper prompt hint used on the online path.
        let hints = Self.contextualStrings(
            vocabulary: AppSettings.shared.vocabulary, context: context)
        if !hints.isEmpty { request.contextualStrings = hints }
        request.append(buffer)
        request.endAudio()

        return try await withCheckedThrowingContinuation { continuation in
            var resumed = false
            recognizer.recognitionTask(with: request) { result, error in
                guard !resumed else { return }
                if let result, result.isFinal {
                    resumed = true
                    let text = result.bestTranscription.formattedString
                    if text.isEmpty {
                        continuation.resume(throwing: OfflineError.noResult)
                    } else {
                        APIUsageLog.shared.recordOnDevice(
                            kind: .transcription, source: "On-device transcription", model: "apple-speech",
                            audioSeconds: AudioTranscoder.seconds(ofPCMBytes: audioData.count))
                        continuation.resume(returning: AppSettings.shared.applyReplacements(to: text))
                    }
                } else if let error {
                    resumed = true
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Download the on-device language model for the configured language ahead of time,
    /// so the fallback also works with no network. Quiet and best-effort.
    static func prepare() async {
        let settings = AppSettings.shared
        if settings.whisperKitEnabled { await WhisperKitEngine.shared.warmUp(variant: settings.whisperKitModel) }
        let language = AppSettings.shared.transcriptionLanguage.trimmingCharacters(in: .whitespaces)
        guard SpeechAnalyzerEngine.isSupported, let locale = await SpeechAnalyzerEngine.locale(for: language) else { return }
        do {
            try await SpeechAnalyzerEngine.prepare(locale: locale)
            Log.api.info("🎙️ On-device transcription ready (\(locale.identifier(.bcp47)))")
        } catch {
            Log.api.warning("⚠️ Couldn't prepare on-device transcription (\(error.localizedDescription))")
        }
    }

    // MARK: - Helpers

    /// Words to bias on-device recognition toward: the user's glossary terms
    /// plus capitalized (likely proper-noun) tokens from the recent transcript.
    /// Deduplicated and capped — `contextualStrings` is meant for a modest list.
    static func contextualStrings(vocabulary: String, context: String) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        func add(_ raw: String) {
            let term = raw.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
            guard term.count >= 2, seen.insert(term.lowercased()).inserted else { return }
            out.append(term)
        }
        vocabulary
            .components(separatedBy: CharacterSet(charactersIn: ",\n"))
            .forEach { add($0) }
        // Capitalized words from the recent transcript tail — likely names/jargon.
        context.suffix(500)
            .split(whereSeparator: { $0 == " " || $0.isNewline })
            .filter { $0.first?.isUppercase == true }
            .forEach { add(String($0)) }
        return Array(out.prefix(100))
    }

    private static func requestAuthorization() async -> Bool {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized:
            return true
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { status in
                    continuation.resume(returning: status == .authorized)
                }
            }
        default:
            return false
        }
    }

    /// Wrap raw 16kHz Int16 mono PCM into an AVAudioPCMBuffer.
    private static func pcmBuffer(from data: Data) -> AVAudioPCMBuffer? {
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatInt16, sampleRate: 16000,
            channels: 1, interleaved: false) else { return nil }

        let frameCount = AVAudioFrameCount(data.count / MemoryLayout<Int16>.size)
        guard frameCount > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount),
              let channel = buffer.int16ChannelData else { return nil }

        buffer.frameLength = frameCount
        data.withUnsafeBytes { raw in
            guard let src = raw.bindMemory(to: Int16.self).baseAddress else { return }
            channel[0].update(from: src, count: Int(frameCount))
        }
        return buffer
    }
}
