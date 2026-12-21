import SwiftUI
import AVFoundation
import AppKit

// MARK: - Recording workbench
//
// Open a retained recording in-app: play it, see its waveform (with who spoke when, from the
// recording's sidecar), drag to select a stretch, loop it, and transcribe just that stretch
// with the engine of your choice. The result can be copied or added to the linked note — it
// is never written over the note's existing transcript.

// MARK: Player

/// Playback, waveform peaks and the selected range for one recording.
@MainActor
final class RecordingPlayer: ObservableObject {

    let url: URL
    @Published private(set) var duration: Double = 0
    @Published private(set) var position: Double = 0
    @Published private(set) var isPlaying = false
    @Published private(set) var peaks: [Float] = []
    @Published private(set) var canPlay = true
    @Published var selection: ClosedRange<Double>?
    @Published var loopSelection = false
    @Published var rate: Float = 1 { didSet { player?.rate = rate } }

    private var player: AVAudioPlayer?
    private var timer: Timer?
    /// Set by "Play selection": pause when the playhead reaches it.
    private var stopAt: Double?

    init(url: URL) {
        self.url = url
        do {
            let p = try AVAudioPlayer(contentsOf: url)
            p.enableRate = true
            p.prepareToPlay()
            player = p
            duration = p.duration
        } catch {
            canPlay = false      // a format Core Audio can't open (e.g. ogg/opus)
        }
        let url = url
        Task { peaks = await Task.detached(priority: .utility) { Self.computePeaks(url: url) }.value }
    }

    // MARK: Transport

    func togglePlay() { isPlaying ? pause() : play() }

    func play() {
        guard let player else { return }
        stopAt = nil
        player.rate = rate
        if position >= duration - 0.05 { seek(to: 0) }
        player.play()
        startTimer()
    }

    /// Play from the start of the selection to its end (looping if Loop is on).
    func playSelection() {
        guard let player, let selection else { return }
        seek(to: selection.lowerBound)
        stopAt = selection.upperBound
        player.rate = rate
        player.play()
        startTimer()
    }

    func pause() {
        player?.pause()
        isPlaying = false
        timer?.invalidate(); timer = nil
    }

    func stop() { pause(); player = nil }

    func seek(to t: Double) {
        let clamped = min(max(0, t), max(0, duration))
        player?.currentTime = clamped
        position = clamped
    }

    func skip(_ seconds: Double) { seek(to: position + seconds) }

    private func startTimer() {
        isPlaying = true
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    private func tick() {
        guard let player else { return }
        position = player.currentTime
        if let selection, loopSelection, position >= selection.upperBound {
            seek(to: selection.lowerBound)
            stopAt = selection.upperBound
        } else if let stopAt, position >= stopAt {
            pause()
        } else if !player.isPlaying {
            pause()
        }
    }

    // MARK: Waveform

    /// Peak amplitude per bin (0…1), sampling every few frames — enough for a picture, cheap on long files.
    nonisolated static func computePeaks(url: URL, bins: Int = 800) -> [Float] {
        guard let file = try? AVAudioFile(forReading: url), file.length > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 65_536) else { return [] }
        let perBin = max(1, Int(file.length) / bins)
        var out = [Float](repeating: 0, count: bins)
        var consumed = 0
        while file.framePosition < file.length {
            guard (try? file.read(into: buffer, frameCount: 65_536)) != nil, buffer.frameLength > 0,
                  let samples = buffer.floatChannelData?[0] else { break }
            for i in stride(from: 0, to: Int(buffer.frameLength), by: 8) {
                let bin = min(bins - 1, (consumed + i) / perBin)
                out[bin] = max(out[bin], abs(samples[i]))
            }
            consumed += Int(buffer.frameLength)
        }
        let top = out.max() ?? 0
        return top > 0 ? out.map { $0 / top } : out
    }
}

// MARK: Waveform

/// Waveform with speaker bands, the selection and the playhead. Click to seek, drag to select.
private struct WaveformView: View {
    @ObservedObject var player: RecordingPlayer
    let segments: [RecordingSidecar.Segment]

