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

    static let legacy = Self(overlap: "legacy")

    var weights: [Int] { [hyper, leap, deux] }

    var parameters: [String: Any] {
        [
            "overlap": overlap,
            "separateChannels": separateChannels,
            "wet": wet,
            "cutoff": cutoff,
            "method": method,
            "weights": weights
        ]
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
        if next == "median" {
            hyper = max(1, hyper)
            leap = max(1, leap)
            deux = max(1, deux)
        }
    }
}
