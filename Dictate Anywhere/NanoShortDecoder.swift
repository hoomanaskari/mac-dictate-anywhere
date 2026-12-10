import Accelerate
import CoreML
import FluidAudio
import Foundation

/// The cache-external Nano v3 decoder specialized for the app's 12-second encoder.
/// The prefill graph evaluates the six prompt positions causally in one call.
nonisolated struct NanoShortDecoder: Sendable {
    private static let contextFrames = 150
    private static let hiddenSize = 1_024
    private static let cacheSlots = 256
    private static let promptCount = 6
    private static let cacheNames = (0..<4).flatMap { ["k_cache_\($0)", "v_cache_\($0)"] }

    let prefill: MLModel
    let decoder: MLModel

    struct Output: Sendable {
        let tokenIDs: [Int]
        let text: String
        let capped: Bool
    }

    func transcribe(_ audio: [Float], models: CoherePipeline.LoadedModels,
                    language: CohereAsrConfig.Language?) throws -> Output {
        // Reuse the stock mel frontend and the already-loaded short encoder.
        try Task.checkCancellation()
        let mel = CohereMelSpectrogram().compute(audio: audio)
        let melFrames = 3_500
        let (padded, valid) = CohereMelSpectrogram.padOrTruncate(
            mel: mel.mel, validFrames: mel.validFrames, fixedFrames: melFrames)
        guard valid > 0 else { throw Failure.unexpectedModelOutput }
        let features = try MLMultiArray(shape: [1, NSNumber(value: padded.count), NSNumber(value: melFrames)], dataType: .float32)
        let featureValues = features.dataPointer.assumingMemoryBound(to: Float.self)
        for (index, row) in padded.enumerated() {
            row.withUnsafeBufferPointer { source in
                if let base = source.baseAddress { featureValues.advanced(by: index * melFrames).update(from: base, count: melFrames) }
            }
        }
        let length = try MLMultiArray(shape: [1], dataType: .int32)
        length[0] = NSNumber(value: valid)
        let encoded = try Self.predict(models.encoder, inputs: ["input_features": features, "feature_length": length])
        let hidden = try Self.array(encoded, "hidden_states")
        let context = try Self.shortContext(from: hidden)
        let validContext = CohereAsrConfig.Model.transcribe2Nano.encoderValidFrames(
            featureLength: valid, encoderSeqLen: Self.contextFrames)
        let prompt = try CohereAsrConfig.Model.transcribe2Nano.promptSequence(language: language)
        let (tokens, capped) = try decode(context: context, valid: validContext, prompt: prompt)
        return Output(tokenIDs: tokens, text: Self.detokenize(tokens, vocabulary: models.vocabulary), capped: capped)
    }

    private func decode(context: MLMultiArray, valid: Int, prompt: [Int]) throws -> ([Int], Bool) {
        let slots = Self.cacheSlots
        let count = Self.promptCount
        guard prompt.count == count else { throw Failure.unexpectedModelOutput }
        let promptIDs = try MLMultiArray(shape: [1, NSNumber(value: count)], dataType: .int32)
        let positions = try MLMultiArray(shape: [1, NSNumber(value: count)], dataType: .int32)
        let causal = try Self.mask(rows: count, columns: slots)
        for (index, token) in prompt.enumerated() {
            promptIDs[index] = NSNumber(value: token)
            positions[index] = NSNumber(value: index)
            Self.unmask(causal, row: index, end: index + 1)
        }
        let cross = try Self.mask(rows: 1, columns: Self.contextFrames)
        Self.unmask(cross, row: 0, end: valid)
        let encoded: [String: MLMultiArray] = ["encoder_hidden_states": context, "cross_attention_mask": cross]
        var prefillInputs = encoded
        prefillInputs["input_id"] = promptIDs
        prefillInputs["position_id"] = positions
        prefillInputs["attention_mask"] = causal
        try Task.checkCancellation()
        var prediction = try Self.predict(prefill, inputs: prefillInputs)

        let inputID = try MLMultiArray(shape: [1, 1], dataType: .int32)
        let positionID = try MLMultiArray(shape: [1, 1], dataType: .int32)
        let mask = try Self.mask(rows: 1, columns: slots)
        Self.unmask(mask, row: 0, end: count)
        let maskData = mask.dataPointer.assumingMemoryBound(to: UInt16.self)
        var inputs = encoded
        inputs["input_id"] = inputID
        inputs["position_id"] = positionID
        inputs["attention_mask"] = mask
        var tokens: [Int] = []
        tokens.reserveCapacity(slots - count + 1)
        for position in count...slots {
            try Task.checkCancellation()
            let logits = try Self.array(prediction, "logits")
            guard logits.dataType == .float32, let stride = logits.strides.last else {
                throw Failure.unexpectedModelOutput
            }
            var value: Float = 0
            var index: vDSP_Length = 0
            vDSP_maxvi(logits.dataPointer.assumingMemoryBound(to: Float.self), stride.intValue, &value, &index, vDSP_Length(logits.count))
            let token = Int(index)
            if token == CohereAsrConfig.SpecialTokens.eosToken { return (tokens, false) }
            tokens.append(token)
            if position == slots { break }
            for name in Self.cacheNames { inputs[name] = try Self.array(prediction, name + "_out") }
            inputID.dataPointer.assumingMemoryBound(to: Int32.self).pointee = Int32(token)
            positionID.dataPointer.assumingMemoryBound(to: Int32.self).pointee = Int32(position)
            maskData[position * mask.strides[3].intValue] = 0
            prediction = try Self.predict(decoder, inputs: inputs)
        }
        return (tokens, true)
    }

    private static func shortContext(from hidden: MLMultiArray) throws -> MLMultiArray {
        guard hidden.dataType == .float16, hidden.shape.count == 3, hidden.shape[0].intValue == 1,
              hidden.shape[1].intValue >= contextFrames, hidden.shape[2].intValue == hiddenSize else {
            throw Failure.unexpectedModelOutput
        }
        let context = try MLMultiArray(shape: [1, NSNumber(value: contextFrames), NSNumber(value: hiddenSize)], dataType: .float16)
        let source = hidden.dataPointer.assumingMemoryBound(to: UInt16.self)
        let destination = context.dataPointer.assumingMemoryBound(to: UInt16.self)
        let sourceRow = hidden.strides[1].intValue
        let sourceColumn = hidden.strides[2].intValue
        let targetRow = context.strides[1].intValue
        for row in 0..<contextFrames {
            if sourceColumn == 1 {
                destination.advanced(by: row * targetRow).update(from: source.advanced(by: row * sourceRow), count: hiddenSize)
            } else {
                for column in 0..<hiddenSize { destination[row * targetRow + column] = source[row * sourceRow + column * sourceColumn] }
            }
        }
        return context
    }

    private static func mask(rows: Int, columns: Int) throws -> MLMultiArray {
        let mask = try MLMultiArray(shape: [1, 1, NSNumber(value: rows), NSNumber(value: columns)], dataType: .float16)
        // The graph uses binary16 masks. Store the bit pattern directly so
        // the Intel slice can compile without native Swift Float16 support.
        let masked: UInt16 = 0xf0e2 // -10,000 in IEEE 754 binary16.
        mask.dataPointer.assumingMemoryBound(to: UInt16.self).update(repeating: masked, count: mask.count)
        return mask
    }

    private static func unmask(_ mask: MLMultiArray, row: Int, end: Int) {
        let ptr = mask.dataPointer.assumingMemoryBound(to: UInt16.self)
        let offset = row * mask.strides[2].intValue
        let stride = mask.strides[3].intValue
        for column in 0..<end { ptr[offset + column * stride] = 0 }
    }

    private static func predict(_ model: MLModel, inputs: [String: MLMultiArray]) throws -> any MLFeatureProvider {
        try autoreleasepool {
            try model.prediction(from: MLDictionaryFeatureProvider(dictionary: inputs.mapValues(MLFeatureValue.init(multiArray:))))
        }
    }

    private static func array(_ prediction: any MLFeatureProvider, _ name: String) throws -> MLMultiArray {
        guard let value = prediction.featureValue(for: name)?.multiArrayValue else { throw Failure.unexpectedModelOutput }
        return value
    }

    /// Same SentencePiece whitespace and byte fallback as the stock Nano path.
    private static func detokenize(_ tokens: [Int], vocabulary: [Int: String]) -> String {
        var text = ""
        var bytes: [UInt8] = []
        for token in tokens where token > 4 {
            guard let piece = vocabulary[token], !piece.isEmpty, !piece.hasPrefix("<|") else { continue }
            if piece.count == 6, piece.hasPrefix("<0x"), piece.hasSuffix(">"),
               let byte = UInt8(piece.dropFirst(3).dropLast(), radix: 16) {
                bytes.append(byte)
            } else {
                text += String(decoding: bytes, as: UTF8.self) + piece
                bytes.removeAll(keepingCapacity: true)
            }
        }
        text += String(decoding: bytes, as: UTF8.self)
        return text.replacingOccurrences(of: "\u{2581}", with: " ").trimmingCharacters(in: .whitespaces)
    }

    private enum Failure: Error { case unexpectedModelOutput }
}
