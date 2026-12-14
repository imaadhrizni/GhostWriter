import Foundation

// MARK: - Groq Service

/// Handles communication with the Groq API for Whisper-v3 transcription.
/// Stage 1 of the Brain pipeline.
///
/// Endpoint: POST https://api.groq.com/openai/v1/audio/transcriptions
/// Model: whisper-large-v3
final class GroqService {

    // MARK: - Configuration

    /// Groq API key — read from Keychain (set once at launch, never stored in source).
    private var apiKey: String { KeychainService.groqAPIKey() ?? "" }

    private let session = URLSession.shared

    /// Groq's Whisper per-request upload ceiling, in bytes. Held just under the
    /// documented 19.5 MB so a slightly-high local size estimate still fits.
    /// Uploads larger than this are split into silence-aligned chunks upstream.
    static let uploadLimitBytes = 19_000_000

    /// Proper nouns for the meeting in progress — the linked org / project
    /// and its people — set when a
    /// meeting starts and cleared when it ends. Merged into the Whisper prompt
    /// so these names transcribe correctly from the very first mention (vs.
    /// self-priming, which only helps *after* a term first appears). Set/read
    /// on the main thread around the meeting lifecycle.
    static var sessionGlossary = ""

    // MARK: - Transcription

    /// Transcribe raw PCM audio data to text using Groq Whisper-v3.
    /// - Parameters:
    ///   - audioData: Raw 16kHz, 16-bit, mono PCM data
    ///   - context: Recent transcript text used to self-prime decoding, so
    ///     names/jargon stay consistent once they first appear. Optional.
    /// - Returns: Transcribed text
    func transcribe(audioData: Data, context: String = "", source: String = "Live transcription",
                    model: String? = nil) async throws -> String {
        // Convert PCM to WAV for the API.
        let wavData = AudioCapture.createWAV(from: audioData)
        let text = try await postTranscription(
            fileData: wavData, filename: "audio.wav", mimeType: "audio/wav",
            timeout: TimeInterval(AppSettings.shared.transcriptionTimeout), context: context,
            source: source, model: model)
        // Bill estimate: 16 kHz, 16-bit, mono PCM → 2 bytes/sample.
        let seconds = AudioTranscoder.seconds(ofPCMBytes: audioData.count)
        UsageStats.shared.recordTranscription(audioSeconds: seconds)
        logTranscription(source: source, audioSeconds: seconds, model: model)
        return text
    }

    /// Transcribe an audio *file* (wav/mp3/m4a/ogg/flac/webm…) by uploading it
    /// to Groq Whisper directly — no local decode, so container formats Core
    /// Audio can't read (notably ogg/opus from chat apps) still work.
    /// - Parameters:
    ///   - fileURL: the audio file on disk
    ///   - mimeType: MIME for the multipart part (e.g. "audio/ogg")
    ///   - audioSeconds: duration for the usage/cost estimate (0 if unknown)
    ///   - context: optional priming text
    func transcribe(fileURL: URL, mimeType: String, audioSeconds: Double, context: String = "",
                    source: String = "Audio import", model: String? = nil) async throws -> String {
        let fileData = try Data(contentsOf: fileURL)
        // Whole files are larger than live chunks — use the dedicated (longer),
        // user-configurable import timeout.
        let text = try await postTranscription(
            fileData: fileData, filename: Self.uploadFilename(for: fileURL), mimeType: mimeType,
            timeout: TimeInterval(AppSettings.shared.importTranscriptionTimeout), context: context,
            source: source, model: model)
        if audioSeconds > 0 { UsageStats.shared.recordTranscription(audioSeconds: audioSeconds) }
        logTranscription(source: source, audioSeconds: audioSeconds, model: model)
        return text
    }

    /// A clean, ASCII multipart filename for a Groq upload. Groq derives the
    /// audio format from the multipart *filename* extension, and its server-side
    /// parser mishandles spaces/commas/non-ASCII in the name — a real file like
    /// "Jul 26, 10.32 PM_.m4a" is then rejected as an unknown type even though
    /// it's valid `.m4a`. The original name is only for our own display, so we
    /// send Groq a normalized "audio.<ext>" that preserves just the extension.
    static func uploadFilename(for url: URL) -> String {
        let ext = url.pathExtension.lowercased()
        return ext.isEmpty ? "audio" : "audio.\(ext)"
    }

    /// Record a successful transcription call in the per-call API usage log,
    /// resolving the model the same way `postTranscription` did.
    private func logTranscription(source: String, audioSeconds: Double, model override: String?) {
        let model = override ?? ModelResolver.shared.resolve(.transcription, configured: AppSettings.shared.transcriptionModel)
        GroqWhisperRouter.shared.record(model: model, seconds: audioSeconds)
        APIUsageLog.shared.recordTranscription(source: source, model: model, audioSeconds: audioSeconds)
    }

