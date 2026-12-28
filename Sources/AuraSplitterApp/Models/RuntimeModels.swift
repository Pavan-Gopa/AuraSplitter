import Foundation

struct RuntimeSnapshot: Codable, Equatable {
    let timestamp: Double?
    let cpu: CPUStats
    let memory: MemoryStats
    let process: ProcessStats
    let gpu: GPUStats
    let coreML: CoreMLStats?
    let modelHot: Bool?
    let modelCache: ModelCacheSummary?
}

struct CPUStats: Codable, Equatable {
    let systemPercent: Double
    let aggregatePercent: Double?
    let coreCount: Int
    let loadAverage: [Double]?
}

struct MemoryStats: Codable, Equatable {
    let totalBytes: Int
    let usedBytes: Int
    let usedPercent: Double
    let freeBytes: Int?
}

struct ProcessStats: Codable, Equatable {
    let pid: Int
    let cpuPercent: Double
    let rssBytes: Int
}

struct GPUStats: Codable, Equatable {
    let device: String
    let utilizationPercent: Double?
    let powerWatts: Double?
    let gpuCoreCount: Int?
    let inUseSystemMemoryBytes: Int?
    let allocatedSystemMemoryBytes: Int?
    let status: String
    let source: String?
}

struct CoreMLStats: Codable, Equatable {
    let provider: String?
    let computeUnits: String
    let gpuAllowed: Bool
    let neuralEngineAllowed: Bool
    let status: String
    let source: String?
}

struct ModelCacheSummary: Codable, Equatable {
    let modelDir: String
    let totalBytes: Int
    let itemCount: Int
    let convertedCount: Int
    let groupCount: Int?
}

struct ModelCache: Codable, Equatable {
    let modelDir: String
    let totalBytes: Int
    let items: [ModelCacheItem]
    let groups: [ModelCacheGroup]?
}

struct ModelCacheItem: Identifiable, Codable, Equatable {
    var id: String { path }

    let filename: String
    let path: String
    let sizeBytes: Int
    let kind: String
    let converted: Bool
    let modifiedAt: Double
}

struct ModelCacheGroup: Identifiable, Codable, Equatable {
    let id: String
    let displayName: String
    let technicalName: String?
    let architecture: String?
    let backend: String?
    let license: String?
    let sourceURL: String?
    let summary: String?
    let localState: String?
    let converted: Bool
    let hasSource: Bool
    let sourceRemoved: Bool
    let canDeleteSource: Bool
    var canDeleteGroup: Bool? = nil
    let totalBytes: Int
    let sourceBytes: Int
    let convertedBytes: Int
    let configBytes: Int
    let sourcePath: String?
    let convertedPath: String?
    let configPath: String?
    var usageCount: Int? = nil
    let files: [ModelCacheItem]

    var effectiveCanDeleteGroup: Bool {
        canDeleteGroup ?? (totalBytes > 0 && (converted || hasSource || !files.isEmpty))
    }
}
