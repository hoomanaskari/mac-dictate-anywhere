import CoreML
import CryptoKit
import FluidAudio
import Foundation

/// Nano's recording-independent models. The short graph keeps the SDK's public
/// 3,500-frame input and 438-frame output while executing 1,200 encoder frames.
nonisolated struct CohereNano: Sendable {
    static let shortSampleLimit = 12 * BatchTranscriptionPolicy.sampleRate
    private static let revision = "dc066bf4cafdb54044d0584666a125deb5859087"
    static let cacheDirectoryName = "cohere-transcribe-2-nano-" + revision.prefix(8)
    private static let repo = Repo.cohereTranscribe2NanoCoreml
    private static let encoderName = "cohere_encoder.mlmodelc"
    private static let decoderName = "cohere_decoder_cache_external_v3.mlmodelc"
    private static let weightPath = "weights/weight.bin"
    private static let encoderWeightHash = "6c7432dab450c7ada136c3b7efaceaac68cbddfba32c0cf664b07e79c8229475"
    private static let shortFolder = "short12-v1"
    /// Sizes at the pinned Hugging Face revision, including the compiled bundles.
    private static let checkpointFiles = [
        (encoderName + "/analytics/coremldata.bin", 243),
        (encoderName + "/coremldata.bin", 540),
        (encoderName + "/metadata.json", 2_869),
        (encoderName + "/model.mil", 1_301_280),
        (encoderName + "/" + weightPath, 359_977_728),
        (decoderName + "/analytics/coremldata.bin", 243),
        (decoderName + "/coremldata.bin", 1_127),
        (decoderName + "/metadata.json", 8_727),
        (decoderName + "/model.mil", 198_499),
        (decoderName + "/" + weightPath, 167_981_120),
        ("vocab.json", 322_131),
    ]

    private let pipeline: CoherePipeline
    private let short: CoherePipeline.LoadedModels
    private let full: CoherePipeline.LoadedModels

    /// Maps a capture length to the appropriate encoder without cropping speech.
    static func usesShortEncoder(sampleCount: Int) -> Bool {
        sampleCount <= shortSampleLimit
    }

    /// The original checkpoint is installed before deriving the local short graph.
    static func isDownloaded(at directory: URL) -> Bool {
        checkpointFiles.allSatisfy { name, bytes in
            sizeOfRegularFile(at: directory.appendingPathComponent(name)) == bytes
        }
    }

    /// Load both encoders and their common checkpoint decoder.
    static func load(from directory: URL, download: Bool) async throws -> CohereNano {
        if download, !isDownloaded(at: directory) {
            try await installCheckpoint(at: directory)
        }
        let shortDirectory = try await prepareShortEncoder(in: directory)
        let full = try await CoherePipeline.loadModels(
            encoderDir: directory, decoderDir: directory, vocabDir: directory, model: .transcribe2Nano)
        let short = try await CoherePipeline.loadModels(
            encoderDir: shortDirectory, decoderDir: directory, vocabDir: directory, model: .transcribe2Nano)
        return CohereNano(pipeline: CoherePipeline(), short: short, full: full)
    }

    /// Warm both graph shapes before recording begins.
    func warmUp(audio: [Float]) async throws {
        for models in [short, full] {
            _ = try await pipeline.transcribe(audio: audio, models: models)
        }
    }

    /// Transcribe the full utterance. Retry long, unusually dense speech with
    /// shorter windows if the decoder reaches its token limit.
    func transcribe(_ audio: [Float], language: CohereAsrConfig.Language?) async throws -> String {
        try Task.checkCancellation()
        guard !audio.isEmpty else { return "" }
        let models = Self.usesShortEncoder(sampleCount: audio.count) ? short : full
        let result = try await pipeline.transcribeLong(audio: audio, models: models, language: language)
        guard result.cappedWindows > 0 else { return result.text }

        // FluidAudio honours a smaller pause chunk only above its input window.
        if audio.count > Int(CohereAsrConfig.maxAudioSeconds) * BatchTranscriptionPolicy.sampleRate {
            let retry = try await pipeline.transcribeLong(
                audio: audio, models: full, language: language,
                chunking: .pauseAligned(maxSeconds: 12, searchSeconds: 3))
            if retry.cappedWindows == 0 { return retry.text }
        }

        // The SDK marks capped text as incomplete. Split the original audio
        // and retry both parts, preserving their entire sample ranges.
        guard let split = Self.retrySplit(in: audio) else { throw Failure.decoderLimit }
        let first = try await transcribe(Array(audio[..<split]), language: language)
        let second = try await transcribe(Array(audio[split...]), language: language)
        return ParakeetEngine.joinChunkTranscripts(base: first, addition: second)
    }

    /// Find a quiet cut near the midpoint of a capped window.
    static func retrySplit(in audio: [Float]) -> Int? {
        let rate = BatchTranscriptionPolicy.sampleRate
        let minimumHalf = rate
        guard audio.count > 2 * minimumHalf else { return nil }

        let middle = audio.count / 2
        let search = min(rate / 2, middle - minimumHalf)
        let radius = rate / 40
        let centres = stride(from: middle - search, through: middle + search, by: rate / 100)
        func energy(at centre: Int) -> Float {
            audio[(centre - radius)..<(centre + radius)].reduce(0) { $0 + $1 * $1 }
        }
        let candidates = centres.map { (centre: $0, energy: energy(at: $0), displacement: abs($0 - middle)) }
        return candidates.min { ($0.energy, $0.displacement) < ($1.energy, $1.displacement) }?.centre
    }

    private static func sizeOfRegularFile(at url: URL) -> Int? {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true else { return nil }
        return values.fileSize
    }

    private static func installCheckpoint(at directory: URL) async throws {
        let files = FileManager.default
        let staging = directory.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: staging) }
        for (file, bytes) in checkpointFiles {
            try Task.checkCancellation()
            let source = try ModelRegistry.resolveModel(repo.remotePath, "q8/" + file, revision: revision)
            let (temporary, response) = try await URLSession.shared.download(from: source)
            defer { try? files.removeItem(at: temporary) }
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  sizeOfRegularFile(at: temporary) == bytes else { throw Failure.download(file) }
            let target = staging.appendingPathComponent(file)
            try files.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try files.moveItem(at: temporary, to: target)
        }
        try verifyEncoderWeights(in: staging)
        try Task.checkCancellation()
        if files.fileExists(atPath: directory.path) { try files.removeItem(at: directory) }
        try files.moveItem(at: staging, to: directory)
    }

    private static func prepareShortEncoder(in directory: URL) async throws -> URL {
        let cache = directory.appendingPathComponent(shortFolder)
        let target = cache.appendingPathComponent(encoderName)
        let files = FileManager.default
        let shortFiles = [weightPath, "weights/short-window.bin", "coremldata.bin", "model.mil"]
        if shortFiles.allSatisfy({ (sizeOfRegularFile(at: target.appendingPathComponent($0)) ?? 0) > 0 }) {
            return cache
        }
        try verifyEncoderWeights(in: directory)

        let temporary = directory.appendingPathComponent(UUID().uuidString)
        let package = temporary.appendingPathComponent("encoder.mlpackage")
        let data = package.appendingPathComponent("Data/com.apple.CoreML")
        let weights = data.appendingPathComponent("weights")
        defer { try? files.removeItem(at: temporary) }
        try files.createDirectory(at: weights, withIntermediateDirectories: true)
        for (resource, destination) in [
            ("manifest", package.appendingPathComponent("Manifest.json")),
            ("spec", data.appendingPathComponent("model.mlmodel")),
            ("bin", weights.appendingPathComponent("short-window.bin")),
        ] {
            guard let url = Bundle.main.url(forResource: "NanoShortEncoder", withExtension: resource) else {
                throw Failure.missingResource
            }
            try files.copyItem(at: url, to: destination)
        }
        let source = directory.appendingPathComponent(encoderName).appendingPathComponent(weightPath)
        try linkOrCopy(source, to: weights.appendingPathComponent("weight.bin"))

        let compiled = try await MLModel.compileModel(at: package)
        defer { try? files.removeItem(at: compiled) }
        try Task.checkCancellation()
        let stagedModel = temporary.appendingPathComponent(encoderName)
        try files.moveItem(at: compiled, to: stagedModel)
        // The compiler copies this unmodified blob. Link it to the downloaded
        // encoder to keep the second graph from doubling installed weights.
        let compiledWeights = stagedModel.appendingPathComponent(weightPath)
        if try digest(of: compiledWeights) == encoderWeightHash {
            try files.removeItem(at: compiledWeights)
            try linkOrCopy(source, to: compiledWeights)
        }
        try files.createDirectory(at: cache, withIntermediateDirectories: true)
        if files.fileExists(atPath: target.path) { try files.removeItem(at: target) }
        try files.moveItem(at: stagedModel, to: target)
        return cache
    }

    private static func linkOrCopy(_ source: URL, to destination: URL) throws {
        let files = FileManager.default
        do {
            try files.linkItem(at: source, to: destination)
        } catch {
            try files.copyItem(at: source, to: destination)
        }
    }

    private static func verifyEncoderWeights(in directory: URL) throws {
        let blob = directory.appendingPathComponent(encoderName).appendingPathComponent(weightPath)
        guard try digest(of: blob) == encoderWeightHash else { throw Failure.incompatibleWeights }
    }

    private static func digest(of url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        while let block = try file.read(upToCount: 1_048_576), !block.isEmpty {
            try Task.checkCancellation()
            hash.update(data: block)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private enum Failure: LocalizedError {
        case missingResource
        case incompatibleWeights
        case download(String)
        case decoderLimit

        var errorDescription: String? {
            switch self {
            case .missingResource: return "The bundled Nano short encoder is missing."
            case .incompatibleWeights: return "Nano encoder weights are incompatible. Delete and download the model again."
            case .download(let file): return "Could not download Nano model file \(file)."
            case .decoderLimit: return "Nano could not transcribe the whole recording."
            }
        }
    }
}
