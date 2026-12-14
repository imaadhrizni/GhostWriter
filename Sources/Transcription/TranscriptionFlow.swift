import Foundation

// MARK: - Transcription Flow
//
// The one engine-walking routine behind every transcription: live meetings, dictation and
// quick notes (`transcribeTracked`) and imported audio files (`AudioImportService`). Callers
// supply *how* to run each engine on their audio; this decides *which* to try and when to
// step aside, so the rules can't drift apart:
//   • tiers come from the user's engine order (`EngineOrder.candidates`);
//   • Groq is first routed to the Whisper model with room (`GroqWhisperRouter`) and skipped
//     when none has — or Groq asked us to wait — unless nothing else is left;
//   • any failure falls through to the next tier, remembering why (provenance);
//   • "no speech" is not a failure and is rethrown untouched.

enum TranscriptionFlow {

    /// How a caller runs each engine on its audio.
    struct Engines {
        /// Run Groq Whisper on `model` (already chosen by the router).
        var groq: (_ model: String) async throws -> String
        var whisperKit: () async throws -> (text: String, model: String)
        var apple: () async throws -> String
    }

    /// Every engine failed; the errors are in the order the engines were tried.
    struct Failure: Error {
        let errors: [Error]
        var last: Error { errors.last ?? OfflineTranscriber.OfflineError.unavailable }
    }

    /// Walk `preferred`/the user's order for `seconds` of audio and return the first engine's text.
    static func run(preferred: EngineTier? = nil, seconds: Double, engines: Engines) async throws
        -> (text: String, engine: TranscriptionEngine) {
        let settings = AppSettings.shared
        let tiers = EngineOrder.candidates(order: settings.transcriptionOrder, localOnly: settings.localOnlyMode,
                                           whisperKitEnabled: settings.whisperKitEnabled, appleEnabled: settings.offlineFallback,
                                           preferred: preferred)
        var why: OnDeviceReason = settings.localOnlyMode ? .localOnly : .byPreference
        var errors: [Error] = []
        for (index, tier) in tiers.enumerated() {
            let isLast = index == tiers.count - 1
            do {
                switch tier {
                case .groq:
                    let route = groqRoute(seconds: seconds)
                    if !isLast, let reason = route.reason {
                        if case .coolingDown = reason { why = .coolingDown } else { why = .quotaLow }
                        continue
                    }
                    return (try await engines.groq(route.model), .groq(model: route.model))
                case .whisperKit:
                    let r = try await engines.whisperKit()
                    return (r.text, .whisperKit(model: r.model, why: why))
                case .apple:
                    return (try await engines.apple(), .onDevice(why: why))
                }
            } catch let error as OfflineTranscriber.OfflineError where error.isNoSpeech {
                throw error   // nothing was said — not an engine failure
            } catch {
                errors.append(error)
                if tier == .groq {
                    Log.api.warning("⚠️ Groq transcription failed (\(error.localizedDescription)) — trying the next engine")
                    why = .groqFailed
                } else {
                    Log.api.warning("⚠️ \(tier.title) failed (\(error.localizedDescription)) — trying the next engine")
                    if why == .byPreference { why = .preferredFailed }
                }
            }
        }
        throw Failure(errors: errors)
    }

    /// Which Groq Whisper model the next `seconds` of audio should use, and — when none has
    /// room (request or audio-time allowance nearly spent, or a 429 cool-down) — why Groq
    /// should be skipped. Announces the move on-device once per episode.
    static func groqRoute(seconds: Double) -> (model: String, reason: TranscriptionQuota.Reason?) {
        let settings = AppSettings.shared
        let candidates = GroqWhisperRouter.candidates(extra: settings.groqExtraWhisper, configured: settings.transcriptionModel)
        let primary = candidates.first ?? settings.transcriptionModel
        guard settings.transcriptionQuotaRouting else { return (primary, nil) }
        var model = primary
        var reason: TranscriptionQuota.Reason?
        switch GroqWhisperRouter.shared.route(candidates: candidates, seconds: seconds) {
        case .use(let m): model = m
        case .none(let r): reason = r
        }
        if TranscriptionQuota.shared.claimAnnouncement(avoiding: reason != nil), let reason {
            let detail: String
            switch reason {
            case .low(let remaining, let limit): detail = "Groq's daily transcription allowance is nearly spent (\(remaining) of \(limit) left)"
            case .coolingDown(let seconds):      detail = "Groq asked GhostWriter to wait \(max(1, seconds / 60)) min"
            case .audioBudget(let hourly):       detail = "Groq's \(hourly ? "hourly" : "daily") audio allowance is nearly spent"
            }
            Log.api.warning("🎙️ \(detail) — transcribing on-device until it recovers")
            NotificationManager.shared.notifyTranscriptionOnDevice(detail)
        }
        return (model, reason)
    }
}
