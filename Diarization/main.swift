import Foundation
import CoreML
import FluidAudio

struct Turn: Encodable {
    let speaker: String
    let start: Float
    let end: Float
}

struct Parameters: Decodable {
    struct Tensor: Decodable { let data_base64: String }
    struct Tensors: Decodable { let psi: Tensor }
    let tensors: Tensors
}

// Load the four compiled Community-1 stages explicitly, so runtime never accesses a hub.
func loadModels(at directory: URL) throws -> OfflineDiarizerModels {
    func load(_ name: String, _ units: MLComputeUnits = .all) throws -> MLModel {
        let config = MLModelConfiguration()
        config.computeUnits = units
        return try MLModel(contentsOf: directory.appendingPathComponent(name + ".mlmodelc"),
                           configuration: config)
    }
    let data = try Data(contentsOf: directory.appendingPathComponent("plda-parameters.json"))
    let tensors = try JSONDecoder().decode(Parameters.self, from: data).tensors
    guard let bytes = Data(base64Encoded: tensors.psi.data_base64), bytes.count % 4 == 0 else {
        throw CocoaError(.fileReadCorruptFile)
    }
    let psi = bytes.withUnsafeBytes { $0.bindMemory(to: Float.self).map(Double.init) }
    return try OfflineDiarizerModels(
        segmentationModel: load("Segmentation"), fbankModel: load("FBank", .cpuOnly),
        embeddingModel: load("Embedding"), pldaRhoModel: load("PldaRho"),
        pldaPsi: psi, compilationDuration: 0)
}

func run() async throws {
    let args = CommandLine.arguments
    guard args.count == 5 else { throw CocoaError(.fileReadInvalidFileName) }
    var config = OfflineDiarizerConfig.default
    config.embedding.minSegmentDurationSeconds = 0.35
    config.segmentation.stepRatio = 0.1
    if let count = Int(args[4]), count > 0 {
        config = config.withSpeakers(exactly: count)
    }
    let engine = OfflineDiarizerManager(config: config)
    engine.initialize(models: try loadModels(at: URL(fileURLWithPath: args[1])))
    let data = try Data(contentsOf: URL(fileURLWithPath: args[2]), options: .mappedIfSafe)
    let samples = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    let result = try await engine.process(audio: samples)
    let turns = result.segments.map {
        Turn(speaker: $0.speakerId, start: $0.startTimeSeconds, end: $0.endTimeSeconds)
    }
    try JSONEncoder().encode(turns).write(to: URL(fileURLWithPath: args[3]), options: .atomic)
}
do {
    try await run()
} catch {
    FileHandle.standardError.write(Data((String(describing: error) + "\n").utf8))
    exit(1)
}
