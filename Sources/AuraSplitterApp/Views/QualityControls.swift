import SwiftUI

struct QualityControls: View {
    @Binding var settings: SeparationSettings
    let runner: String?

    private var quality: Binding<QualitySettings> { $settings.effectiveQuality }
    private var current: QualitySettings { settings.effectiveQuality }

    private var supportsSplitChannels: Bool {
        let independent = ["Apollo", "MedleyVox", "SpatialFormer"]
        return !independent.contains(runner ?? "") && settings.presetID != "dereverb_room"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if runner == "Apollo" { apolloControls }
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
                    .help("For RoFormer and DeFormer with different signals panned left and right.")
            }
        }
    }

    private var apolloControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Restoration").font(.callout.weight(.semibold))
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
            Text("Only the wet signal is filtered. Saves a separate restored file.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var ensembleControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker(
                "Combine",
                selection: Binding(
                    get: { current.method }, set: { quality.wrappedValue.selectMethod($0) }
                )
            ) {
                Text("Weighted average").tag("average")
                Text("Median spectrum").tag("median")
                Text("Minimum spectrum").tag("minimum")
            }
            if current.method == "median" {
                Text("HyperACE v2 + Leap Xe + Deux")
                    .font(.callout)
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
        case "median": return "Use the middle magnitude and its phase at each frequency."
        case "minimum": return "Use the quietest estimate at each frequency. May remove vocal detail."
        default: return "Set a weight to zero to skip that model. Keep at least two active."
        }
    }

    @ViewBuilder
    private func weight(_ name: String, _ binding: Binding<Int>) -> some View {
        let minimum = current.weights.filter { $0 > 0 }.count <= 2 && binding.wrappedValue > 0 ? 1 : 0
        if current.method == "minimum" {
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
