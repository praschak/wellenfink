// Swift/MLX adaptation of Apollo by Kai Li and Yi Luo, CC BY-SA 4.0. See NOTICE.
import Foundation
import MLX

private struct Projection {
    let matrix: MLXArray
    let bias: MLXArray?

    init(archive: ModelArchive, prefix: String, input: Int, output: Int, dtype: DType = .float32) throws {
        matrix = try archive.mlxArray(
            named: prefix + ".weight", shape: [output, input, 1]
        ).reshaped([output, input]).T.asType(dtype)
        if archive.tensors[prefix + ".bias"] != nil {
            bias = try archive.mlxArray(named: prefix + ".bias", shape: [output]).asType(dtype)
        } else {
            bias = nil
        }
    }

    func apply(_ input: MLXArray) -> MLXArray {
        if let bias {
            return addMM(bias, input, matrix)
        }
        return input.matmul(matrix)
    }
}

private struct FeatureHead {
    let norm: MLXArray
    let projection: Projection

    init(archive: ModelArchive, band: Int, width: Int) throws {
        let inputWidth = width * 2 + 1
        norm = try archive.mlxArray(named: "BN.\(band).0.weight", shape: [inputWidth])
        projection = try Projection(
            archive: archive, prefix: "BN.\(band).1", input: inputWidth, output: 256
        )
    }
}

private struct OutputHead {
    let norm: MLXArray
    let projection: Projection
    let width: Int

    init(archive: ModelArchive, band: Int, width: Int) throws {
        self.width = width
        norm = try archive.mlxArray(named: "output.\(band).0.weight", shape: [256])
        projection = try Projection(
            archive: archive, prefix: "output.\(band).1", input: 256, output: width * 4
        )
    }
}

private struct BandLayer {
    let inputNorm: MLXArray
    let qkv: Projection
    let output: Projection
    let mlpNorm: MLXArray
    let mlpInput: Projection
    let mlpOutput: Projection

    init(archive: ModelArchive, block: Int, dtype: DType) throws {
        let prefix = "net.\(block).band_net"
        inputNorm = try archive.mlxArray(named: prefix + ".input_norm.weight", shape: [256]).asType(dtype)
        qkv = try Projection(archive: archive, prefix: prefix + ".weight", input: 256, output: 768, dtype: dtype)
        output = try Projection(archive: archive, prefix: prefix + ".output", input: 256, output: 256, dtype: dtype)
        mlpNorm = try archive.mlxArray(named: prefix + ".MLP.0.weight", shape: [256]).asType(dtype)
        mlpInput = try Projection(archive: archive, prefix: prefix + ".MLP.1", input: 256, output: 2048, dtype: dtype)
        mlpOutput = try Projection(archive: archive, prefix: prefix + ".MLP_output", input: 1024, output: 256, dtype: dtype)
    }

    func apply(_ input: MLXArray, channels: Int, timeFrames: Int) -> MLXArray {
        let batch = channels * timeFrames
        // Band attention is independent across time. Limit the 2048-wide MLP's
        // activation buffers without cutting the temporal convolution context.
        let rows = input.reshaped([batch, 80, 256])
        let tile = 256
        var parts: [MLXArray] = []
        for start in stride(from: 0, to: batch, by: tile) {
            let part = applyRows(rows[start..<min(batch, start + tile)])
            part.eval()
            parts.append(part)
        }
        return concatenated(parts, axis: 0).reshaped([channels, timeFrames, 80, 256])
    }

    private func applyRows(_ input: MLXArray) -> MLXArray {
        var x = input
        let batch = x.dim(0)
        let normalized = MLXFast.rmsNorm(x, weight: inputNorm, eps: 1e-5)
        let qkv = qkv.apply(normalized)
            .reshaped([batch, 80, 8, 96])
            .transposed(0, 2, 1, 3)
        let parts = qkv.split(parts: 3, axis: -1)
        let query = MLXFast.RoPE(parts[0], dimensions: 32, traditional: true, base: 10_000, scale: 1, offset: 0)
        let key = MLXFast.RoPE(parts[1], dimensions: 32, traditional: true, base: 10_000, scale: 1, offset: 0)
        let attended = MLXFast.scaledDotProductAttention(
            queries: query, keys: key, values: parts[2], scale: 1 / sqrt(Float(32)), mask: .none
        )
        let combined = attended.transposed(0, 2, 1, 3).reshaped([batch, 80, 256])
        x = x + output.apply(combined)
        let mlp = mlpInput.apply(MLXFast.rmsNorm(x, weight: mlpNorm, eps: 1e-5))
        let (gate, value) = mlp.split(axis: -1)
        return x + mlpOutput.apply(bandActivation(gate, value))
    }
}

