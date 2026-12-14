import SwiftUI

// MARK: - Engine Choice
//
// One-off engine pickers for a single recording: "Automatic" follows Settings ▸ Transcription
// engine order; a specific engine goes first for just this job (see `EngineOrder.candidates`).

/// A picker over "Automatic" + the three engines, with unavailable ones explained and disabled.
struct EngineChoicePicker: View {
    @Binding var choice: EngineTier?

    var body: some View {
        Picker("Transcribe with", selection: $choice) {
            Text("Automatic — your engine order").tag(EngineTier?.none)
            ForEach(EngineTier.allCases) { tier in
                let reason = tier.unavailableReason
                Text(reason.map { "\(tier.title) — \($0)" } ?? tier.title)
                    .tag(EngineTier?.some(tier))
                    .disabled(reason != nil)
            }
        }
    }
}

/// "Re-transcribe → new note" as a menu of engines. `action(nil)` is Automatic.
struct RetranscribeMenu: View {
    var title = "Re-transcribe → new note"
    var systemImage = "arrow.triangle.2.circlepath"
    let action: (EngineTier?) -> Void

    var body: some View {
        Menu {
            Button("Automatic — your engine order") { action(nil) }
            Divider()
            ForEach(EngineTier.allCases) { tier in
                let reason = tier.unavailableReason
                Button(reason.map { "\(tier.title) — \($0)" } ?? tier.title) { action(tier) }
                    .disabled(reason != nil)
            }
        } label: { Label(title, systemImage: systemImage) }
    }
}
