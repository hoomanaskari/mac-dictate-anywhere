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

    func testNanoUsesTheOptionalLocalCatalog() {
        let model = ParakeetModelChoice.cohereNano
        XCTAssertTrue(ParakeetModelChoice.compatibleCatalogChoices(for: .dutch, hasNeuralEngine: true).contains(model))
        XCTAssertFalse(ParakeetModelChoice.compatibleCatalogChoices(for: .dutch, hasNeuralEngine: false).contains(model))
        XCTAssertFalse(ParakeetModelChoice.compatibleCatalogChoices(for: .swedish, hasNeuralEngine: true).contains(model))
        XCTAssertFalse(model.usesTrueStreaming)
        XCTAssertFalse(model.supportsFluidAudioVocabulary)
    }

    func testShortEncoderAssetsArePackaged() {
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
        let nano = try await CohereNano.load(from: temporary, download: false)
        let original = try await CoherePipeline.loadModels(
            encoderDir: installed, decoderDir: installed, vocabDir: installed, model: .transcribe2Nano)
        let pipeline = CoherePipeline()
        let converter = AudioConverter(sampleRate: 16_000)
        let short = try converter.resampleAudioFile(path: shortPath)
        let long = try converter.resampleAudioFile(path: longPath)
        XCTAssertLessThanOrEqual(short.count, CohereNano.shortSampleLimit)
        XCTAssertGreaterThan(long.count, CohereNano.shortSampleLimit)
        for audio in [short, long] {
            let actual = try await nano.transcribe(audio, language: .english)
            let expected = try await pipeline.transcribeLong(audio: audio, models: original, language: .english)
            XCTAssertFalse(actual.isEmpty)
            XCTAssertEqual(actual, expected.text)
        }
    }

}
