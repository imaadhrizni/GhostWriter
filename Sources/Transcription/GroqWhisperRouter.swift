import Foundation

// MARK: - Groq Whisper Router
//
// Groq rotates its model line-up and its free-tier limits, so nothing here names a model
// or a number. Per segment it:
//   1. lists the Whisper models the *live* catalog offers (`ModelResolver`), the user's
//      pick first, then the rest — multilingual before English-only, full before turbo;
//   2. skips a model that is cooling down or whose request allowance is nearly spent
//      (`TranscriptionQuota`, learned from response headers) or whose audio-time budget
//      for the hour/day is nearly spent (this file: seconds are counted locally because
//      Groq's headers don't report them, and the limit is learned from the 429 text);
//   3. returns the first model with room — or the reason none has any, so the caller can
//      fall through to on-device engines.
//
// Allowances are per model, so a second Whisper model is a genuine extra allowance.
// Pure logic with an injected clock; the shared instance is thread-safe.

final class GroqWhisperRouter: @unchecked Sendable {

    static let shared = GroqWhisperRouter()

    /// A rolling audio-time window Groq enforces.
    enum Window: CaseIterable {
        case hour, day
        var span: TimeInterval { self == .hour ? 3600 : 86_400 }
        var noun: String { self == .hour ? "hourly" : "daily" }
    }

    /// The router's decision for one segment.
    enum Decision: Equatable {
        case use(String)
        case none(TranscriptionQuota.Reason)
    }

    private struct Ledger {
        var entries: [(at: Date, seconds: Double)] = []
        var limits: [Window: Double] = [:]      // learned from 429 bodies
    }

    /// A Diagnostics test aid: pretend Groq's allowance is nearly spent, to watch the app switch
    /// models, lengthen segments or go on-device without waiting for a real limit. Session-only
    /// by design (never saved), so it can't be left on by mistake across launches.
    enum Simulation: String, CaseIterable, Identifiable {
        case off = "Off"
        case chosenLow = "Chosen model near its limit"
        case allLow = "All Groq models near their limit"
        var id: String { rawValue }
    }

    private static let simLock = NSLock()
    private static var _simulation = Simulation.off
    static var simulation: Simulation {
        get { simLock.lock(); defer { simLock.unlock() }; return _simulation }
        set { simLock.lock(); _simulation = newValue; simLock.unlock() }
    }

    private let lock = NSLock()
    private var ledgers: [String: Ledger] = [:]
    private let quota: TranscriptionQuota

    init(quota: TranscriptionQuota = .shared) { self.quota = quota }

    // MARK: Ranking (pure)

    /// Whisper models to try, best first: `configured` (when offered), then the others
    /// ordered multilingual → English-only, full-size → turbo/distilled, then by id.
    /// With no catalog yet, just `configured`.
    static func rank(catalog: [String], configured: String) -> [String] {
        let whisper = catalog.filter { ModelResolver.Role.transcription.matches($0) }
        guard !whisper.isEmpty else { return configured.isEmpty ? [] : [configured] }
        func cost(_ id: String) -> Int {
            let m = id.lowercased()
            var c = 0
            if m.hasSuffix("-en") || m.contains("-en-") { c += 10 }
            if m.contains("distil") { c += 4 }
            if m.contains("turbo") { c += 2 }
            return c
        }
        let rest = whisper.filter { $0 != configured }.sorted { (cost($0), $0) < (cost($1), $1) }
        return (whisper.contains(configured) ? [configured] : []) + rest
    }