    /// The one Whisper multipart upload both `transcribe` entry points share:
    /// model + glossary/rolling-context prompt + language + `json` format, POST,
    /// status check, decode, and the user's find→replace pass. Callers differ
    /// only in the file part, timeout, and usage accounting.
    private func postTranscription(fileData: Data, filename: String, mimeType: String,
                                   timeout: TimeInterval, context: String,
                                   source: String, model override: String?) async throws -> String {
        guard !apiKey.isEmpty else { throw GroqError.missingAPIKey }

        // Resolve the configured Whisper model against Groq's live catalog, so a
        // deprecated transcription model degrades to the best available one.
        // A caller that routed to a specific model (see `GroqWhisperRouter`) passes it in.
        let resolvedModel = override ?? ModelResolver.shared.resolve(
            .transcription, configured: AppSettings.shared.transcriptionModel)

        let boundary = UUID().uuidString
        var request = GroqRequest.make("audio/transcriptions", key: apiKey, timeout: timeout,
                                       contentType: "multipart/form-data; boundary=\(boundary)")

        var body = Data()
        // Model parameter (user-configurable in Settings; resolved above).
        body.appendMultipart(name: "model", value: resolvedModel, boundary: boundary)

        // Prompt hint: Whisper biases decoding toward text it has already "seen".
        // We combine the user's static glossary with rolling context (the recent
        // transcript) so names, acronyms, and jargon transcribe consistently.
        let glossary = [AppSettings.shared.vocabularyHint(), Self.sessionGlossary]
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        let promptHint = Self.composePrompt(vocabulary: glossary, context: context)
        if !promptHint.isEmpty {
            body.appendMultipart(name: "prompt", value: promptHint, boundary: boundary)
        }

        // Language hint (optional — helps accuracy; user-configurable).
        let language = AppSettings.shared.transcriptionLanguage.trimmingCharacters(in: .whitespaces)
        if !language.isEmpty {
            body.appendMultipart(name: "language", value: language, boundary: boundary)
        }

        body.appendMultipart(name: "response_format", value: "json", boundary: boundary)
        body.appendMultipartFile(name: "file", filename: filename, mimeType: mimeType, data: fileData, boundary: boundary)
        body.append("--\(boundary)--\r\n".data(using: .utf8)!)
        request.httpBody = body

        // Transcription runs on its own AIGate lane so live meeting audio is
        // never starved by chat fan-out, and shares the rate-limit backoff.
        let requestCopy = request
        let text = try await AIGate.shared.run(.transcription) { [session] in
            let started = Date()
            let data: Data
            let response: URLResponse
            do {
                (data, response) = try await session.data(for: requestCopy)
            } catch {
                APIDiagnostics.failure(kind: .transcription, source: source, model: resolvedModel,
                                       endpoint: "audio/transcriptions", started: started, error: error)
                throw error
            }
            guard let httpResponse = response as? HTTPURLResponse else { throw GroqError.invalidResponse }
            // Learn what's left of the daily allowance, so the app can move to
            // on-device transcription before the cap rather than at it.
            TranscriptionQuota.shared.note(model: resolvedModel, headers: { httpResponse.value(forHTTPHeaderField: $0) })
            guard httpResponse.statusCode == 200 else {
                let errorBody = String(data: data, encoding: .utf8) ?? "Unknown error"
                if httpResponse.statusCode == 429 {
                    TranscriptionQuota.shared.noteRateLimited(
                        model: resolvedModel, retryAfter: GroqError.retryAfter(httpResponse, body: errorBody))
                    GroqWhisperRouter.shared.noteRateLimited(model: resolvedModel, body: errorBody)
                }
                APIDiagnostics.failure(kind: .transcription, source: source, model: resolvedModel,
                                       endpoint: "audio/transcriptions", started: started,
                                       response: httpResponse, body: errorBody)
                throw GroqError.http(httpResponse, body: errorBody)
            }
            let result: TranscriptionResponse
            do {
                result = try JSONDecoder().decode(TranscriptionResponse.self, from: data)
            } catch {
                APIDiagnostics.failure(kind: .transcription, source: source, model: resolvedModel,
                                       endpoint: "audio/transcriptions", started: started,
                                       response: httpResponse, body: "undecodable response (\(data.count) bytes)", error: error)
                throw error
            }
            APIDiagnostics.success(endpoint: "audio/transcriptions", source: source, model: resolvedModel,
                                   started: started, detail: "upload=\(requestCopy.httpBody?.count ?? 0)B")
            return result.text
        }
        return AppSettings.shared.applyReplacements(to: text)
    }

    /// Combine the static glossary with rolling transcript context into a single
    /// Whisper `prompt` hint. Whisper attends most to the END of the prompt, so
    /// the recent transcript goes last (closest to the new audio) and the
    /// glossary leads. Context is capped to its most recent slice to stay within
    /// Whisper's short prompt window and to limit the chance of the model
    /// echoing the primer back into the transcript.
    static func composePrompt(vocabulary: String, context: String) -> String {
        let vocab = vocabulary.trimmingCharacters(in: .whitespacesAndNewlines)
        let ctx = String(context.trimmingCharacters(in: .whitespacesAndNewlines).suffix(500))
        switch (vocab.isEmpty, ctx.isEmpty) {
        case (true, true):   return ""
        case (false, true):  return vocab
        case (true, false):  return ctx
        case (false, false): return vocab + "\n" + ctx
        }
    }
}

// MARK: - Models

private struct TranscriptionResponse: Codable {
    let text: String
}

// MARK: - Data Helpers

extension Data {
    mutating func appendMultipart(name: String, value: String, boundary: String) {
        append("--\(boundary)\r\n".data(using: .utf8)!)
        append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".data(using: .utf8)!)
        append("\(value)\r\n".data(using: .utf8)!)
    }

    mutating func appendMultipartFile(name: String, filename: String, mimeType: String, data: Data, boundary: String) {
        append("--\(boundary)\r\n".data(using: .utf8)!)
        append("Content-Disposition: form-data; name=\"\(name)\"; filename=\"\(filename)\"\r\n".data(using: .utf8)!)
        append("Content-Type: \(mimeType)\r\n\r\n".data(using: .utf8)!)
        append(data)
        append("\r\n".data(using: .utf8)!)
    }
}
