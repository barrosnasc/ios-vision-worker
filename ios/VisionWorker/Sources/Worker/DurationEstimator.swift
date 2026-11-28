import Foundation

struct EstimateKey: Hashable, Codable, Sendable {
    let pipeline: String
    let modelID: String?
    let inputBucket: Int

    init(inputBytes: Int, pipeline: String = "metadata-analysis-v1", modelID: String? = nil) {
        self.pipeline = pipeline
        self.modelID = modelID
        inputBucket = inputBytes <= 262_144 ? 0 : (inputBytes <= 2_097_152 ? 1 : 2)
    }
}

struct StageTimes: Codable, Sendable {
    let decodeMS: Double
    let loadMS: Double
    let inferMS: Double
    let totalMS: Double
    var thumbnailMS: Double? = nil

    func incorporating(_ sample: Self) -> Self {
        func ema(_ old: Double, _ new: Double) -> Double { old * 0.8 + new * 0.2 }
        return Self(decodeMS: ema(decodeMS, sample.decodeMS), loadMS: ema(loadMS, sample.loadMS),
                    inferMS: ema(inferMS, sample.inferMS), totalMS: ema(totalMS, sample.totalMS),
                    thumbnailMS: sample.thumbnailMS.map { ema(thumbnailMS ?? 0, $0) })
    }

    var valid: Bool {
        [decodeMS, loadMS, inferMS, totalMS, thumbnailMS ?? 0].allSatisfy { $0.isFinite && $0 >= 0 }
    }
}

struct DurationEstimate: Encodable, Sendable {
    let estimatedMS: Double
    let confidence: String
    let samples: Int
    let stages: StageTimes?
}

// Owned by WorkerService. Lazy I/O keeps app construction off the disk path.
struct DurationEstimator: Sendable {
    private struct Entry: Codable, Sendable {
        let times: StageTimes
        let count: Int
    }

    private let file: URL
    private let minimumSamples: Int
    private var history: [EstimateKey: Entry] = [:]
    private var loaded = false

    init(file: URL = URL.applicationSupportDirectory.appending(path: "duration-v1.json"),
         minimumSamples: Int = Bundle.main.object(forInfoDictionaryKey: "WorkerCalibrationSamples") as? Int ?? 3) {
        self.file = file
        self.minimumSamples = max(1, minimumSamples)
    }

    private mutating func load() {
        guard !loaded else { return }
        loaded = true
        if let data = try? Data(contentsOf: file),
           let entries = try? JSONDecoder().decode([EstimateKey: Entry].self, from: data) {
            history = entries.filter { $0.value.count > 0 && $0.value.count < Int.max && $0.value.times.valid }
        }
    }

    mutating func estimate(_ key: EstimateKey) -> DurationEstimate {
        load()
        let entry = history[key]
        let count = entry?.count ?? 0
        return DurationEstimate(estimatedMS: entry?.times.totalMS ?? 100,
                                confidence: count >= minimumSamples ? "calibrated" : "heuristic",
                                samples: count, stages: entry?.times)
    }

    mutating func record(_ sample: StageTimes, for key: EstimateKey) {
        load()
        guard sample.valid else { return }
        let old = history[key]
        history[key] = Entry(times: old?.times.incorporating(sample) ?? sample,
                             count: min(old?.count ?? 0, Int.max - 2) + 1)
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(history).write(to: file, options: .atomic)
        } catch {
            NSLog("VisionWorker: falha ao persistir EMA: %@", error.localizedDescription)
        }
    }
}
