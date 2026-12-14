import Foundation

// MARK: - Engine Order
//
// Which transcription engines GhostWriter tries, and in what order. The user arranges the
// three tiers in Settings; this turns that arrangement plus what's switched on into the
// list the app walks for each segment — the first that works wins. Pure, so the rules are
// testable without the app.

enum EngineTier: String, CaseIterable, Identifiable, Sendable {
    case groq, whisperKit = "whisperkit", apple

    var id: String { rawValue }

    var title: String {
        switch self {
        case .groq:       return "Groq Whisper (cloud)"
        case .whisperKit: return "Whisper on this Mac (WhisperKit)"
        case .apple:      return "Apple on-device recognizer"
        }
    }
}

enum EngineOrder {
    static let defaultRaw = "groq,whisperkit,apple"

    /// The stored order as tiers — unknown names dropped, duplicates ignored, and any tier
    /// the string leaves out appended in the default order, so the result is always all three.
    static func parse(_ raw: String) -> [EngineTier] {
        var out: [EngineTier] = []
        for part in raw.split(separator: ",") {
            if let tier = EngineTier(rawValue: part.trimmingCharacters(in: .whitespaces).lowercased()), !out.contains(tier) {
                out.append(tier)
            }
        }
        for tier in EngineTier.allCases where !out.contains(tier) { out.append(tier) }
        return out
    }

    static func raw(_ tiers: [EngineTier]) -> String { tiers.map(\.rawValue).joined(separator: ",") }

    /// The tiers to try for one segment, in order. Groq is dropped in Local-only mode;
    /// WhisperKit needs its switch on; Apple's recognizer is the "offline fallback" (always
    /// available in Local-only mode). Never empty — with everything off it's Groq alone
    /// (or Apple alone in Local-only), matching the app's behaviour before tiers existed.
    ///
    /// `preferred` is a one-off choice for a single meeting or recording: that engine goes
    /// first even when its Settings switch is off. Picking an on-device engine never falls
    /// back to the cloud (choosing it is a privacy decision); picking Groq keeps the rest of
    /// the order as fallbacks. In Local-only mode a Groq choice is ignored.
    static func candidates(order raw: String, localOnly: Bool, whisperKitEnabled: Bool, appleEnabled: Bool,
                           preferred: EngineTier? = nil) -> [EngineTier] {
        let list = parse(raw).filter { tier in
            switch tier {
            case .groq:       return !localOnly
            case .whisperKit: return whisperKitEnabled
            case .apple:      return appleEnabled || localOnly
            }
        }
        let base = list.isEmpty ? [localOnly ? EngineTier.apple : .groq] : list
        guard let first = preferred, !(localOnly && first == .groq) else { return base }
        return [first] + base.filter { $0 != first && (first == .groq || $0 != .groq) }
    }
}

// MARK: - Availability

extension EngineTier {
    /// Why this engine can't be picked right now (nil = it can). Shown beside the choice in
    /// the Start dialog and the re-transcribe / import pickers so a dead option is explained.
    @MainActor var unavailableReason: String? {
        let settings = AppSettings.shared
        switch self {
        case .groq:
            if settings.localOnlyMode { return "Local-only mode is on" }
            return KeychainService.groqAPIKey() == nil ? "no Groq key" : nil
        case .whisperKit:
            return WhisperKitEngine.isDownloaded(settings.whisperKitModel) ? nil : "model not downloaded"
        case .apple:
            return nil
        }
    }

    /// The engine a segment would go to first under the user's settings — the default pick
    /// in the Start dialog.
    @MainActor static var settingsDefault: EngineTier {
        let settings = AppSettings.shared
        return EngineOrder.candidates(order: settings.transcriptionOrder, localOnly: settings.localOnlyMode,
                                      whisperKitEnabled: settings.whisperKitEnabled,
                                      appleEnabled: settings.offlineFallback).first ?? .groq
    }
}
