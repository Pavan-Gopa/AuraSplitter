import Foundation

struct QualitySettings: Equatable, Codable {
    var overlap = "model"
    var separateChannels = false
    var wet = 75
    var cutoff = 0
    var method = "average"
    var hyper = 5
    var leap = 5
    var deux = 0
    var universrBandwidth = 0

    static let legacy = Self(overlap: "legacy")

    var weights: [Int] { [hyper, leap, deux] }

    var parameters: [String: Any] {
        [
            "overlap": overlap,
            "separateChannels": separateChannels,
            "wet": wet,
            "cutoff": cutoff,
            "method": method,
            "weights": weights,
            "universrBandwidth": universrBandwidth
        ]
    }

    /// Only global processing fields belong inside Process Presets (Default / Fast / Heavy / Max).
    /// Model-specific tuning (Apollo wet/cutoff, UniverSR bandwidth, Ensemble weights/method)
    /// stays intact when the user switches Process Presets.
    func matchesGlobalProcessing(_ other: QualitySettings) -> Bool {
        overlap == other.overlap && separateChannels == other.separateChannels
    }

    func applyingGlobalProcessing(from presetQuality: QualitySettings) -> QualitySettings {
        var next = self
        next.overlap = presetQuality.overlap
        next.separateChannels = presetQuality.separateChannels
        return next
    }

    func overlapLabel(_ value: Int) -> String {
        switch overlap {
        case "factor": return "\(value)× · \(Int((100 - 100 / Double(max(1, value))).rounded()))%"
        case "legacy": return "Step \(value) s"
        default: return "Model"
        }
    }

    mutating func selectMethod(_ next: String) {
        method = next
        if next == "median" || next == "median_wave" {
            hyper = max(1, hyper)
            leap = max(1, leap)
            deux = max(1, deux)
        }
    }

    // Back-compat decoding when older saved presets lack `universrBandwidth`.
    private enum CodingKeys: String, CodingKey {
        case overlap, separateChannels, wet, cutoff, method, hyper, leap, deux, universrBandwidth
    }

    init(
        overlap: String = "model",
        separateChannels: Bool = false,
        wet: Int = 75,
        cutoff: Int = 0,
        method: String = "average",
        hyper: Int = 5,
        leap: Int = 5,
        deux: Int = 0,
        universrBandwidth: Int = 0
    ) {
        self.overlap = overlap
        self.separateChannels = separateChannels
        self.wet = wet
        self.cutoff = cutoff
        self.method = method
        self.hyper = hyper
        self.leap = leap
        self.deux = deux
        self.universrBandwidth = universrBandwidth
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        overlap = try c.decodeIfPresent(String.self, forKey: .overlap) ?? "model"
        separateChannels = try c.decodeIfPresent(Bool.self, forKey: .separateChannels) ?? false
        wet = try c.decodeIfPresent(Int.self, forKey: .wet) ?? 75
        cutoff = try c.decodeIfPresent(Int.self, forKey: .cutoff) ?? 0
        method = try c.decodeIfPresent(String.self, forKey: .method) ?? "average"
        hyper = try c.decodeIfPresent(Int.self, forKey: .hyper) ?? 5
        leap = try c.decodeIfPresent(Int.self, forKey: .leap) ?? 5
        deux = try c.decodeIfPresent(Int.self, forKey: .deux) ?? 0
        universrBandwidth = try c.decodeIfPresent(Int.self, forKey: .universrBandwidth) ?? 0
    }
}
