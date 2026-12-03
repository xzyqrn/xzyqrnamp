import SwiftUI

struct DrumAmpView: View {
    @ObservedObject var drums: DrumAmpSession
    @ObservedObject var bass: AmpSession

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(alignment: .top, spacing: 16) {
                        amplifier
                        audioRoute.frame(width: 245)
                    }
                    setup
                }
                .padding(24)
                .frame(maxWidth: 1100)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            TransportBar()
        }
        .overlay(alignment: .bottomTrailing) {
            VideoPreviewHost(placementID: "amp", bottomReserve: 120)
        }
        .onAppear {
            drums.open(bass: bass)
            if bass.recordMode == .video {
                Task { await bass.prepareVideoMode(presentErrors: false) }
            }
        }
        .onDisappear { drums.close() }
    }

    private var monitorButton: some View {
        Button {
            Task { await drums.toggle() }
        } label: {
            Label(monitorLabel, systemImage: "power")
        }
        .buttonStyle(StudioButton(prominent: drums.hasLineInput && !drums.monitoring))
        .disabled(drums.starting || !drums.hasLineInput || drums.output == nil)
    }

    private var monitorLabel: String {
        if drums.starting { return "Starting…" }
        return drums.monitoring ? "Stop monitoring" : "Start monitoring"
    }

    private var amplifier: some View {
        StudioCard(padding: 18, emphasized: drums.monitoring) {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text("Amplifier")
                        .font(AmpTheme.display(16))
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    Label(drums.monitoring ? "Live" : "Standby", systemImage: drums.monitoring ? "circle.fill" : "circle")
                        .font(AmpTheme.mono(11))
                        .foregroundStyle(drums.monitoring ? AmpTheme.accent : AmpTheme.muted)
                    monitorButton
                }

                HStack(spacing: 0) {
                    knob("Gain", $drums.tone.inputGain)
                    knob("Low", $drums.tone.low)
                    knob("Mid", $drums.tone.mid)
                    knob("High", $drums.tone.high)
                    knob("Master", $drums.tone.master, range: -60...0)
                }
                .padding(.vertical, 10)
                .background(AmpTheme.inset.opacity(0.68), in: RoundedRectangle(cornerRadius: 8))

                HStack(spacing: 16) {
                    meter("Input", peak: drums.levels.input, clipping: drums.levels.clipping)
                    meter("Output", peak: drums.levels.output)
                }
                if drums.levels.clipping {
                    Text("Input is clipping. Lower the module or interface level.")
                        .font(AmpTheme.caption(12))
                        .foregroundStyle(AmpTheme.warn)
                }
            }
            .foregroundStyle(AmpTheme.text)
        }
    }

    private func knob(_ label: String, _ value: Binding<Double>, range: ClosedRange<Double> = -12...12) -> some View {
        AmpKnob(value: value, range: range, label: label, size: 54, format: {
            String(format: "%+.0f dB", $0.rounded())
        })
        .frame(maxWidth: .infinity)
    }

    private func meter(_ label: String, peak: Float, clipping: Bool = false) -> some View {
        let level = pow(Double(peak), 0.55)
        let reading = peak > 0.001 ? String(format: "%.0f dBFS", 20 * log10(peak)) : "No signal"
        return VUMeter(level: level, clip: clipping, label: label.uppercased())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
            .accessibilityValue(clipping ? "Clipping" : reading)
    }

    private var audioRoute: some View {
        StudioCard(padding: 18) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Audio route")
                    .font(AmpTheme.display(16))
                    .foregroundStyle(AmpTheme.text)
                    .accessibilityAddTraits(.isHeader)

                DeviceChip(title: "Input", value: drums.input?.name ?? "No input")
                DeviceChip(title: "Output", value: drums.output?.name ?? "No output")

                Picker("Channels", selection: $drums.channels) {
                    ForEach(DrumAmpChannels.allCases.filter { $0.requiredInputs <= max(1, drums.inputChannelCount) }) { channels in
                        Text(channels.rawValue).tag(channels)
                    }
                }
                .pickerStyle(.menu)
                .disabled(drums.monitoring || drums.starting)

                Text(drums.message ?? routeHint)
                    .font(AmpTheme.caption(12))
                    .foregroundStyle(drums.message != nil ? AmpTheme.warn : AmpTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var routeHint: String {
        if !drums.hasLineInput { return "Choose your interface in macOS System Settings → Sound → Input." }
        return "Input and output follow macOS Sound settings."
    }

    private var setup: some View {
        StudioCard(padding: 18) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Connect your Nitro Max")
                    .font(AmpTheme.display(15))
                    .foregroundStyle(AmpTheme.text)
                    .accessibilityAddTraits(.isHeader)
                Text("Run a ¼-inch cable from L/MONO to input 1 on your audio interface. For stereo, connect R to input 2 and select Stereo. Set the interface inputs to Line, then start monitoring.")
                    .font(AmpTheme.caption(13))
                    .foregroundStyle(AmpTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
