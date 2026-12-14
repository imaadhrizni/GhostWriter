import SwiftUI

// MARK: - Transcription
//
// Everything about turning speech into text, in one place: which engines run and in what
// order, the on-device Whisper model, the spoken language, and how the note records which
// engine did what. Groups are ordered the way a user thinks about it — engines first, then
// the detail of each — and anything that doesn't apply (Local-only mode, WhisperKit off, no
// local fallback) is hidden rather than shown disabled.

struct TranscriptionPane: View {
    @ObservedObject private var settings = AppSettings.shared

    private static let groqModels = [
        "whisper-large-v3",
        "whisper-large-v3-turbo",
        "distil-whisper-large-v3-en",
    ]

    /// Common Whisper-supported languages for the picker. Empty code = auto-detect
    /// (no `language` param sent, so Whisper identifies it per recording).
    private static let languages: [(code: String, name: String)] = [
        ("",   "Auto-detect"),
        ("en", "English"),   ("es", "Spanish"),    ("fr", "French"),
        ("de", "German"),    ("it", "Italian"),    ("pt", "Portuguese"),
        ("nl", "Dutch"),     ("ru", "Russian"),    ("zh", "Chinese"),
        ("ja", "Japanese"),  ("ko", "Korean"),     ("hi", "Hindi"),
        ("ar", "Arabic"),    ("ta", "Tamil"),      ("si", "Sinhala"),
        ("bn", "Bengali"),   ("tr", "Turkish"),    ("pl", "Polish"),
        ("uk", "Ukrainian"), ("id", "Indonesian"), ("vi", "Vietnamese"),
    ]

    /// The language options, ensuring the currently-stored code is always present
    /// (an unrecognized custom ISO code shows as "<code> (custom)").
    private static func languageOptions(including current: String) -> [(code: String, name: String)] {
        var opts = languages
        if !current.isEmpty && !opts.contains(where: { $0.code == current }) {
            opts.append((current, "\(current) (custom)"))
        }
        return opts
    }

    private var groqActive: Bool { !settings.localOnlyMode }
    private var hasLocalEngine: Bool { settings.offlineFallback || settings.whisperKitEnabled || settings.localOnlyMode }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if settings.localOnlyMode {
                Label("Local-only mode is on — Groq is skipped and everything runs on this Mac. Change it in Privacy.",
                      systemImage: "lock.shield.fill")
                    .font(.callout).foregroundColor(.secondary)
                    .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(0.10)))
            }

            engines
            if groqActive { groq }
            whisperKit
            language
            vocabulary
            audioFiles
            notes
        }
    }

    // MARK: Engines

    private var engines: some View {
        SettingsGroup("Engines") {
            EngineOrderView()

            Divider()

            Toggle("Offline fallback — Apple's recognizer", isOn: $settings.offlineFallback)
            hint("Apple's built-in recognizer keeps transcription going with no network and no limits. Lower accuracy than Whisper, mostly on names and jargon.")
        }
    }

    // MARK: Whisper on this Mac

    private var whisperKit: some View {
        SettingsGroup("Whisper on this Mac") {
            WhisperKitSettingsView()
        }
    }

    // MARK: Language

    private var language: some View {
        SettingsGroup("Language") {
            HStack {
                Text("Spoken language")
                Spacer()
                Picker("", selection: $settings.transcriptionLanguage) {
                    ForEach(Self.languageOptions(including: settings.transcriptionLanguage), id: \.code) { opt in
                        Text(opt.name).tag(opt.code)
                    }
                }
                .labelsHidden()
                .frame(width: 200)
                DefaultResetButton(isDefault: settings.transcriptionLanguage == AppSettings.Default.transcriptionLanguage) {
                    settings.transcriptionLanguage = AppSettings.Default.transcriptionLanguage
                }
            }
            hint("Sent to Groq and used by Apple's recognizer. Auto-detect lets Whisper pick per segment, but it can misjudge short or music-heavy audio — choose a language if you always speak one.")

            if settings.whisperKitEnabled {
                Toggle("Always write English (Whisper on this Mac)", isOn: $settings.translateToEnglish)
                hint("Decodes as English whatever is spoken — what Groq does with the language set to English — so Tamil, Korean or mixed speech becomes English text instead of gaps. Off = follows the language above.")
            }
        }
    }

    // MARK: Groq

    private var groq: some View {
        SettingsGroup("Groq") {
            ModelField(
                title: "Transcription model",
                role: .transcription,
                presets: Self.groqModels,
                defaultValue: AppSettings.Default.transcriptionModel,
                value: $settings.transcriptionModel
            )
            Divider()
            Toggle("Use Groq's other Whisper models first", isOn: $settings.groqExtraWhisper)
            hint("Groq limits each model separately. When your chosen Whisper model is near its request or audio-time limit, GhostWriter moves to another Whisper model Groq currently offers before leaving the cloud. Models are read from Groq's live list, so nothing is hard-coded.")
            if EngineOrder.parse(settings.transcriptionOrder).first == .groq {
                Picker("Meeting segment length", selection: $settings.groqSegmentLength) {
                    ForEach(GroqSegmentLength.allCases) { Text($0.title).tag($0.rawValue) }
                }
                hint("Each speech segment is one Groq request, and the free tier caps requests per day. Standard sends segments up to the limit set in Recording → Advanced; Long lets them grow to about 75 seconds, so a meeting uses far fewer requests (text appears a little later). Auto stays Standard until over half of Groq's allowance is spent, then goes Long until it recovers.")
            }
            if hasLocalEngine {
                Toggle("Switch to this Mac before Groq's limits run out", isOn: $settings.transcriptionQuotaRouting)
                hint("A meeting sends one request per speech segment and Groq's free tier caps them per day. GhostWriter reads what's left and moves to a local engine when only a few remain, then returns as the allowance refills.")
            }
        }
    }

    // MARK: Vocabulary

    private var vocabulary: some View {
        SettingsGroup("Vocabulary & Corrections") {
            Text("Custom vocabulary").font(.caption.bold())
            MultilineField(text: $settings.vocabulary, placeholder: "Kubernetes, Grafana, PostgreSQL")
            hint("Names, acronyms, jargon — comma or newline separated. Every engine biases toward these terms.")
            Divider()
            Text("Replacements").font(.caption.bold())
            MultilineField(text: $settings.replacements, placeholder: "cuber netties => Kubernetes")
            hint("Applied after transcription, one rule per line: wrong => right.")
        }
    }

    // MARK: Audio files

    private var audioFiles: some View {
        SettingsGroup("Audio Files") {
            Stepper(value: $settings.audioImportMaxMB, in: 5...500, step: 5) {
                Text("Max import size: \(settings.audioImportMaxMB) MB")
            }
            hint("“Transcribe Audio File…” (menu bar) and dropping an audio file onto the Catalog transcribe it into a meeting note, using the engine order above. Long recordings are split on silence to fit Groq's request limit, so this cap only guards the initial decode. Formats: wav, mp3, m4a, ogg/opus, flac, webm.")
        }
    }

    // MARK: Notes

    private var notes: some View {
        SettingsGroup("In your notes") {
            Toggle("Record which engine transcribed each part", isOn: $settings.transcriptionProvenance)
            hint("When a meeting changes engine, the note gets a marker at that point, a “Transcription Sources” section, and `gw_transcription` fields in the front-matter. A meeting that stays on one engine gets only the front-matter field.")
        }
    }

    private func hint(_ text: String) -> some View {
        Text(text).font(.caption).foregroundColor(.secondary)
    }
}
