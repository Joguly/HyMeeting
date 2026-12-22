import Foundation
import CoreML
import AVFoundation

struct SpeakerTurn: Decodable, Sendable {
    let speaker: String
    let start: Double
    let end: Double
}

struct VoiceSource: Sendable {
    let audio: URL
    let digest: String
    let turns: [SpeakerTurn]
    let speakers: [String]

    // Sweep both edges of every turn, keeping only stretches with one active speaker.
    func cleanSpans() -> [String: [Range<Double>]] {
        var events: [(Double, String, Int)] = []
        for turn in turns where turn.end > turn.start && turn.start >= 0 {
            events.append((turn.start, turn.speaker, 1))
            events.append((turn.end, turn.speaker, -1))
        }
        var active: [String: Int] = [:]
        var spans: [String: [Range<Double>]] = [:]
        var previous = 0.0
        for (time, key, delta) in events.sorted(by: { $0.0 < $1.0 }) {
            if active.count == 1, let speaker = active.keys.first, time > previous {
                var start = previous
                if let last = spans[speaker]?.last, last.upperBound == previous {
                    start = last.lowerBound
                    spans[speaker]?.removeLast()
                }
                spans[speaker, default: []].append(start..<time)
            }
            active[key, default: 0] += delta
            if active[key] == 0 { active[key] = nil }
            previous = time
        }
        return spans.mapValues { ranges in
            ranges.filter { $0.upperBound - $0.lowerBound >= 1.2 }
                .map { ($0.lowerBound + 0.15)..<($0.upperBound - 0.15) }
                .sorted { $0.upperBound - $0.lowerBound > $1.upperBound - $1.lowerBound }
        }
    }
}

private enum VoiceError: LocalizedError {
    case audio, model, store
    var errorDescription: String? {
        switch self {
        case .audio: return "无法读取回听音频，请检查这份会议记录。"
        case .model: return "无法提取声纹，请检查本机 Community-1 模型。"
        case .store: return "无法读写本机声纹库，请检查文件和访问权限。"
        }
    }
}

private func normalized(_ values: [Float]) -> [Float]? {
    let scale = sqrt(values.reduce(Float(0)) { $0 + $1 * $1 })
    guard scale.isFinite, scale > 1e-8 else { return nil }
    return values.map { $0 / scale }
}

private func center(_ vectors: [[Float]]) -> [Float]? {
    guard var sum = vectors.first else { return nil }
    for vector in vectors.dropFirst() {
        for i in sum.indices { sum[i] += vector[i] }
    }
    return normalized(sum)
}

// The Community-1 models shipped alongside the diarizer consume 10 s of 16 kHz mono.
private final class VoiceEncoder {
    private let features: MLModel
    private let embedding: MLModel
    private let file: AVAudioFile

    init(models: URL, audio: URL) throws {
        do { file = try AVAudioFile(forReading: audio) } catch { throw VoiceError.audio }
        let config = MLModelConfiguration()
        config.computeUnits = .cpuOnly
        do {
            features = try MLModel(contentsOf: models.appendingPathComponent("FBank.mlmodelc"), configuration: config)
            embedding = try MLModel(contentsOf: models.appendingPathComponent("Embedding.mlmodelc"), configuration: config)
        } catch { throw VoiceError.model }
    }

    private func read(_ span: Range<Double>, limit: Int) throws -> [Float] {
        let format = file.processingFormat
        let rate = format.sampleRate
        guard span.lowerBound < Double(file.length) / rate else { return [] }
        let offset = AVAudioFramePosition(span.lowerBound * rate)
        let seconds = min(span.upperBound - span.lowerBound, Double(limit) / 16000)
        let frames = min(file.length - offset, AVAudioFramePosition(seconds * rate))
        guard frames > 0 else { return [] }
        guard let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let mono = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1),
              let output = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: AVAudioFrameCount(limit)),
              let converter = AVAudioConverter(from: format, to: mono) else { throw VoiceError.audio }
        file.framePosition = offset
        try file.read(into: input, frameCount: AVAudioFrameCount(frames))
        var sent = false
        var issue: NSError?
        let status = converter.convert(to: output, error: &issue) { _, state in
            if sent { state.pointee = .endOfStream; return nil }
            sent = true
            state.pointee = .haveData
            return input
        }
        guard status != .error, let data = output.floatChannelData else { throw VoiceError.audio }
        let buffer = UnsafeBufferPointer(start: data[0], count: Int(output.frameLength))
        guard buffer.reduce(Float(0), { $0 + $1 * $1 }) > Float(buffer.count) * 1e-7 else { return [] }
        return Array(buffer)
    }

    private func encode(_ samples: ArraySlice<Float>) throws -> [Float] {
        // Tile clean speech instead of padding the filterbank's mean with silence.
        let audio = try MLMultiArray(shape: [1, 1, 160000], dataType: .float32)
        let pointer = audio.dataPointer.assumingMemoryBound(to: Float.self)
        for i in 0..<audio.count { pointer[i] = samples[samples.startIndex + i % samples.count] }
        let weights = try MLMultiArray(shape: [1, 589], dataType: .float32)
        for i in 0..<weights.count { weights[i] = 1 }
        let input = try MLDictionaryFeatureProvider(dictionary: ["audio": audio])
        guard let bank = try features.prediction(from: input).featureValue(for: "fbank_features")?.multiArrayValue
            else { throw VoiceError.model }
        let fields = try MLDictionaryFeatureProvider(dictionary: ["fbank_features": bank, "weights": weights])
        guard let result = try embedding.prediction(from: fields).featureValue(for: "embedding")?.multiArrayValue,
              result.count == 256, let vector = normalized((0..<result.count).map { result[$0].floatValue })
            else { throw VoiceError.model }
        return vector
    }

    func vector(_ spans: [Range<Double>]) throws -> [Float]? {
        var samples = [Float]()
        for span in spans {
            let remaining = 480000 - samples.count
            if remaining < 1600 { break }
            samples += try autoreleasepool { try read(span, limit: remaining) }
        }
        guard samples.count >= 64000 else { return nil }
        let count = (samples.count + 159999) / 160000
        var vectors = [[Float]]()
        for i in 0..<count {
            let chunk = samples[(i * samples.count / count)..<((i + 1) * samples.count / count)]
            vectors.append(try autoreleasepool { try encode(chunk) })
        }
        return center(vectors)
    }
}

