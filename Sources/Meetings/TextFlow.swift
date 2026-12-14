import Foundation

// MARK: - Text Flow
//
// The one place that decides which engine writes text — the counterpart of
// `TranscriptionFlow` for summaries, titles, briefs, drafts, polish, chapters, Ask and the
// rest. Settings ▸ AI & Models ▸ Text Engine stores two switches (`preferOnDeviceAI`,
// `onDeviceAIFallback`); everything that used to read them separately now asks here, so
// every text task follows the same order:
//   • Local-only mode            → Apple Intelligence only (never the network)
//   • no Groq key                → Apple Intelligence, when the user allows it
//   • "Apple, then Groq"         → Apple first (tasks that opt in), Groq if it can't
//   • "Groq, then Apple"         → Groq first, Apple when Groq fails
//   • "Groq only"                → Groq alone

enum TextFlow {

    enum Engine: Equatable { case groq, apple }

    /// May Apple Intelligence write text at all right now — Local-only mode or the user's
    /// permission to use it, and the model actually available. Batch pipelines that run Groq
    /// first and patch gaps afterwards (meeting refinement, titles) gate their fallback on this.
    static var appleMayStepIn: Bool {
        let s = AppSettings.shared
        return AppleIntelligence.isAvailable && (s.localOnlyMode || s.onDeviceAIFallback || s.preferOnDeviceAI)
    }

    /// The engines to try, in order. `appleFirstAllowed` is for tasks where the user's
    /// "Apple Intelligence, then Groq" choice applies (summaries, briefs, drafts, Ask); latency-
    /// sensitive or high-frequency tasks (dictation polish, chapters, live brief) keep Groq first.
    static func order(appleFirstAllowed: Bool, hasGroqKey: Bool) -> [Engine] {
        let s = AppSettings.shared
        if s.localOnlyMode { return [.apple] }
        let appleAllowed = s.onDeviceAIFallback || s.preferOnDeviceAI
        guard hasGroqKey else { return appleAllowed ? [.apple] : [.groq] }
        if appleFirstAllowed, s.preferOnDeviceAI, AppleIntelligence.isAvailable { return [.apple, .groq] }
        return appleAllowed ? [.groq, .apple] : [.groq]
    }

    /// Run `groq` / `apple` in that order; return the first result and which engine made it.
    /// `apple` returns nil when it can't answer. Throws the Groq error (or `missingAPIKey` /
    /// an on-device-unavailable error) when nothing produced a result.
    static func run<T>(appleFirstAllowed: Bool, hasGroqKey: Bool,
                       groq: () async throws -> T, apple: () async -> T?) async throws -> (value: T, engine: Engine) {
        var groqError: Error?
        for engine in order(appleFirstAllowed: appleFirstAllowed, hasGroqKey: hasGroqKey) {
            switch engine {
            case .apple:
                if let a = await apple() { return (a, .apple) }
            case .groq:
                do { return (try await groq(), .groq) } catch { groqError = error }
            }
        }
        if let groqError { throw groqError }
        if AppSettings.shared.localOnlyMode {
            throw GroqError.apiError(statusCode: 0, message: "On-device AI unavailable. \(AppleIntelligence.unavailableReason ?? "")")
        }
        throw hasGroqKey ? GroqError.apiError(statusCode: 0, message: "No AI engine produced a result.") : GroqError.missingAPIKey
    }
}
