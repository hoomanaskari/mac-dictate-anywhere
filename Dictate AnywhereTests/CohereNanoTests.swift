import FluidAudio
import XCTest
@testable import Dictate_Anywhere

final class CohereNanoTests: XCTestCase {
    func testEncoderSelectionAtTwelveSecondBoundary() {
        let boundary = 192_000
        XCTAssertTrue(CohereNano.usesShortEncoder(sampleCount: boundary - 1))
        XCTAssertTrue(CohereNano.usesShortEncoder(sampleCount: boundary))
        XCTAssertFalse(CohereNano.usesShortEncoder(sampleCount: boundary + 1))
    }

    func testCappedWindowRetryCutsAtQuietAudioNearTheMiddle() throws {
        let rate = BatchTranscriptionPolicy.sampleRate
        let midpoint = 8 * rate
        let quietPoint = midpoint - rate / 4
        let radius = rate / 40
        var audio = [Float](repeating: 0.125, count: 16 * rate)
        audio.replaceSubrange((quietPoint - radius)..<(quietPoint + radius),
                              with: repeatElement(Float(0), count: radius * 2))

        let cut = try XCTUnwrap(CohereNano.retrySplit(in: audio))
        XCTAssertEqual(cut, quietPoint)
        XCTAssertEqual(Array(audio[..<cut]) + Array(audio[cut...]), audio)
        XCTAssertNil(CohereNano.retrySplit(in: Array(audio.prefix(2 * rate))))
    }

    func testNanoUsesTheOptionalLocalCatalog() {
        let model = ParakeetModelChoice.cohereNano
        XCTAssertTrue(ParakeetModelChoice.compatibleCatalogChoices(for: .dutch, hasNeuralEngine: true).contains(model))
        XCTAssertFalse(ParakeetModelChoice.compatibleCatalogChoices(for: .dutch, hasNeuralEngine: false).contains(model))
        XCTAssertFalse(ParakeetModelChoice.compatibleCatalogChoices(for: .swedish, hasNeuralEngine: true).contains(model))
        XCTAssertFalse(model.usesTrueStreaming)
        XCTAssertFalse(model.supportsFluidAudioVocabulary)
    }

    func testShortEncoderAssetsArePackaged() {
        for resource in ["NanoShortDecoder", "NanoShortPrefill"] {
            XCTAssertNotNil(Bundle.main.url(forResource: resource, withExtension: "spec"))
        }
        for suffix in ["spec", "bin", "manifest"] {
            XCTAssertNotNil(Bundle.main.url(forResource: "NanoShortEncoder", withExtension: suffix))
        }
    }

    func testInstalledCheckpointMatchesTheOriginalDecoder() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let shortPath = environment["NANO_SMOKE_SHORT_AUDIO"],
              let longPath = environment["NANO_SMOKE_LONG_AUDIO"] else {
            throw XCTSkip("Set NANO_SMOKE_SHORT_AUDIO and NANO_SMOKE_LONG_AUDIO to check an installed Nano model.")
        }
        let files = FileManager.default
        let support = try XCTUnwrap(files.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
        let installed = support.appendingPathComponent("FluidAudio/Models").appendingPathComponent(CohereNano.cacheDirectoryName)
        try XCTSkipUnless(CohereNano.isDownloaded(at: installed), "Download Nano in the app first.")
        let temporary = files.temporaryDirectory.appendingPathComponent("NanoSmoke-\(UUID().uuidString)")
        try files.createDirectory(at: temporary, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: temporary) }
        for item in ["cohere_encoder.mlmodelc", "cohere_decoder_cache_external_v3.mlmodelc", "vocab.json"] {
            try files.copyItem(at: installed.appendingPathComponent(item), to: temporary.appendingPathComponent(item))
        }
        let vocabulary = temporary.appendingPathComponent("vocab.json")
        let bytes = try Data(contentsOf: vocabulary)
        try Data(bytes.dropLast()).write(to: vocabulary)
        XCTAssertFalse(CohereNano.isDownloaded(at: temporary), "A truncated checkpoint must stay downloadable")
        try bytes.write(to: vocabulary)
        XCTAssertTrue(CohereNano.isDownloaded(at: temporary))

        let cachedShort = temporary.appendingPathComponent("short12-v1/cohere_encoder.mlmodelc")
        for path in ["weights/weight.bin", "weights/short-window.bin", "coremldata.bin", "model.mil"] {
            let item = cachedShort.appendingPathComponent(path)
            try files.createDirectory(at: item.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: item)
        }
        let nano = try await CohereNano.load(from: temporary, download: false)
        let original = try await CoherePipeline.loadModels(
            encoderDir: installed, decoderDir: installed, vocabDir: installed, model: .transcribe2Nano)
        let pipeline = CoherePipeline()
        let converter = AudioConverter(sampleRate: 16_000)
        let short = try converter.resampleAudioFile(path: shortPath)
        let long = try converter.resampleAudioFile(path: longPath)
        XCTAssertLessThanOrEqual(short.count, CohereNano.shortSampleLimit)
        XCTAssertGreaterThan(long.count, CohereNano.shortSampleLimit)
        let shortModels = try await CoherePipeline.loadModels(encoderDir: temporary.appendingPathComponent("short12-v1"),
            decoderDir: temporary, vocabDir: temporary, model: .transcribe2Nano)
        let stockShort = try await pipeline.transcribeLong(audio: short, models: shortModels, language: .english)
        let optimized = try XCTUnwrap(nano.optimizedShortTranscript(short, language: .english))
        XCTAssertEqual(optimized.tokenIDs, stockShort.tokenIds)
        XCTAssertEqual(Data(optimized.text.utf8), Data(stockShort.text.utf8))
        XCTAssertEqual(optimized.capped, stockShort.cappedWindows != 0)
        XCTAssertNil(try nano.optimizedShortTranscript(long, language: .english))
        let fixtures = [short, long]
        var expectedTranscripts: [Data] = []
        for audio in fixtures {
            let actual = try await nano.transcribe(audio, language: .english)
            let expected = try await pipeline.transcribeLong(audio: audio, models: original, language: .english)
            XCTAssertFalse(actual.isEmpty)
            XCTAssertEqual(Data(actual.utf8), Data(expected.text.utf8))
            expectedTranscripts.append(Data(expected.text.utf8))
        }

        // All required cache files are nonempty, but Core ML cannot load this
        // encoder. The stock checkpoint is still intact.
        try files.removeItem(at: cachedShort)
        for path in ["weights/weight.bin", "weights/short-window.bin", "coremldata.bin", "model.mil"] {
            let item = cachedShort.appendingPathComponent(path)
            try files.createDirectory(at: item.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([0]).write(to: item)
        }
        let fallback = try await CohereNano.load(from: temporary, download: false)
        XCTAssertNil(try fallback.optimizedShortTranscript(short, language: .english))
        XCTAssertFalse(files.fileExists(atPath: cachedShort.path))
        try await fallback.warmUp(audio: short)
        for (audio, expected) in zip(fixtures, expectedTranscripts) {
            let actual = try await fallback.transcribe(audio, language: .english)
            XCTAssertEqual(Data(actual.utf8), expected)
        }
    }

}
