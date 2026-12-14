import Foundation

// MARK: - API Usage Log
//
// A per-call record of every Groq request the app makes — the detailed "where /
// when / which / how much" behind the aggregate counters in UsageStats. Each
// chat and transcription call appends one entry (feature label, model, tokens
// or audio seconds, estimated cost, success/failure) so the user can audit
// exactly what hit the API and from which feature.
//
// Thread-safe (recorded from the background API clients); persisted to
// Application Support (rebuildable, capped ring buffer). A `didLog` notification
// (on the main queue) lets open views refresh live.
final class APIUsageLog {
    static let shared = APIUsageLog()

    /// Posted on the main queue after each entry is recorded.
    static let didLog = Notification.Name("APIUsageLogDidLog")

    enum Kind: String, Codable { case chat, transcription }

    struct Entry: Codable, Identifiable {
        var id = UUID()
        var date: Date
        var kind: Kind
        /// The feature that made the call — "Meeting summary", "Live brief", …
        var source: String
        var model: String
        var inputTokens: Int      // chat only
        var outputTokens: Int     // chat only
        var audioSeconds: Double  // transcription only
        var costUSD: Double
        var ok: Bool
        /// HTTP status of a failed call (nil for success or a transport error).
        /// Optional so logs written before this field existed still decode.
        var status: Int?
        /// Why a failed call failed — Groq's error text or the transport error,
        /// trimmed. Never contains the request (prompt/transcript) content.
        var failure: String?
        /// Round-trip time in milliseconds, when measured.
        var latencyMs: Int?
    }

    private let queue = DispatchQueue(label: "com.ghostwriter.apiusagelog")
    private var model: [Entry] = []
    private let url: URL
    private let maxEntries = 2000

    private init() {
        url = AppPaths.support().appendingPathComponent("APIUsageLog.json")
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode([Entry].self, from: data) {
            model = decoded
        }
    }

    // MARK: Read

    /// All entries, newest first.
    var entries: [Entry] { queue.sync { model.reversed() } }

    // MARK: Record

    func recordChat(source: String, model modelID: String,
                    inputTokens: Int, outputTokens: Int, ok: Bool = true,
                    status: Int? = nil, failure: String? = nil, latencyMs: Int? = nil) {
        let cost = GroqPricing.chatCost(inputTokens: inputTokens, outputTokens: outputTokens)
        append(Entry(date: Date(), kind: .chat, source: source, model: modelID,
                     inputTokens: inputTokens, outputTokens: outputTokens,
                     audioSeconds: 0, costUSD: cost, ok: ok,
                     status: status, failure: failure, latencyMs: latencyMs))
    }

    func recordTranscription(source: String, model modelID: String,
                             audioSeconds: Double, ok: Bool = true,
                             status: Int? = nil, failure: String? = nil, latencyMs: Int? = nil) {
        let cost = GroqPricing.audioCost(seconds: audioSeconds)
        append(Entry(date: Date(), kind: .transcription, source: source, model: modelID,
                     inputTokens: 0, outputTokens: 0,
                     audioSeconds: audioSeconds, costUSD: cost, ok: ok,
                     status: status, failure: failure, latencyMs: latencyMs))
    }

    /// A call served on this Mac — Apple's speech or language model. Logged so the call log
    /// shows the whole picture (what Groq did, and what it didn't), at no cost.
    func recordOnDevice(kind: Kind, source: String, model modelID: String,
                        audioSeconds: Double = 0, inputChars: Int = 0, outputChars: Int = 0,
                        ok: Bool = true, failure: String? = nil, latencyMs: Int? = nil) {
        append(Entry(date: Date(), kind: kind, source: source, model: modelID,
                     inputTokens: inputChars / 4, outputTokens: outputChars / 4,
                     audioSeconds: audioSeconds, costUSD: 0, ok: ok,
                     status: nil, failure: failure, latencyMs: latencyMs))
    }

    func clear() {
        queue.sync { model.removeAll(); persist() }
        NotificationCenter.default.post(name: Self.didLog, object: nil)
    }

    // MARK: Aggregates

    /// Total cost / call count grouped by a key (e.g. source or model).
    func totals(by key: (Entry) -> String) -> [(key: String, count: Int, cost: Double)] {
        let all = entries
        var buckets: [String: (Int, Double)] = [:]
        for e in all {
            let k = key(e)
            let cur = buckets[k] ?? (0, 0)
            buckets[k] = (cur.0 + 1, cur.1 + e.costUSD)
        }
        return buckets.map { ($0.key, $0.value.0, $0.value.1) }
            .sorted { $0.cost > $1.cost }
    }

    // MARK: Private

    private func append(_ entry: Entry) {
        queue.sync {
            model.append(entry)
            if model.count > maxEntries { model.removeFirst(model.count - maxEntries) }
            persist()
        }
        NotificationCenter.default.post(name: Self.didLog, object: nil)
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(model) { try? data.write(to: url, options: .atomic) }
    }
}
