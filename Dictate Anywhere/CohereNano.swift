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
    private static let modelFiles = [encoderName, decoderName].flatMap { model in
        ["analytics/coremldata.bin", "coremldata.bin", "metadata.json", "model.mil", weightPath].map {
            model + "/" + $0
        }
    } + ["vocab.json"]

    private let pipeline: CoherePipeline
    private let short: CoherePipeline.LoadedModels
    private let full: CoherePipeline.LoadedModels

    /// Maps a capture length to the appropriate encoder without cropping speech.
    static func usesShortEncoder(sampleCount: Int) -> Bool {
        sampleCount <= shortSampleLimit
    }

    /// The original checkpoint is installed before deriving the local short graph.
    static func isDownloaded(at directory: URL) -> Bool {
        modelFiles.allSatisfy { FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path) }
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
        guard !audio.isEmpty else { return "" }
        let useShort = Self.usesShortEncoder(sampleCount: audio.count)
        let models = useShort ? short : full
        let result = try await pipeline.transcribeLong(audio: audio, models: models, language: language)
        guard result.cappedWindows > 0 else { return result.text }
        let retry = try await pipeline.transcribeLong(
            audio: audio, models: full, language: language,
            chunking: .pauseAligned(maxSeconds: 12, searchSeconds: 3))
        guard retry.cappedWindows == 0 else { throw Failure.decoderLimit }
        return retry.text
    }

    private static func installCheckpoint(at directory: URL) async throws {
        let files = FileManager.default
        let staging = directory.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: staging) }
        for file in modelFiles {
            try Task.checkCancellation()
            let source = try ModelRegistry.resolveModel(repo.remotePath, "q8/" + file, revision: revision)
            let (temporary, response) = try await URLSession.shared.download(from: source)
            defer { try? files.removeItem(at: temporary) }
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw Failure.download(file) }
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
        if shortFiles.allSatisfy({ files.fileExists(atPath: target.appendingPathComponent($0).path) }) {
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
