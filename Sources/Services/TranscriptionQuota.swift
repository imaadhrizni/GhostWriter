import Foundation

// MARK: - Transcription Quota
//
// Groq's free tier caps Whisper by requests per day (and audio minutes per hour/day),
// and a live meeting sends a request per speech segment — hundreds a day. This tracks
// what Groq says is left so the app can move to on-device transcription *before* it
// hits the wall, instead of finding out from a 429 mid-meeting.
//
// Where the numbers come from: every Groq response carries `x-ratelimit-limit-requests`
// (the daily allowance) and `x-ratelimit-remaining-requests`. The allowance refills
// continuously like a token bucket (`limit / 86400` per second), so the remaining count
// is *estimated* forward in time — otherwise, once we stopped sending, we would never
// learn it had recovered. A 429 adds a hard cool-down for the server's `retry-after`
// (the hourly audio-minute caps surface this way).
//
// Pure and clock-injected so it can be tested; the shared instance is thread-safe.

final class TranscriptionQuota: @unchecked Sendable {

    static let shared = TranscriptionQuota()

    /// Why the cloud should be avoided right now.
    enum Reason: Equatable {
        case low(remaining: Int, limit: Int)     // the daily request allowance is nearly spent
        case coolingDown(seconds: Int)           // Groq told us to wait (a 429)
        case audioBudget(hourly: Bool)           // the hour's / day's audio-time allowance is nearly spent
    }

    private struct State {
        var limit: Int?
        var remaining: Double?
        var asOf = Date.distantPast
        var coolUntil: Date?
        var avoiding = false        // inside the low-allowance band (hysteresis)
    }

    private let lock = NSLock()
    private var models: [String: State] = [:]
    private var announced = false

    // MARK: Learning

    /// Record the rate-limit headers of a transcription response.
    func note(model: String, headers: (String) -> String?, now: Date = Date()) {
        guard let limit = headers("x-ratelimit-limit-requests").flatMap({ Int($0) }), limit > 0,
              let remaining = headers("x-ratelimit-remaining-requests").flatMap({ Int($0) }) else { return }
        lock.lock(); defer { lock.unlock() }
        var s = models[model] ?? State()
        s.limit = limit
        s.remaining = Double(remaining)
        s.asOf = now
        models[model] = s
    }

    /// Groq answered 429: stay off the cloud for its `retry-after` (a minute if it gave none).
    func noteRateLimited(model: String, retryAfter: TimeInterval?, now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        var s = models[model] ?? State()
        s.coolUntil = now.addingTimeInterval(min(max(retryAfter ?? 60, 5), 3600))
        models[model] = s
    }

    // MARK: Deciding

    /// Requests to keep in hand: 5% of the allowance, at least two.
    static func reserve(forLimit limit: Int) -> Int { max(2, limit / 20) }

    /// The reason to avoid the cloud for `model` now, or nil when it is fine to use.
    ///
    /// Hysteresis: once the allowance falls to the reserve we stay away until it has
    /// refilled to *twice* the reserve. Without it the estimate would sit on the
    /// threshold — one refilled request, one Groq segment, back below it — and a meeting
    /// would flip between engines every few minutes.
    func reasonToAvoidCloud(model: String, now: Date = Date()) -> Reason? {
        lock.lock(); defer { lock.unlock() }
        guard var s = models[model] else { return nil }
        defer { models[model] = s }
        if let until = s.coolUntil, until > now { return .coolingDown(seconds: Int(until.timeIntervalSince(now).rounded(.up))) }
        guard let limit = s.limit, let remaining = s.remaining else { return nil }
        let refilled = Int(min(Double(limit), remaining + now.timeIntervalSince(s.asOf) * Double(limit) / 86_400))
        let reserve = Self.reserve(forLimit: limit)
        if s.avoiding { if refilled >= reserve * 2 { s.avoiding = false } }
        else if refilled <= reserve { s.avoiding = true }
        return s.avoiding ? .low(remaining: max(0, refilled), limit: limit) : nil
    }

    /// Share (0…1) of `model`'s request allowance spent, refill included; nil until Groq has told us.
    func usedFraction(model: String, now: Date = Date()) -> Double? {
        lock.lock(); defer { lock.unlock() }
        guard let s = models[model], let limit = s.limit, let remaining = s.remaining else { return nil }
        let refilled = min(Double(limit), remaining + now.timeIntervalSince(s.asOf) * Double(limit) / 86_400)
        return max(0, min(1, 1 - refilled / Double(limit)))
    }

    /// True the first time it's called after the cloud was last fine — so the "switching
    /// to on-device" notice is raised once per episode, not once per segment.
    func claimAnnouncement(avoiding: Bool) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if !avoiding { announced = false; return false }
        if announced { return false }
        announced = true
        return true
    }
}