private struct ResidualTimeLayer {
    let kernel: MLXArray
    let depthBias: MLXArray
    let norm: MLXArray
    let inputProjection: Projection
    let outputProjection: Projection

    init(archive: ModelArchive, block: Int, stage: Int, dtype: DType) throws {
        let prefix = "net.\(block).seq_net.blocks.\(stage).conv"
        kernel = try archive.mlxArray(named: prefix + ".0.weight", shape: [256, 1, 7]).asType(dtype)
        depthBias = try archive.mlxArray(named: prefix + ".0.bias", shape: [256]).asType(dtype)
        norm = try archive.mlxArray(named: prefix + ".1.weight", shape: [256]).asType(dtype)
        inputProjection = try Projection(archive: archive, prefix: prefix + ".2", input: 256, output: 1024, dtype: dtype)
        outputProjection = try Projection(archive: archive, prefix: prefix + ".4", input: 1024, output: 256, dtype: dtype)
    }

    func apply(_ input: MLXArray, channels: Int, timeFrames: Int) -> MLXArray {
        let padding = MLXArray.zeros([channels, 3, 80, 256], dtype: input.dtype)
        let padded = concatenated([padding, input, padding], axis: 1)
        var arguments = [depthBias]
        for tap in 0..<7 {
            arguments.append(padded[0..., tap..<(tap + timeFrames), 0..., 0...])
            arguments.append(kernel[0..., 0, tap])
        }
        let filtered = depthwiseFilter(arguments)[0]
        let normalized = MLXFast.rmsNorm(filtered, weight: norm, eps: 1e-5)
        let projected = outputProjection.apply(compiledSiLU(inputProjection.apply(normalized)))
        return input + projected
    }
}

private struct BSNetLayer {
    let band: BandLayer
    let time: [ResidualTimeLayer]

    init(archive: ModelArchive, block: Int, dtype: DType) throws {
        band = try BandLayer(archive: archive, block: block, dtype: dtype)
        time = try (0..<3).map { try ResidualTimeLayer(archive: archive, block: block, stage: $0, dtype: dtype) }
    }

    func applyBand(_ input: MLXArray) -> MLXArray {
        band.apply(input, channels: input.dim(0), timeFrames: input.dim(1))
    }

    func apply(_ input: MLXArray) -> MLXArray {
        var output = applyBand(input)
        for layer in time {
            output = layer.apply(output, channels: input.dim(0), timeFrames: input.dim(1))
        }
        return output
    }
}

struct ApolloFeatureAnalysis {
    let power: MLXArray
    let features: MLXArray
}

final class ApolloModel {
    static let bandWidths = Array(repeating: 5, count: 79) + [47]

    private let transformer: SpectralTransformer
    private let featureHeads: [FeatureHead]
    private let blocks: [BSNetLayer]
    private let outputHeads: [OutputHead]
    private let blockDType: DType

    init(archive: ModelArchive, blockDType: DType = .float16) throws {
        guard blockDType == .float32 || blockDType == .float16 else {
            throw ApolloModelError.unsupportedPrecision
        }
        self.blockDType = blockDType
        Memory.cacheLimit = 320 * 1024 * 1024
        transformer = try SpectralTransformer()
        featureHeads = try Self.bandWidths.enumerated().map {
            try FeatureHead(archive: archive, band: $0.offset, width: $0.element)
        }
        blocks = try (0..<6).map { try BSNetLayer(archive: archive, block: $0, dtype: blockDType) }
        outputHeads = try Self.bandWidths.enumerated().map {
            try OutputHead(archive: archive, band: $0.offset, width: $0.element)
        }
    }

    convenience init(bundle: Bundle = .main) throws {
        try self.init(archive: ModelCatalog.apollo.archive(in: bundle))
    }

