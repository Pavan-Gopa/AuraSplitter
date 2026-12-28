import SwiftUI

struct QualityControls: View {
    @Binding var settings: SeparationSettings
    let runner: String?

    private var quality: Binding<QualitySettings> { $settings.effectiveQuality }
    private var current: QualitySettings { settings.effectiveQuality }

    private var supportsSplitChannels: Bool {
        let independent = ["Apollo", "UniverSR", "HistoricalDenoiser", "MedleyVox", "SpatialFormer"]
        return !independent.contains(runner ?? "") && settings.presetID != "dereverb_room"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if runner == "Apollo" { apolloControls }
            if runner == "UniverSR" { universrControls }
            if runner == "Ensemble" { ensembleControls }
            Text("Window overlap").font(.callout.weight(.medium))
            Picker("Window overlap", selection: quality.overlap) {
                Text("Model").tag("model")
                Text("Factor").tag("factor")
                Text("Legacy").tag("legacy")
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            if current.overlap == "model" || (runner != nil && current.overlap == "legacy") {
                Text(
                    runner != nil && current.overlap == "legacy"
                        ? "Legacy step applies to older MDXC models. This model uses its own overlap."
                        : "Use the overlap recommended for this model."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            } else {
                Stepper(value: $settings.mdxcOverlap, in: 1...16) {
                    Text(current.overlapLabel(settings.mdxcOverlap)).monospacedDigit()
                }
            }
            if supportsSplitChannels {
                Toggle("Process left and right separately", isOn: quality.separateChannels)
                    .toggleStyle(.checkbox)
                    .help("For RoFormer, SCNet, and DeFormer when left and right carry independent signals.")
            }
        }
    }

    private var apolloControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Apollo Restoration").font(.callout.weight(.semibold))
            HStack {
                Text("Dry / Wet")
                Spacer()
                Text("\(100 - current.wet) / \(current.wet)%").monospacedDigit()
            }
            Slider(
                value: Binding(
                    get: { Double(current.wet) },
                    set: { quality.wrappedValue.wet = Int($0) }), in: 0...100, step: 1
            )
            .accessibilityLabel("Restored audio percentage")
            Picker("Input cutoff", selection: quality.cutoff) {
                Text("Off").tag(0)
                ForEach(4...21, id: \.self) { freq in Text("\(freq) kHz").tag(freq * 1000) }
            }
            Text("Only the wet signal is filtered. Saves a separate restored copy without overwriting the original.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var universrControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("UniverSR 48 kHz Upscaler").font(.callout.weight(.semibold))
            HStack {
                Text("Dry / Wet")
                Spacer()
                Text("\(100 - current.wet) / \(current.wet)%").monospacedDigit()
            }
            Slider(
                value: Binding(
                    get: { Double(current.wet) },
                    set: { quality.wrappedValue.wet = Int($0) }), in: 0...100, step: 1
            )
            .accessibilityLabel("Upscaled audio percentage")
            Picker("Input bandwidth", selection: quality.universrBandwidth) {
                Text("Auto detect").tag(0)
                Text("8 kHz (phone / radio)").tag(8000)
                Text("12 kHz (low bitrate)").tag(12000)
                Text("16 kHz (voice memo)").tag(16000)
                Text("24 kHz (muffled stereo)").tag(24000)
            }
            Text("Auto detects where real treble ends and rebuilds higher harmonics up to 48 kHz.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var ensembleControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Vocal Ensemble").font(.callout.weight(.semibold))
            Picker(
                "Combine",
                selection: Binding(
                    get: { current.method }, set: { quality.wrappedValue.selectMethod($0) }
                )
            ) {
                Text("Weighted average").tag("average")
                Text("Average spectrum").tag("average_spec")
                Text("Median spectrum").tag("median")
                Text("Minimum spectrum").tag("minimum")
                Text("Maximum spectrum").tag("maximum")
                Text("Median waveform").tag("median_wave")
            }
            if current.method == "median" || current.method == "median_wave" {
                Text("HyperACE v2 + Leap Xe + Deux (all 3 active)")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                weight("HyperACE v2", quality.hyper)
                weight("Leap Xe", quality.leap)
                weight("Deux", quality.deux)
            }
            Text(methodHint)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var methodHint: String {
        switch current.method {
        case "average_spec":
            return "Weighted mean in the complex STFT domain. Smooths spectral artifacts across models."
        case "median":
            return "Middle magnitude and its true phase at each frequency bin. Cancels single-model glitches."
        case "minimum":
            return "Quietest estimate per frequency bin. Maximizes bleed removal; may soften quiet detail."
        case "maximum":
            return "Strongest estimate per frequency bin. Preserves faint vocals and reverb tails."
        case "median_wave":
            return "Sample-by-sample waveform median across all three models."
        default:
            return "Linear waveform blend. Set a weight to 0 to skip a model (keep at least 2 active)."
        }
    }

    private var usesWeights: Bool {
        current.method == "average" || current.method == "average_spec"
    }

    @ViewBuilder
    private func weight(_ name: String, _ binding: Binding<Int>) -> some View {
        let minimum = current.weights.filter { $0 > 0 }.count <= 2 && binding.wrappedValue > 0 ? 1 : 0
        if !usesWeights {
            Toggle(
                name,
                isOn: Binding(
                    get: { binding.wrappedValue > 0 },
                    set: { binding.wrappedValue = $0 ? 5 : 0 })
            )
            .disabled(minimum == 1)
        } else {
            Stepper("\(name)  \(binding.wrappedValue)", value: binding, in: minimum...10)
                .monospacedDigit()
        }
    }
}