    /// The window and limit named by a 429 on audio time ("… seconds of audio per hour
    /// (ASH): Limit 7200, Used 7150, Requested 30"), else nil.
    static func audioLimit(in body: String) -> (window: Window, limit: Double)? {
        let b = body.lowercased()
        guard b.contains("seconds of audio") || b.contains("(ash)") || b.contains("(asd)"),
              let m = body.range(of: #"Limit (\d+(?:\.\d+)?)"#, options: .regularExpression),
              let limit = Double(body[m].filter { "0123456789.".contains($0) }) else { return nil }
        let window: Window = (b.contains("per day") || b.contains("(asd)")) ? .day : .hour
        return (window, limit)
    }

    // MARK: Ledger

    /// Count audio sent to `model` (call on every successful transcription).
    func record(model: String, seconds: Double, now: Date = Date()) {
        guard seconds > 0 else { return }
        lock.lock(); defer { lock.unlock() }
        var l = ledgers[model] ?? Ledger()
        l.entries.append((now, seconds))
        l.entries.removeAll { now.timeIntervalSince($0.at) > Window.day.span }
        ledgers[model] = l
    }

    /// Learn an audio-time limit from a 429 body.
    func noteRateLimited(model: String, body: String) {
        guard let (window, limit) = Self.audioLimit(in: body) else { return }
        lock.lock(); defer { lock.unlock() }
        var l = ledgers[model] ?? Ledger()
        l.limits[window] = limit
        ledgers[model] = l
    }

    /// Seconds sent to `model` inside `window`.
    func used(model: String, window: Window, now: Date = Date()) -> Double {
        lock.lock(); defer { lock.unlock() }
        return (ledgers[model]?.entries ?? []).filter { now.timeIntervalSince($0.at) <= window.span }
            .reduce(0) { $0 + $1.seconds }
    }

    /// The window whose learned limit `seconds` more audio would (nearly) exceed.
    /// Nothing is assumed until Groq has named a limit in a 429.
    func audioWindowExhausted(model: String, adding seconds: Double, now: Date = Date()) -> Window? {
        let limits: [Window: Double] = { lock.lock(); defer { lock.unlock() }; return ledgers[model]?.limits ?? [:] }()
        return Window.allCases.first { w in
            guard let limit = limits[w] else { return false }
            return used(model: model, window: w, now: now) + seconds > limit * 0.95
        }
    }

    // MARK: Strain

    /// How much of its allowance the *best-off* candidate has spent (0…1): the larger of its
    /// request share and its audio-time share of the hour/day (audio only once a limit is known).
    /// 0 when nothing is known yet.
    func strain(candidates: [String], now: Date = Date()) -> Double {
        if Self.simulation != .off { return 0.9 }
        let values: [Double] = candidates.map { model in
            var v = quota.usedFraction(model: model, now: now) ?? 0
            let limits: [Window: Double] = { lock.lock(); defer { lock.unlock() }; return ledgers[model]?.limits ?? [:] }()
            for (w, limit) in limits where limit > 0 { v = max(v, used(model: model, window: w, now: now) / limit) }
            return v
        }
        return values.min() ?? 0
    }

    // MARK: Routing

    /// Pick the model for a segment of `seconds` audio, or say why none has room.
    func route(candidates: [String], seconds: Double, now: Date = Date()) -> Decision {
        var firstReason: TranscriptionQuota.Reason?
        let sim = Self.simulation
        for (index, model) in candidates.enumerated() {
            if sim == .allLow || (sim == .chosenLow && index == 0) {
                firstReason = firstReason ?? .low(remaining: 2, limit: 100)
                continue
            }
            if let r = quota.reasonToAvoidCloud(model: model, now: now) {
                firstReason = firstReason ?? r
                continue
            }
            if let w = audioWindowExhausted(model: model, adding: seconds, now: now) {
                firstReason = firstReason ?? .audioBudget(hourly: w == .hour)
                continue
            }
            return .use(model)
        }
        return .none(firstReason ?? .coolingDown(seconds: 60))
    }

    /// The Whisper models to consider right now, per the live catalog and the user's pick.
    /// `extra` false limits it to the configured model.
    static func candidates(extra: Bool, configured: String) -> [String] {
        let primary = ModelResolver.shared.resolve(.transcription, configured: configured)
        guard extra else { return [primary] }
        let ranked = rank(catalog: ModelResolver.shared.catalogModels(for: .transcription), configured: primary)
        return ranked.isEmpty ? [primary] : ranked
    }

    /// The model an upload of `seconds` audio should use: the first with room, else the
    /// configured one (an import has no earlier tier to skip to — Groq will say if it's full).
    func modelForUpload(seconds: Double) -> String {
        let settings = AppSettings.shared
        let candidates = Self.candidates(extra: settings.groqExtraWhisper, configured: settings.transcriptionModel)
        guard settings.transcriptionQuotaRouting, case .use(let m) = route(candidates: candidates, seconds: seconds) else {
            return candidates.first ?? settings.transcriptionModel
        }
        return m
    }
}

// MARK: - Segment length

/// How long a live-meeting speech segment may grow before it is sent to Groq. Every segment
/// is one request and Groq caps requests per day, so longer segments stretch the allowance
/// (a held phrase appears later, and long segments give Whisper more context).
enum GroqSegmentLength: String, CaseIterable, Identifiable {
    case standard, long, auto
    var id: String { rawValue }

    var title: String {
        switch self {
        case .standard: return "Standard"
        case .long:     return "Long"
        case .auto:     return "Auto"
        }
    }

    /// The ceiling used for "Long".
    static let longSeconds: TimeInterval = 75
    /// Auto goes long above this share of the allowance spent, and returns below `autoRelease`.
    static let autoEngage = 0.5, autoRelease = 0.35

    /// Whether Auto should currently be long, given the allowance spent and where it was.
    static func autoIsLong(strain: Double, wasLong: Bool) -> Bool {
        wasLong ? strain > autoRelease : strain > autoEngage
    }
}

/// Resolves the live segment ceiling, caching the strain reading so the per-buffer audio
/// path stays cheap and latching Auto so it doesn't flap.
final class GroqSegmentPolicy: @unchecked Sendable {
    static let shared = GroqSegmentPolicy()
    private let lock = NSLock()
    private var longLatched = false
    private var checkedAt = Date.distantPast

    func maxSeconds(now: Date = Date()) -> TimeInterval {
        let s = AppSettings.shared
        let standard = s.maxSegmentSeconds
        guard !s.localOnlyMode, EngineOrder.parse(s.transcriptionOrder).first == .groq else { return standard }
        switch GroqSegmentLength(rawValue: s.groqSegmentLength) ?? .auto {
        case .standard: return standard
        case .long:     return max(standard, GroqSegmentLength.longSeconds)
        case .auto:
            lock.lock(); defer { lock.unlock() }
            if now.timeIntervalSince(checkedAt) >= 5 {
                checkedAt = now
                let strain = GroqWhisperRouter.shared.strain(
                    candidates: GroqWhisperRouter.candidates(extra: s.groqExtraWhisper, configured: s.transcriptionModel), now: now)
                longLatched = GroqSegmentLength.autoIsLong(strain: strain, wasLong: longLatched)
            }
            return longLatched ? max(standard, GroqSegmentLength.longSeconds) : standard
        }
    }
}
