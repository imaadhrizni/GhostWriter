import XCTest
@testable import GhostWriter

/// The sidecar's one tricky part: positions in the audio exclude paused time.
final class RecordingSidecarTests: XCTestCase {

    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    func testOffsetsSkipPausedTime() {
        let r = RecordingSidecarRecorder()
        r.begin(at: t0)
        r.record(speaker: "You", capturedAt: t0.addingTimeInterval(10), seconds: 5, engine: "A")
        r.setPaused(true, at: t0.addingTimeInterval(60))
        r.setPaused(false, at: t0.addingTimeInterval(160))       // 100 s pause
        r.record(speaker: "Them", capturedAt: t0.addingTimeInterval(170), seconds: 4, engine: "B")
        let s = r.build(audio: "m.m4a", endedAt: t0.addingTimeInterval(200))
        XCTAssertEqual(s.segments.map(\.audioStart), [10, 70])    // 170 s on the clock − 100 s paused
        XCTAssertEqual(s.pauses, [.init(at: 60, seconds: 100)])
        XCTAssertEqual(s.duration, 100, accuracy: 0.001)          // 200 − 100
    }

    func testOpenPauseIsClosedAtTheEndAndOldSegmentsAreDropped() {
        let r = RecordingSidecarRecorder()
        r.begin(at: t0)
        r.record(speaker: "You", capturedAt: t0.addingTimeInterval(-5), seconds: 1, engine: "A")   // before the meeting
        r.setPaused(true, at: t0.addingTimeInterval(30))
        let s = r.build(audio: "m.m4a", endedAt: t0.addingTimeInterval(50))
        XCTAssertTrue(s.segments.isEmpty)
        XCTAssertEqual(s.pauses, [.init(at: 30, seconds: 20)])
        XCTAssertEqual(s.duration, 30, accuracy: 0.001)
    }

    func testWriteAndReadRoundTrip() throws {
        let audio = FileManager.default.temporaryDirectory.appendingPathComponent("rt-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: RecordingSidecar.url(for: audio)) }
        let r = RecordingSidecarRecorder()
        r.begin(at: Date(timeIntervalSince1970: 1_000_000))
        r.record(speaker: "You", capturedAt: Date(timeIntervalSince1970: 1_000_012), seconds: 3, engine: "Groq Whisper (x)")
        let sidecar = r.build(audio: audio.lastPathComponent, endedAt: Date(timeIntervalSince1970: 1_000_060))
        try sidecar.write(for: audio)
        XCTAssertEqual(RecordingSidecar.read(for: audio), sidecar)
        XCTAssertEqual(RecordingSidecar.url(for: audio).pathExtension, "json")
    }
}