struct VoiceProfile: Identifiable, Sendable {
    let name: String
    let count: Int
    var id: String { name }
}

actor VoiceBank {
    private struct Sample: Codable {
        let source: String
        let vector: [Float]
    }
    private typealias Profiles = [String: [Sample]]
    private let directory: URL
    private let models: URL
    private var database: URL { directory.appendingPathComponent("community1-v1.json") }

    init(directory: URL, models: URL) {
        self.directory = directory
        self.models = models
    }

    private func load() throws -> Profiles {
        guard FileManager.default.fileExists(atPath: database.path) else { return [:] }
        guard let data = try? Data(contentsOf: database),
              let profiles = try? JSONDecoder().decode(Profiles.self, from: data),
              profiles.values.joined().allSatisfy({ $0.vector.count == 256 && normalized($0.vector) != nil })
        else { throw VoiceError.store }
        return profiles
    }

    private func store(_ profiles: Profiles) throws {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let info = try directory.resourceValues(forKeys: [.isSymbolicLinkKey])
            guard info.isSymbolicLink == false else { throw VoiceError.store }
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            var location = directory
            var flags = URLResourceValues()
            flags.isExcludedFromBackup = true
            try location.setResourceValues(flags)
            if profiles.isEmpty {
                if fm.fileExists(atPath: database.path) { try fm.removeItem(at: database) }
                return
            }
            let temporary = directory.appendingPathComponent(UUID().uuidString)
            let bytes = try JSONEncoder().encode(profiles)
            guard fm.createFile(atPath: temporary.path, contents: bytes, attributes: [.posixPermissions: 0o600])
            else { throw VoiceError.store }
            defer { try? fm.removeItem(at: temporary) }
            guard rename(temporary.path, database.path) == 0 else { throw VoiceError.store }
        } catch { throw VoiceError.store }
    }

    func list() throws -> [VoiceProfile] {
        try load().map { VoiceProfile(name: $0.key, count: $0.value.count) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func delete(_ name: String) throws {
        var profiles = try load()
        profiles[name] = nil
        try store(profiles)
    }

    func enroll(_ source: VoiceSource, names: [String: String]) throws -> [String] {
        var profiles = try load()
        let spans = source.cleanSpans()
        let encoder = try VoiceEncoder(models: models, audio: source.audio)
        var skipped = [String]()
        for key in names.keys.sorted() {
            guard let name = names[key], !name.isEmpty, source.speakers.contains(key),
                  let vector = try encoder.vector(spans[key] ?? []) else {
                skipped.append(key)
                continue
            }
            let id = source.digest + ":" + key
            // Correcting a name must not leave the same sample under two identities.
            profiles = profiles.mapValues { $0.filter { $0.source != id } }.filter { !$0.value.isEmpty }
            let sample = Sample(source: id, vector: vector)
            profiles[name] = Array(((profiles[name] ?? []) + [sample]).suffix(5))
        }
        if skipped.count < names.count { try store(profiles) }
        return skipped
    }

    func recognize(_ source: VoiceSource) throws -> [String: String] {
        let references = try load().compactMapValues { center($0.map(\.vector)) }
        guard !references.isEmpty else { return [:] }
        let encoder = try VoiceEncoder(models: models, audio: source.audio)
        let spans = source.cleanSpans()
        var candidates = [String: (name: String, score: Float)]()
        for key in source.speakers {
            guard let vector = try encoder.vector(spans[key] ?? []) else { continue }
            let ranked = references.map { name, ref in
                (name: name, score: zip(ref, vector).reduce(Float(0)) { $0 + $1.0 * $1.1 })
            }.sorted { $0.score > $1.score }
            if let best = ranked.first, best.score >= 0.62,
               best.score - (ranked.dropFirst().first?.score ?? -1) >= 0.10 {
                candidates[key] = best
            }
        }
        // A near tie between two local speakers for the same identity is ambiguous.
        return candidates.filter { key, best in
            !candidates.contains { other, rival in
                other != key && best.name == rival.name && best.score - rival.score < 0.10
            }
        }.mapValues(\.name)
    }
}
