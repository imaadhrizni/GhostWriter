import SwiftUI

// MARK: - Engine Order
//
// Settings ▸ Transcription ▸ Engines: arrange which transcription engine goes first,
// second and third. The first that works for a segment wins; the next is the fallback.

struct EngineOrderView: View {
    @ObservedObject private var settings = AppSettings.shared

    private var order: [EngineTier] { EngineOrder.parse(settings.transcriptionOrder) }

    var body: some View {
        Text("Order").font(.subheadline.weight(.semibold))
        VStack(spacing: 6) {
            ForEach(Array(order.enumerated()), id: \.element) { index, tier in
                HStack(spacing: 10) {
                    Text("\(index + 1)").font(.callout.monospacedDigit()).foregroundColor(.secondary).frame(width: 16)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(tier.title)
                        Text(status(of: tier)).font(.caption).foregroundColor(isActive(tier) ? .secondary : .orange)
                    }
                    Spacer()
                    Button { move(tier, by: -1) } label: { Image(systemName: "chevron.up") }
                        .disabled(index == 0).buttonStyle(.borderless)
                    Button { move(tier, by: 1) } label: { Image(systemName: "chevron.down") }
                        .disabled(index == order.count - 1).buttonStyle(.borderless)
                }
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(isActive(tier) ? 0.10 : 0.04)))
                .opacity(isActive(tier) ? 1 : 0.7)
            }
        }
        HStack {
            Text("The first engine that is on and works handles each segment; if it fails, the next takes over. Whisper on this Mac first keeps audio off the cloud; Groq first gives the best accuracy.")
                .font(.caption).foregroundColor(.secondary)
            Spacer()
            Button("Reset") { settings.transcriptionOrder = EngineOrder.defaultRaw }
                .disabled(settings.transcriptionOrder == EngineOrder.defaultRaw)
        }
    }

    private func isActive(_ tier: EngineTier) -> Bool {
        switch tier {
        case .groq:       return !settings.localOnlyMode
        case .whisperKit: return settings.whisperKitEnabled
        case .apple:      return settings.offlineFallback || settings.localOnlyMode
        }
    }

    private func status(of tier: EngineTier) -> String {
        switch tier {
        case .groq:       return settings.localOnlyMode ? "Skipped — Local-only mode is on" : "Needs your Groq key and a connection"
        case .whisperKit: return settings.whisperKitEnabled ? "On — falls through to the next engine until its model is loaded" : "Off — turn it on below"
        case .apple:      return isActive(tier) ? "On — works offline, lower accuracy on names" : "Off — enable “Offline fallback” below"
        }
    }

    private func move(_ tier: EngineTier, by delta: Int) {
        var list = order
        guard let from = list.firstIndex(of: tier), list.indices.contains(from + delta) else { return }
        list.swapAt(from, from + delta)
        settings.transcriptionOrder = EngineOrder.raw(list)
    }
}
