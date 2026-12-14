import SwiftUI

// MARK: - WhisperKit Settings
//
// The on-device Whisper controls: enable, pick a model, download it (with progress), load
// or delete it, and run a quick speed check. Lives in Settings ▸ Transcription ▸ Whisper on
// this Mac; the rarely-changed options sit under Advanced.

struct WhisperKitSettingsView: View {
    @ObservedObject private var settings = AppSettings.shared
    @State private var state: WhisperKitEngine.State = .notDownloaded
    @State private var progress = 0.0
    @State private var diskBytes: Int64 = 0
    @State private var testResult: String?
    @State private var testing = false

    private var model: WhisperKitModel { WhisperKitModel.model(for: settings.whisperKitModel) }

    var body: some View {
        Toggle("On-device Whisper (WhisperKit)", isOn: $settings.whisperKitEnabled)
            .onChange(of: settings.whisperKitEnabled) { _, enabled in
                if enabled, WhisperKitEngine.isDownloaded(settings.whisperKitModel) {
                    Task { await WhisperKitEngine.shared.warmUp(variant: settings.whisperKitModel) }
                }
                refresh()
            }
        Text("The same Whisper family as Groq, run on this Mac — no network, no quota, about 10× faster than real time. Its place in the order is set under Engines; a segment moves on if the model isn't ready, fails or can't keep up.")
            .font(.caption).foregroundColor(.secondary)

        if settings.whisperKitEnabled {
            Divider()

            Picker("Model", selection: $settings.whisperKitModel) {
                ForEach(WhisperKitModel.all) { Text("\($0.title) · \($0.sizeMB) MB").tag($0.id) }
            }
            .onChange(of: settings.whisperKitModel) {
                Task { await WhisperKitEngine.shared.unload() }
                testResult = nil; refresh()
            }
            Text(model.note).font(.caption).foregroundColor(.secondary)

            HStack(spacing: 10) {
                statusLabel
                Spacer()
                actionButtons
            }
            if case .downloading = state {
                ProgressView(value: progress).progressViewStyle(.linear)
            }
            if case .failed(let message) = state {
                Label(message, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundColor(.orange)
            }
            if let testResult {
                Text(testResult).font(.caption).foregroundColor(.secondary).textSelection(.enabled)
            }

            DisclosureGroup("Advanced") {
                VStack(alignment: .leading, spacing: 8) {
                    Stepper(value: $settings.whisperKitUnloadMinutes, in: 0...120, step: 5) {
                        Text(settings.whisperKitUnloadMinutes == 0
                             ? "Keep the model in memory"
                             : "Free memory after \(settings.whisperKitUnloadMinutes) min idle")
                    }
                    Text("A loaded model holds about 1 GB of RAM and reloads in the background when next needed; segments meanwhile use the next engine.")
                        .font(.caption).foregroundColor(.secondary)

                    Toggle("Filter uncertain speech", isOn: $settings.whisperKitFilterUncertain)
                    Text("Off: Whisper keeps whatever it hears, so Tamil or mixed-language speech shows up instead of leaving gaps (an odd invented word on music can slip through). On: Whisper drops segments it is unsure of — fewer invented words, more gaps. Loops and lone “Thank you.” results are removed either way.")
                        .font(.caption).foregroundColor(.secondary)
                }
                .padding(.top, 6)
            }
        }
        // Loading and downloading finish in the background, so keep the status row honest
        // while this pane is on screen.
        EmptyView().task {
            while !Task.isCancelled {
                refresh()
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }

    // MARK: Pieces

    @ViewBuilder private var statusLabel: some View {
        switch state {
        case .notDownloaded:
            Label("Not downloaded (\(model.sizeMB) MB)", systemImage: "arrow.down.circle").foregroundColor(.secondary)
        case .downloading:
            Label("Downloading… \(Int(progress * 100))%", systemImage: "arrow.down.circle.fill").foregroundColor(.accentColor)
        case .downloaded:
            Label("Downloaded · \(sizeText) — loads when needed", systemImage: "checkmark.circle").foregroundColor(.secondary)
        case .loading:
            Label("Loading into memory…", systemImage: "hourglass").foregroundColor(.accentColor)
        case .ready:
            Label("Ready · \(sizeText)", systemImage: "checkmark.circle.fill").foregroundColor(.green)
        case .failed:
            Label("Unavailable", systemImage: "xmark.circle").foregroundColor(.orange)
        }
    }

    @ViewBuilder private var actionButtons: some View {
        switch state {
        case .notDownloaded, .failed:
            Button("Download \(model.sizeMB) MB") { download() }
        case .downloading, .loading:
            ProgressView().controlSize(.small)
        case .downloaded, .ready:
            Button(testing ? "Testing…" : "Test speed") { runTest() }.disabled(testing)
            Button("Delete", role: .destructive) {
                Task { await WhisperKitEngine.shared.delete(variant: settings.whisperKitModel); testResult = nil; refresh() }
            }
        }
    }

    private var sizeText: String { ByteCountFormatter.string(fromByteCount: diskBytes, countStyle: .file) }

    // MARK: Actions

    private func refresh() {
        let variant = settings.whisperKitModel
        Task {
            await WhisperKitEngine.shared.refreshState(variant: variant)
            let current = await WhisperKitEngine.shared.state
            let bytes = WhisperKitEngine.diskUsage(of: variant)
            await MainActor.run { state = current; diskBytes = bytes }
        }
    }

    private func download() {
        let variant = settings.whisperKitModel
        state = .downloading(0); progress = 0
        Task {
            do {
                try await WhisperKitEngine.shared.download(variant: variant) { p in
                    DispatchQueue.main.async { progress = p }
                }
                await WhisperKitEngine.shared.warmUp(variant: variant)
                // Poll until the background load settles so the row reads "Ready".
                for _ in 0..<120 {
                    let s = await WhisperKitEngine.shared.state
                    if s != .loading { break }
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }
            } catch {
                Log.api.warning("⚠️ WhisperKit download failed (\(error.localizedDescription))")
            }
            refresh()
        }
    }

    /// Speak a sentence with the system voice, transcribe it on-device, report speed and text.
    private func runTest() {
        testing = true; testResult = nil
        let variant = settings.whisperKitModel
        Task {
            let result = await WhisperKitSelfTest.run(variant: variant)
            await MainActor.run { testResult = result; testing = false }
            refresh()
        }
    }
}

/// A short end-to-end check of the on-device Whisper tier using the system's own voice.
enum WhisperKitSelfTest {
    static func run(variant: String) async -> String {
        let sentence = "Let's sync on the Acme onboarding timeline. Priya will send the migration plan by Friday."
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("gw-wk-test-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let aiff = dir.appendingPathComponent("t.aiff"), wav = dir.appendingPathComponent("t.wav")
        guard run("/usr/bin/say", ["-o", aiff.path, sentence]),
              run("/usr/bin/afconvert", ["-f", "WAVE", "-d", "LEI16@16000", "-c", "1", aiff.path, wav.path]),
              let data = try? Data(contentsOf: wav), data.count > 44 else {
            return "Couldn't prepare a test clip."
        }
        let pcm = data.dropFirst(44)   // canonical 44-byte WAV header
        let seconds = AudioTranscoder.seconds(ofPCMBytes: pcm.count)
        do {
            await WhisperKitEngine.shared.warmUp(variant: variant)
            for _ in 0..<120 where await WhisperKitEngine.shared.state == .loading { try? await Task.sleep(nanoseconds: 500_000_000) }
            let started = Date()
            let text = try await WhisperKitEngine.shared.transcribe(
                pcm: Data(pcm), variant: variant, language: AppSettings.shared.transcriptionLanguage,
                glossary: ["Acme", "Priya"], idleUnloadMinutes: AppSettings.shared.whisperKitUnloadMinutes,
                translate: AppSettings.shared.translateToEnglish, filterUncertain: AppSettings.shared.whisperKitFilterUncertain)
            let took = Date().timeIntervalSince(started)
            return String(format: "%.1f s of speech in %.1f s (%.0f× real time): “%@”", seconds, took, seconds / max(took, 0.01), text)
        } catch {
            return "Test failed: \(error.localizedDescription)"
        }
    }

    private static func run(_ tool: String, _ args: [String]) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool); p.arguments = args
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        do { try p.run(); p.waitUntilExit(); return p.terminationStatus == 0 } catch { return false }
    }
}