    func extractFeatures(_ spectrum: Spectrum) throws -> ApolloFeatureAnalysis {
        let real = MLXArray(spectrum.real, [spectrum.channels, spectrum.timeFrames, 442])
        let imaginary = MLXArray(spectrum.imaginary, [spectrum.channels, spectrum.timeFrames, 442])
        var powers: [MLXArray] = []
        var features: [MLXArray] = []
        var firstBin = 0
        for (band, width) in Self.bandWidths.enumerated() {
            let range = firstBin..<(firstBin + width)
            let bandReal = real[0..., 0..., range]
            let bandImaginary = imaginary[0..., 0..., range]
            let power = (
                (bandReal.square() + bandImaginary.square()).sum(axis: 2, keepDims: true)
                + Float.ulpOfOne
            ).sqrt()
            let combined = concatenated([
                bandReal / power,
                bandImaginary / power,
                power.log(),
            ], axis: 2)
            let normalized = MLXFast.rmsNorm(combined, weight: featureHeads[band].norm, eps: 1e-5)
            features.append(featureHeads[band].projection.apply(normalized))
            powers.append(power)
            firstBin += width
        }
        return ApolloFeatureAnalysis(
            power: concatenated(powers, axis: 2),
            features: stacked(features, axis: 2)
        )
    }

    func bandStep(_ input: MLXArray, block index: Int) throws -> MLXArray {
        try validate(input, block: index)
        return blocks[index].applyBand(input.asType(blockDType))
    }

    func blockStep(_ input: MLXArray, block index: Int) throws -> MLXArray {
        try validate(input, block: index)
        return blocks[index].apply(input.asType(blockDType))
    }

    func restore(_ input: [Float], channels: Int, blockCount: Int? = nil) throws -> [Float] {
        let blockCount = blockCount ?? blocks.count
        guard (1...blocks.count).contains(blockCount) else { throw ApolloModelError.invalidInput }
        let spectrum = try transformer.analyze(input, channels: channels)
        var features = try extractFeatures(spectrum).features.asType(blockDType)
        for block in blocks.prefix(blockCount) {
            features = block.apply(features)
            features.eval()
        }
        features = features.asType(.float32)
        let estimated = try estimateSpectrum(features, spectrum: spectrum)
        return try transformer.synthesize(estimated)
    }

    func estimateSpectrum(_ input: MLXArray, spectrum: Spectrum) throws -> Spectrum {
        try validate(input, block: 0)
        var real: [MLXArray] = []
        var imaginary: [MLXArray] = []
        for (band, head) in outputHeads.enumerated() {
            let normalized = MLXFast.rmsNorm(
                input[0..., 0..., band, 0...], weight: head.norm, eps: 1e-5
            )
            let projected = head.projection.apply(normalized)
            let (first, second) = projected.split(axis: -1)
            let pair = (first * sigmoid(second)).reshaped([
                spectrum.channels, spectrum.timeFrames, 2, head.width,
            ])
            real.append(pair[0..., 0..., 0, 0...])
            imaginary.append(pair[0..., 0..., 1, 0...])
        }
        return Spectrum(
            channels: spectrum.channels,
            timeFrames: spectrum.timeFrames,
            sampleCount: spectrum.sampleCount,
            real: concatenated(real, axis: 2).asArray(Float.self),
            imaginary: concatenated(imaginary, axis: 2).asArray(Float.self)
        )
    }

    private func validate(_ input: MLXArray, block index: Int) throws {
        guard blocks.indices.contains(index), input.ndim == 4,
              input.dim(2) == 80, input.dim(3) == 256 else {
            throw ApolloModelError.invalidInput
        }
    }
}

enum ApolloModelError: LocalizedError {
    case invalidInput
    case unsupportedPrecision

    var errorDescription: String? {
        switch self {
        case .invalidInput:
            return "Expected channels-last Apollo features and a valid block index."
        case .unsupportedPrecision:
            return "Apollo inner blocks support Float32 and Float16."
        }
    }
}

private func apolloSiLU(_ input: MLXArray) -> MLXArray {
    input * sigmoid(input)
}

extension ApolloModel: WindowRestoring {
    func restoreWindow(_ input: [Float]) throws -> [Float] {
        try restore(input, channels: 2)
    }
}

private let compiledSiLU: @Sendable (MLXArray) -> MLXArray = compile { apolloSiLU($0) }
private let bandActivation: @Sendable (MLXArray, MLXArray) -> MLXArray = compile { gate, value in
    apolloSiLU(apolloSiLU(gate)) * apolloSiLU(value)
}

// Fuse seven taps to avoid repeatedly materializing a full temporal feature map.
private let depthwiseFilter: @Sendable ([MLXArray]) -> [MLXArray] = compile { args in
    var filtered = args[0]
    for tap in 0..<7 {
        filtered = filtered + args[1 + 2 * tap] * args[2 + 2 * tap]
    }
    return [filtered]
}
