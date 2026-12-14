import Foundation
import Speech
import AVFoundation

// MARK: - Speech Analyzer Engine
//
// Apple's on-device speech engine for macOS 26+ (`SpeechAnalyzer` + `SpeechTranscriber`),
// the successor to `SFSpeechRecognizer`. For the app's purposes it is the better
// offline transcriber: 45 locales (the old one is on-device for en-US only here),
// built for long-form and meeting audio, and fast — about 60× realtime on an M3 Pro.
// Measured against Groq's Whisper on real meetings it agrees on roughly 76–84% of
// words; most of the rest is names, jargon and filler, so it is a fallback, not a
// replacement.
//
// Foundation-only dependencies on purpose (no AppSettings/Log), so it compiles and
// runs standalone for testing. `OfflineTranscriber` is the app-facing wrapper.

enum SpeechAnalyzerEngine {

    enum EngineError: Error { case unavailable, noAudio }

    /// Whether this OS has the engine at all.
    static var isSupported: Bool {
        if #available(macOS 26.0, *) { return true }
        return false
    }

    /// The supported locale for `identifier` ("en" → en-US, "ta" → ta-IN), nil when the
    /// language has no on-device model. A bare language picks the region of the Mac's own
    /// locale when that exists, else en-US for English, else the first alphabetically —
    /// Apple's own "equivalent" lookup would answer "en" with en-AU.
    static func locale(for identifier: String) async -> Locale? {
        guard #available(macOS 26.0, *) else { return nil }
        let id = identifier.trimmingCharacters(in: .whitespaces)
        let wanted = id.isEmpty ? Locale.current : Locale(identifier: id)
        let supported = await SpeechTranscriber.supportedLocales
        let code = wanted.language.languageCode
        let sameLanguage = supported.filter { $0.language.languageCode == code }
        guard !sameLanguage.isEmpty else { return nil }
        if wanted.language.region != nil,
           let exact = sameLanguage.first(where: { $0.language.region == wanted.language.region }) { return exact }
        if let mine = sameLanguage.first(where: { $0.language.region == Locale.current.language.region }) { return mine }
        if let us = sameLanguage.first(where: { $0.identifier(.bcp47) == "en-US" }) { return us }
        return sameLanguage.sorted { $0.identifier(.bcp47) < $1.identifier(.bcp47) }.first
    }

    /// Make sure the language model is on this Mac, downloading it if needed (needs
    /// the network once). Call ahead of time so the fallback also works offline.
    static func prepare(locale: Locale) async throws {
        guard #available(macOS 26.0, *) else { throw EngineError.unavailable }
        let transcriber = makeTranscriber(locale)
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await request.downloadAndInstall()
        }
    }

    /// Transcribe 16 kHz / 16-bit / mono PCM. `hints` bias recognition toward names and jargon.
    static func transcribe(pcm: Data, locale: Locale, hints: [String] = []) async throws -> String {
        guard #available(macOS 26.0, *) else { throw EngineError.unavailable }
        let transcriber = makeTranscriber(locale)
        try await prepareIfNeeded(transcriber)
        guard let target = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]),
              let source = pcmBuffer(from: pcm),
              let buffer = convert(source, to: target) else { throw EngineError.noAudio }

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        if !hints.isEmpty {
            let context = AnalysisContext()
            context.contextualStrings[.general] = hints
            try? await analyzer.setContext(context)
        }
        let (input, continuation) = AsyncStream.makeStream(of: AnalyzerInput.self)
        let collector = Task { () -> String in
            var out = ""
            for try await result in transcriber.results where result.isFinal {
                out += String(result.text.characters) + " "
            }
            return out
        }
        try await analyzer.start(inputSequence: input)
        continuation.yield(AnalyzerInput(buffer: buffer))
        continuation.finish()
        try await analyzer.finalizeAndFinishThroughEndOfInput()
        let text = try await collector.value
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Cleanup

    /// Apple's engine keeps hesitations ("um", "uh") that Whisper drops; they were about
    /// a fifth of its extra words in a side-by-side. Remove the unambiguous ones and tidy
    /// the punctuation they leave behind.
    static func stripFillers(_ text: String) -> String {
        // "Um, so" / "so, um," / "so um so" → drop the filler and the comma after it.
        // The lookahead keeps "uh-huh" and contractions intact.
        let filler = #"(?i)\b(?:u+m+|u+h+|e+r+m+|h+m+|m+h+m+)\b(?![-'’])\s*,?\s*"#
        var out = text.replacingOccurrences(of: filler, with: " ", options: .regularExpression)
        out = out.replacingOccurrences(of: #"\s+([,.!?;:])"#, with: "$1", options: .regularExpression)
        out = out.replacingOccurrences(of: #",\s*,"#, with: ",", options: .regularExpression)
        out = out.replacingOccurrences(of: #"^[,.;:\s]+"#, with: "", options: .regularExpression)        // a lone "Hmm." leaves its stop behind
        out = out.replacingOccurrences(of: #"([.!?])\s*[,.]"#, with: "$1", options: .regularExpression)
        out = out.replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)
        out = out.trimmingCharacters(in: CharacterSet(charactersIn: " ,").union(.whitespacesAndNewlines))
        // A leading filler took the capital with it.
        if let first = out.first, first.isLowercase, text.first?.isUppercase == true {
            out = first.uppercased() + out.dropFirst()
        }
        return out
    }

    // MARK: Internals

    @available(macOS 26.0, *)
    private static func makeTranscriber(_ locale: Locale) -> SpeechTranscriber {
        SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [], attributeOptions: [])
    }

    @available(macOS 26.0, *)
    private static func prepareIfNeeded(_ transcriber: SpeechTranscriber) async throws {
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await request.downloadAndInstall()
        }
    }

    /// Raw 16 kHz Int16 mono PCM → an `AVAudioPCMBuffer`.
    static func pcmBuffer(from data: Data) -> AVAudioPCMBuffer? {
        guard let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                                         channels: 1, interleaved: false) else { return nil }
        let frames = AVAudioFrameCount(data.count / MemoryLayout<Int16>.size)
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
              let channel = buffer.int16ChannelData else { return nil }
        buffer.frameLength = frames
        data.withUnsafeBytes { raw in
            guard let src = raw.bindMemory(to: Int16.self).baseAddress else { return }
            channel[0].update(from: src, count: Int(frames))
        }
        return buffer
    }

    /// Convert to the analyzer's preferred format (sample rate / sample type).
    private static func convert(_ buffer: AVAudioPCMBuffer, to format: AVAudioFormat) -> AVAudioPCMBuffer? {
        if buffer.format == format { return buffer }
        guard let converter = AVAudioConverter(from: buffer.format, to: format) else { return nil }
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1_024
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        var supplied = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if supplied { status.pointee = .endOfStream; return nil }
            supplied = true
            status.pointee = .haveData
            return buffer
        }
        return error == nil && out.frameLength > 0 ? out : nil
    }
}
