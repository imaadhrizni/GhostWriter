import Foundation

// MARK: - Recording Sidecar
//
// A small JSON file written beside a meeting's retained recording (`Meeting_….m4a` →
// `Meeting_….json`) that says what is *in* the audio: where each transcribed segment sits in
// the recording, who spoke it, and which engine transcribed it. The note's lines are stamped
// with wall-clock time, but the recording leaves out paused stretches, so the two drift apart
// after a pause — the sidecar records positions in the audio itself, so a player, a synced
// transcript or a partial re-transcribe can seek exactly.
//
// Speakers are the two live channels ("You" = mic, "Them" = system audio, or a diarized name);
// the recording is one mixed stream, so this is the only place that attribution survives.

struct RecordingSidecar: Codable, Equatable {

    var version = 1
    /// File name of the recording this describes.
    var audio: String
    /// Wall-clock start of the meeting (the recording's time zero, to within a buffer or two).
    var startedAt: Date
    /// Seconds of audio in the recording (paused stretches excluded).
    var duration: Double
    /// Stretches the meeting was paused — dropped from the recording. `at` is the position in
    /// the audio where the pause fell; `seconds` is how long it lasted on the clock.
    var pauses: [Pause]
    var segments: [Segment]

    struct Pause: Codable, Equatable {
        var at: Double
        var seconds: Double
    }

    struct Segment: Codable, Equatable {
        /// Position in the recording where the speech starts, in seconds.
        var audioStart: Double
        /// Length of the speech sent for transcription. Silences inside a merged segment are
        /// not counted, so the true end is at least `audioStart + speechSeconds`; the next
        /// segment's start bounds it from above.
        var speechSeconds: Double
        var speaker: String
        /// `TranscriptionEngine.label`, e.g. "Groq Whisper (whisper-large-v3-turbo)".
        var engine: String
    }

    /// Where the sidecar for `audio` lives: the same name with a `.json` extension.
    static func url(for audio: URL) -> URL { audio.deletingPathExtension().appendingPathExtension("json") }

    func write(for audioURL: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: Self.url(for: audioURL), options: .atomic)
    }

    static func read(for audioURL: URL) -> RecordingSidecar? {
        guard let data = try? Data(contentsOf: url(for: audioURL)) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(RecordingSidecar.self, from: data)
    }
}

/// Collects the running meeting's segments and pauses (they arrive from many tasks and
/// queues, hence the lock), then builds the `RecordingSidecar` when the meeting ends.
final class RecordingSidecarRecorder: @unchecked Sendable {

    private let lock = NSLock()
    private var startedAt = Date()
    private var segments: [RecordingSidecar.Segment] = []
    private var pauses: [(from: Date, to: Date)] = []
    private var pausedSince: Date?

    /// Begin a new meeting; forgets the previous one.
    func begin(at start: Date) {
        lock.lock(); defer { lock.unlock() }
        startedAt = start; segments = []; pauses = []; pausedSince = nil
    }

    /// The meeting was paused or resumed (the recording skips paused time).
    func setPaused(_ paused: Bool, at now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        if paused {
            if pausedSince == nil { pausedSince = now }
        } else if let from = pausedSince {
            pauses.append((from, now)); pausedSince = nil
        }
    }

    /// One transcribed segment, captured at `capturedAt`, `seconds` of speech.
    func record(speaker: String, capturedAt: Date, seconds: Double, engine: String) {
        lock.lock(); defer { lock.unlock() }
        guard capturedAt >= startedAt else { return }      // a tail segment from the previous meeting
        segments.append(.init(audioStart: audioOffset(of: capturedAt), speechSeconds: seconds,
                              speaker: speaker, engine: engine))
    }

    /// The finished sidecar for `audio`, the meeting having ended at `end`.
    func build(audio: String, endedAt end: Date) -> RecordingSidecar {
        lock.lock(); defer { lock.unlock() }
        var closed = pauses
        if let from = pausedSince { closed.append((from, end)) }
        return RecordingSidecar(
            audio: audio, startedAt: startedAt,
            duration: max(0, audioOffset(of: end, pauses: closed)),
            pauses: closed.map { .init(at: audioOffset(of: $0.from, pauses: closed), seconds: $0.to.timeIntervalSince($0.from)) },
            segments: segments.sorted { $0.audioStart < $1.audioStart })
    }

    /// Seconds into the recording for wall-clock time `t`: elapsed time minus the paused time before it.
    private func audioOffset(of t: Date, pauses: [(from: Date, to: Date)]? = nil) -> Double {
        let paused = (pauses ?? self.pauses).reduce(0.0) { sum, p in
            sum + max(0, min(t, p.to).timeIntervalSince(p.from))
        }
        return max(0, t.timeIntervalSince(startedAt) - paused)
    }
}