    var body: some View {
        GeometryReader { geo in
            Canvas { ctx, size in draw(&ctx, size) }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { v in
                        guard abs(v.location.x - v.startLocation.x) > 3 else { return }
                        let a = time(v.startLocation.x, geo.size.width), b = time(v.location.x, geo.size.width)
                        player.selection = min(a, b)...max(a, b)
                    }
                    .onEnded { v in
                        if abs(v.location.x - v.startLocation.x) <= 3 { player.seek(to: time(v.location.x, geo.size.width)) }
                    })
        }
        .frame(height: 120)
        .accessibilityLabel("Waveform. Click to move the playhead, drag to select a range.")
    }

    private func time(_ x: CGFloat, _ width: CGFloat) -> Double {
        guard width > 0, player.duration > 0 else { return 0 }
        return min(max(0, Double(x / width)), 1) * player.duration
    }

    private func draw(_ ctx: inout GraphicsContext, _ size: CGSize) {
        let d = max(player.duration, 0.001)
        let bandHeight: CGFloat = segments.isEmpty ? 0 : 6
        let waveHeight = size.height - bandHeight - 2
        ctx.fill(Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 6), with: .color(.primary.opacity(0.05)))

        if let sel = player.selection {
            let r = CGRect(x: size.width * sel.lowerBound / d, y: 0,
                           width: max(2, size.width * (sel.upperBound - sel.lowerBound) / d), height: size.height)
            ctx.fill(Path(r), with: .color(.accentColor.opacity(0.22)))
        }

        let peaks = player.peaks
        if !peaks.isEmpty {
            let w = size.width / CGFloat(peaks.count)
            let playedBins = Int(CGFloat(peaks.count) * CGFloat(player.position / d))
            for (i, p) in peaks.enumerated() {
                let h = max(1, waveHeight * CGFloat(p))
                let bar = CGRect(x: CGFloat(i) * w, y: (waveHeight - h) / 2, width: max(1, w - 0.5), height: h)
                ctx.fill(Path(bar), with: .color(i <= playedBins ? .accentColor : .secondary.opacity(0.6)))
            }
        }

        for s in segments {   // who spoke when: blue = You, orange = anyone else
            let x = size.width * s.audioStart / d
            let w = max(2, size.width * s.speechSeconds / d)
            let band = CGRect(x: x, y: size.height - bandHeight, width: w, height: bandHeight)
            ctx.fill(Path(band), with: .color(s.speaker == "You" ? .blue : .orange))
        }

        let x = size.width * player.position / d
        ctx.fill(Path(CGRect(x: x - 0.75, y: 0, width: 1.5, height: size.height)), with: .color(.primary))
    }
}

// MARK: Workbench

struct RecordingWorkbench: View {
    let rec: RecordingsList.Rec
    @ObservedObject var store: CatalogStore
    @Environment(\.dismiss) private var dismiss

    @StateObject private var player: RecordingPlayer
    private let sidecar: RecordingSidecar?

    @State private var busy = false
    @State private var error: String?
    @State private var clip: Clip?
    @State private var notice = ""

    /// A transcribed selection.
    struct Clip {
        var text: String
        var engine: String
        var range: ClosedRange<Double>
        var speakers: [String]
    }

    init(rec: RecordingsList.Rec, store: CatalogStore) {
        self.rec = rec
        self.store = store
        _player = StateObject(wrappedValue: RecordingPlayer(url: rec.url))
        sidecar = RecordingSidecar.read(for: rec.url)
    }

    /// Longest stretch transcribed in one go — keeps a single request-heavy job from eating the Groq allowance.
    private static let maxSelection: Double = 20 * 60
    /// Context added each side of the selection so a word cut at the edge still transcribes.
    private static let pad: Double = 0.75

