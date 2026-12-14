import Foundation

// MARK: - Segment Packer
//
// A live meeting sends each stretch of speech to Whisper as its own request, cut at
// every pause. Short utterances ("yeah", "okay, so…") are a quarter of the requests
// but only ~4% of the audio — and Groq's free tier caps *requests* per day (100 from
// 14 December), not audio. Packing holds a short segment back and merges it with the
// next one from the same speaker, so the same speech costs fewer requests (and
// Whisper gets more context per call, which tends to help accuracy too).
//
// How long it waits: a held segment is released after `holdSeconds` of silence — but
// if speech *starts* in that window it is kept until that speech ends (at most
// `maxHoldSeconds`) and merged into it. Only short segments ever wait; a normal one
// goes out at once. Replayed over a real fortnight of meetings this saves about 18% of
// requests; the short phrases it merges appear a median 13 s later (p90 25 s). That is
// the whole trade, which is why it is a setting.
//
// Pure and clock-injected; one packer per audio channel, confined to that channel's queue.

struct SegmentPacker {

    struct Segment {
        var audio: Data            // 16 kHz, 16-bit, mono PCM
        var capturedAt: Date
        var speaker: String

        /// Duration in seconds (32,000 bytes per second).
        var seconds: Double { AudioTranscoder.seconds(ofPCMBytes: audio.count) }
    }

    /// Merged segments are never longer than this (Whisper's comfortable ~25 s).
    var maxSeconds: Double = 25
    /// Segments shorter than this are held for a neighbour.
    var shortSeconds: Double = 8
    /// A short segment is sent alone if no speech begins within this long of it being held.
    var holdSeconds: TimeInterval = 5
    /// Upper bound on any wait, once speech has begun (a safety net for speech that never flushes).
    var maxHoldSeconds: TimeInterval = 30
    /// Silence put between merged parts so the phrase boundary stays audible.
    static let gap = Data(count: 8_000)   // 0.25 s

    private var held: (segment: Segment, since: Date)?
    private var speechBegan = false     // speech started since the segment was held

    /// Speech has just begun on this channel — a held segment should wait for it.
    mutating func speechStarted() { if held != nil { speechBegan = true } }

    /// A segment the voice detector just closed. Returns the segments to send now.
    mutating func offer(_ segment: Segment, now: Date) -> [Segment] {
        var ready: [Segment] = []
        if let h = held {
            held = nil; speechBegan = false
            let combined = h.segment.seconds + AudioTranscoder.seconds(ofPCMBytes: Self.gap.count) + segment.seconds
            if h.segment.speaker == segment.speaker, combined <= maxSeconds {
                var merged = h.segment
                merged.audio.append(Self.gap)
                merged.audio.append(segment.audio)
                if merged.seconds < shortSeconds { held = (merged, now); return [] }   // still short: wait again from now
                return [merged]
            }
            ready.append(h.segment)        // different speaker, or too long to merge — send what we held
        }
        if segment.seconds < shortSeconds { held = (segment, now); speechBegan = false } else { ready.append(segment) }
        return ready
    }

    /// Release the held segment once it has waited long enough. Call on every audio tick.
    mutating func releaseDue(now: Date) -> Segment? {
        guard let h = held,
              now.timeIntervalSince(h.since) >= (speechBegan ? maxHoldSeconds : holdSeconds) else { return nil }
        held = nil; speechBegan = false
        return h.segment
    }

    /// Take whatever is held now (meeting end, pause).
    mutating func drain() -> Segment? {
        defer { held = nil; speechBegan = false }
        return held?.segment
    }
}
