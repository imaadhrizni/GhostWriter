import Foundation

// MARK: - WhisperKit Policy
//
// The pure decisions around the on-device Whisper tier (kept free of the WhisperKit import
// so they can be tested on their own): which models are offered, when the tier should
// step aside after failing or running too slowly, and which silence "hallucinations" to
// drop. `WhisperKitEngine` owns the model; `OfflineTranscriber` asks this for permission.

/// A Whisper model GhostWriter offers for the on-device tier.
struct WhisperKitModel: Identifiable, Equatable, Sendable {
    /// WhisperKit variant name in the `argmaxinc/whisperkit-coreml` repo.
    let id: String
    let title: String
    let sizeMB: Int
    let note: String

    static let all: [WhisperKitModel] = [
        .init(id: "openai_whisper-large-v3-v20240930_turbo_632MB", title: "Large v3 Turbo", sizeMB: 632,
              note: "Near-Groq quality, ~10× faster than real time. Recommended."),
        .init(id: "openai_whisper-small_216MB", title: "Small", sizeMB: 216,
              note: "Lightest and fastest; noticeably weaker on names and accents."),
        .init(id: "openai_whisper-large-v3_947MB", title: "Large v3", sizeMB: 947,
              note: "Highest accuracy; slower and uses the most memory.")
    ]
    static let defaultID = all[0].id

    static func model(for id: String) -> WhisperKitModel { all.first { $0.id == id } ?? all[0] }
}

/// Decides whether the WhisperKit tier should be tried for the next segment. After a few
/// failures in a row, or when it can't keep up with the speech, it steps aside for a while
/// so the live transcript never lags or retries a broken engine on every segment.
struct WhisperKitGovernor: Sendable {
    static let failureLimit = 3
    static let pause: TimeInterval = 300
    /// Processing time ÷ audio time above which the engine can't keep up live.
    static let slowRatio = 0.8
    /// Slow results needed in a row before demoting (one cold start shouldn't count).
    static let slowLimit = 3

    private(set) var failures = 0
    private(set) var slowRuns = 0
    private(set) var pausedUntil: Date?

    func isAvailable(now: Date = Date()) -> Bool {
        guard let until = pausedUntil else { return true }
        return now >= until
    }

    mutating func noteSuccess(audioSeconds: Double, tookSeconds: Double, now: Date = Date()) {
        failures = 0
        if audioSeconds >= 3, tookSeconds / audioSeconds > Self.slowRatio {
            slowRuns += 1
            if slowRuns >= Self.slowLimit { pause(now) }
        } else {
            slowRuns = 0
        }
    }

    mutating func noteFailure(now: Date = Date()) {
        failures += 1
        if failures >= Self.failureLimit { pause(now) }
    }

    private mutating func pause(_ now: Date) {
        pausedUntil = now.addingTimeInterval(Self.pause)
        failures = 0
        slowRuns = 0
    }
}

enum WhisperKitText {
    /// Whisper invents these on silence or noise. A result that is *only* one of them is
    /// treated as "no speech" rather than text.
    private static let hallucinations: Set<String> = [
        "thank you", "thanks for watching", "thank you for watching", "you", "bye", "bye bye",
        "thanks", "thank you so much", "subtitles by the amara.org community"
    ]

    /// Tidy Whisper output: drop bracketed sound tags ("[BLANK_AUDIO]", "(music)"), collapse
    /// whitespace, and return "" for a lone silence hallucination.
    static func clean(_ raw: String) -> String {
        var text = raw
        for pattern in [#"\[[^\]]*\]"#, #"\([^)]*\)"#, #"<\|[^|]*\|>"#, #"\*[^*\n]{0,40}\*"#, #"[♪♫]+"#] {
            text = text.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        text = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        text = collapseRepeats(text)
        let bare = text.lowercased().trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.whitespaces))
        return hallucinations.contains(bare) ? "" : text
    }

    /// Whisper sometimes loops ("I am not eating. I am not eating. …"). Keep a sentence at most
    /// twice in a row.
    static func collapseRepeats(_ text: String) -> String {
        var out: [Substring] = []
        var run = 0
        for sentence in text.split(omittingEmptySubsequences: true, whereSeparator: { ".!?".contains($0) }) {
            let key = sentence.trimmingCharacters(in: .whitespaces).lowercased()
            if let last = out.last, last.trimmingCharacters(in: .whitespaces).lowercased() == key { run += 1 } else { run = 1 }
            if run <= 2 { out.append(sentence) }
        }
        let joined = out.map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: ". ")
        // Nothing was repeated → return the text untouched (keeps its original punctuation).
        return out.count == text.split(omittingEmptySubsequences: true, whereSeparator: { ".!?".contains($0) }).count ? text : joined + "."
    }

    /// The prompt handed to Whisper to bias spelling — the user's glossary terms only, as a
    /// short natural phrase. Whisper treats the prompt as text that came just before the
    /// audio, so a long list of loose words (e.g. capitalized words scraped from the recent
    /// transcript) makes it garble, truncate or recite the list instead of transcribing.
    /// Empty when there is no glossary.
    static func prompt(glossary terms: [String]) -> String {
        let list = terms.prefix(25).joined(separator: ", ")
        return list.isEmpty ? "" : "Glossary: \(list)."
    }
}