    // MARK: Body

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            if player.canPlay {
                WaveformView(player: player, segments: sidecar?.segments ?? [])
                readout
                transport
                Divider()
                transcribeSection
            } else {
                ContentUnavailableView {
                    Label("Can't play this format here", systemImage: "waveform.slash")
                } description: {
                    Text("macOS can't open \(rec.format) files in the player.")
                } actions: {
                    Button("Open in Default App") { NSWorkspace.shared.open(rec.url) }
                }
            }
        }
        .padding(16)
        .frame(minWidth: 680, minHeight: 560)
        .onDisappear { player.stop() }
    }

    private var header: some View {
        HStack(alignment: .top) {
            CatalogHeader(title: rec.title,
                          subtitle: [rec.account, rec.date.formatted(date: .abbreviated, time: .shortened), rec.format]
                              .compactMap { $0 }.joined(separator: " · "))
            Spacer()
            Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
        }
    }

    private var readout: some View {
        HStack(spacing: 12) {
            Text("\(clock(player.position)) / \(clock(player.duration))").monospacedDigit()
            if let sel = player.selection {
                Label("\(clock(sel.lowerBound))–\(clock(sel.upperBound)) · \(Int(sel.upperBound - sel.lowerBound)) s",
                      systemImage: "selection.pin.in.out").foregroundStyle(Color.accentColor)
                Text(speakerText(in: sel)).foregroundStyle(.secondary)
            } else {
                Text("Drag on the waveform to select a stretch").foregroundStyle(.secondary)
            }
            Spacer()
            if sidecar != nil {
                Label("You", systemImage: "circle.fill").foregroundStyle(.blue).labelStyle(.titleAndIcon)
                Label("Them", systemImage: "circle.fill").foregroundStyle(.orange).labelStyle(.titleAndIcon)
            }
        }
        .font(.caption)
    }

    private var transport: some View {
        HStack(spacing: 10) {
            Button { player.skip(-10) } label: { Image(systemName: "gobackward.10") }
                .help("Back 10 seconds").accessibilityLabel("Back 10 seconds")
            Button { player.togglePlay() } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill").frame(width: 18)
            }
            .keyboardShortcut(.space, modifiers: [])
            .help(player.isPlaying ? "Pause" : "Play").accessibilityLabel(player.isPlaying ? "Pause" : "Play")
            Button { player.skip(10) } label: { Image(systemName: "goforward.10") }
                .help("Forward 10 seconds").accessibilityLabel("Forward 10 seconds")
            Menu {
                Picker("Speed", selection: $player.rate) {
                    ForEach([Float(0.75), 1, 1.25, 1.5, 2], id: \.self) { Text("\($0, specifier: "%g")×").tag($0) }
                }.pickerStyle(.inline)
            } label: { Text("\(player.rate, specifier: "%g")×") }
                .menuStyle(.borderlessButton).fixedSize().help("Playback speed")
            Spacer()
            Button { player.playSelection() } label: { Label("Play Selection", systemImage: "play.rectangle") }
                .disabled(player.selection == nil)
            Toggle(isOn: $player.loopSelection) { Image(systemName: "repeat") }
                .toggleStyle(.button).disabled(player.selection == nil).help("Loop the selection")
                .accessibilityLabel("Loop selection")
            Button("Clear") { player.selection = nil; clip = nil }.disabled(player.selection == nil)
        }
        .buttonStyle(.bordered)
    }

    // MARK: Transcribe selection

    private var transcribeSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Transcribe selection").font(.headline)
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                RetranscribeMenu(title: "Transcribe Selection", systemImage: "text.badge.checkmark") { transcribe(engine: $0) }
                    .menuStyle(.borderlessButton).fixedSize()
                    .disabled(busy || !canTranscribe)
            }
            if let error { Text(error).font(.callout).foregroundStyle(.red) }
            if let clip {
                Text("\(clock(clip.range.lowerBound))–\(clock(clip.range.upperBound)) · \(clip.engine)"
                     + (clip.speakers.isEmpty ? "" : " · \(clip.speakers.joined(separator: ", "))"))
                    .font(.caption).foregroundStyle(.secondary)
                ScrollView {
                    Text(clip.text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(8)
                }
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
                .frame(minHeight: 110)
                HStack {
                    Button { copy(clip, withHeader: false) } label: { Label("Copy", systemImage: "doc.on.doc") }
                    Button { copy(clip, withHeader: true) } label: { Label("Copy with Timestamp", systemImage: "clock") }
                    if rec.note != nil {
                        Button { addToNote(clip) } label: { Label("Add to Note", systemImage: "text.append") }
                            .help("Appends this as a “Re-transcribed” section at the end of the linked note — the existing transcript is not changed")
                    }
                    Text(notice).font(.caption).foregroundStyle(.secondary)
                }
                .buttonStyle(.bordered)
            } else if !busy, error == nil {
                Text(canTranscribe
                     ? "Pick an engine to transcribe just the selected stretch. Nothing is saved until you copy it or add it to the note."
                     : "Select between 1 second and 20 minutes on the waveform first.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
    }

    private var canTranscribe: Bool {
        guard let sel = player.selection else { return false }
        let length = sel.upperBound - sel.lowerBound
        return length >= 1 && length <= Self.maxSelection
    }

    private func transcribe(engine: EngineTier?) {
        guard let sel = player.selection else { return }
        let range = max(0, sel.lowerBound - Self.pad)...min(player.duration, sel.upperBound + Self.pad)
        let speakers = speakerNames(in: sel)
        let url = rec.url
        busy = true; error = nil; clip = nil; notice = ""
        Task {
            defer { busy = false }
            do {
                let pcm = try await Task.detached(priority: .userInitiated) {
                    try AudioFileImporter.decodePCM16k(from: url, range: range)
                }.value
                let out = try await AudioImportService.shared.transcribeClip(pcm16k: pcm, engine: engine)
                let text = out.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { error = "No speech was recognised in that stretch."; return }
                clip = Clip(text: text, engine: out.engine, range: sel, speakers: speakers)
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    // MARK: Output

    private func copy(_ clip: Clip, withHeader: Bool) {
        let header = "[\(clock(clip.range.lowerBound))–\(clock(clip.range.upperBound))]"
            + (clip.speakers.isEmpty ? "" : " \(clip.speakers.joined(separator: ", ")):")
        Clipboard.plain(withHeader ? "\(header) \(clip.text)" : clip.text)
        notice = "Copied."
    }

    /// Append the clip as its own section at the end of the linked note.
    private func addToNote(_ clip: Clip) {
        guard let note = rec.note else { return }
        let who = clip.speakers.isEmpty ? "" : " · \(clip.speakers.joined(separator: ", "))"
        let block = "\n## Re-transcribed \(clock(clip.range.lowerBound))–\(clock(clip.range.upperBound))\n\n"
            + "*\(clip.engine)\(who)*\n\n\(clip.text)\n"
        let fileURL = store.url(of: note)
        guard let data = block.data(using: .utf8), let handle = try? FileHandle(forWritingTo: fileURL) else {
            notice = "Couldn't write to the note."
            return
        }
        handle.seekToEndOfFile(); handle.write(data); try? handle.close()
        notice = "Added to the note."
    }

    // MARK: Helpers

    /// Speakers whose transcribed speech overlaps `range`, in first-heard order (from the sidecar).
    private func speakerNames(in range: ClosedRange<Double>) -> [String] {
        var seen: [String] = []
        for s in sidecar?.segments ?? [] where s.audioStart <= range.upperBound && s.audioStart + s.speechSeconds >= range.lowerBound {
            if !seen.contains(s.speaker) { seen.append(s.speaker) }
        }
        return seen
    }

    private func speakerText(in range: ClosedRange<Double>) -> String {
        guard sidecar != nil else { return "no speaker data for this recording" }
        let names = speakerNames(in: range)
        return names.isEmpty ? "no speech recorded here" : names.joined(separator: ", ")
    }

    private func clock(_ seconds: Double) -> String {
        let s = Int(seconds.rounded())
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
                         : String(format: "%d:%02d", s / 60, s % 60)
    }
}
