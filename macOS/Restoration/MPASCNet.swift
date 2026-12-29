// Swift/MLX adaptation of Xinghour/MPASCNet (Apache-2.0).
// Copyright 2026 MPASCNet Authors. See Resources/ThirdParty/Notices.txt.
import Foundation
import MLX

/// The catalog pins the complete archive, including its tensor names and dimensions.
/// Spectral branches run in Float32. The 6 repeated transformer blocks use Float16.
final class MPASCNet: WindowRestoring {
    private let transform: SpectralTransformer
    private let weights: [String: MLXArray]
    private let encoder = "mp_asc_encoder."
    private let decoder = "mp_asc_decoder."

    init(archive: ModelArchive) throws {
        Memory.cacheLimit = 384 << 20
        transform = try SpectralTransformer()
        var prepared: [String: MLXArray] = [:]
        for (name, descriptor) in archive.tensors {
            var w = try archive.mlxArray(named: name, shape: descriptor.shape)
            if name.hasPrefix("tsroformer.") { w = w.asType(.float16) }
            // PyTorch convolution kernels are OIHW, MLX uses OHWI.
            if w.ndim == 4 && name.hasSuffix(".weight") {
                w = name == "mp_asc_decoder.input.0.weight"
                    ? w.transposed(1, 2, 3, 0) : w.transposed(0, 2, 3, 1)
            } else if w.ndim == 3 {
                w = w.squeezed(axis: 2).T
            } else if w.ndim == 2 && (name.hasSuffix(".weight") || name.contains(".gru.")) {
                w = w.T
            }
            prepared[name] = w
        }
        weights = prepared
        eval(Array(prepared.values))
    }

    func restoreWindow(_ input: [Float]) throws -> [Float] {
        guard !input.isEmpty, input.count.isMultiple(of: 2), input.allSatisfy(\.isFinite) else {
            throw STFTError.conversionFailed(-1)
        }
        let peak = input.reduce(Float(0)) { max($0, abs($1)) }
        if peak == 0 { return input }
        let gain = max(peak, 1e-8)
        let s = try transform.analyze(input.map { $0 / gain }, channels: 2)
        let shape = [2, s.timeFrames, 442, 1]
        let real = MLXArray(s.real, shape)
        let imag = MLXArray(s.imaginary, shape)
        let mag = (real.square() + imag.square() + Float(1e-9)).sqrt().pow(Float(0.3))
        let phase = atan2(imag + Float(1e-10), real + Float(1e-5))
        var x = encode(mag, phase).asType(.float16)
        x.eval()
        for index in 0..<6 {
            x = block(x, prefix: "tsroformer.blocks.\(index).")
            x.eval()
        }
        let (delta, vector) = decode(x.asType(.float32))
        let amplitude = maximum(mag.squeezed(axis: 3) + delta.squeezed(axis: 3), Float(1e-8))
            .pow(Float(1.0 / 0.3))
        let angle = atan2(vector[0..., 0..., 0..., 1], vector[0..., 0..., 0..., 0])
        let re = amplitude * cos(angle)
        let im = amplitude * sin(angle)
        eval(re, im)
        let output = Spectrum(channels: 2, timeFrames: s.timeFrames, sampleCount: s.sampleCount,
                              real: re.asArray(Float.self), imaginary: im.asArray(Float.self))
        return try transform.synthesize(output).map { $0 * gain }
    }

    private func norm(_ x: MLXArray, _ name: String) -> MLXArray {
        MLXFast.rmsNorm(x, weight: weights[name + ".weight"]!, eps: 1e-5)
    }

    private func linear(_ x: MLXArray, _ name: String) -> MLXArray {
        x.matmul(weights[name + ".weight"]!)
    }

    private func convolution(_ x: MLXArray, _ name: String, transpose: Bool = false) -> MLXArray {
        let w = weights[name + ".weight"]!
        let y = transpose ? convTransposed2d(x, w, padding: 1) : conv2d(x, w, padding: 1)
        return y + weights[name + ".bias"]!
    }

    private func ffn(_ x: MLXArray, _ prefix: String, band: Bool = false) -> MLXArray {
        var z = linear(norm(x, prefix + ".MLP.0"), prefix + ".MLP.1")
        // Only the band transformer applies an extra SiLU before splitting the gates.
        if band { z = z * sigmoid(z) }
        let (gate, value) = z.split(axis: -1)
        return x + linear(gate * sigmoid(gate) * value, prefix + ".MLP_output")
    }

    private func heads(_ x: MLXArray, count: Int = 4) -> MLXArray {
        x.reshaped([x.dim(0), x.dim(1), count, -1]).transposed(0, 2, 1, 3)
    }

    // Slice only independent batch rows. Every query still attends to every key.
    // This caps score matrices even on devices without fused 16-wide attention.
    private func attention(_ query: MLXArray, _ key: MLXArray, _ value: MLXArray,
                           bias: MLXArray? = nil) -> MLXArray {
        let batch = key.dim(0)
        let tile = max(1, 16_777_216 / (key.dim(1) * key.dim(2) * query.dim(2)))
        var parts: [MLXArray] = []
        for start in stride(from: 0, to: batch, by: tile) {
            let range = start..<min(start + tile, batch)
            let q = query.dim(0) == 1 ? broadcast(query, to: [range.count] + query.shape.dropFirst()) : query[range]
            let part = MLXFast.scaledDotProductAttention(
                queries: q, keys: key[range], values: value[range], scale: 0.25, mask: bias
            ).transposed(0, 2, 1, 3).reshaped([range.count, query.dim(2), -1])
            part.eval()
            parts.append(part)
        }
        return parts.count == 1 ? parts[0] : concatenated(parts, axis: 0)
    }

    private func learnedQuery(_ prefix: String) -> MLXArray {
        let q = norm(weights[prefix]!, prefix + "_norm")
        return heads(linear(q, prefix + "_proj").expandedDimensions(axis: 0))
    }

    private func encode(_ mag: MLXArray, _ phase: MLXArray) -> MLXArray {
        func branch(_ x: MLXArray, _ name: String) -> MLXArray {
            let path = encoder + name + "_input"
            return norm(convolution(x, path + ".0"), path + ".1").reshaped([-1, 442, 32])
        }
        let m = branch(mag, "mag")
        let p = branch(phase, "pha")
        let a = encoder + "attention."
        let routing = norm(concatenated([m, p], axis: -1), a + "input_norm")
        let v = concatenated([heads(linear(m, a + "mag_value_proj")),
                              heads(linear(p, a + "pha_value_proj"))], axis: -1)
        let attended = attention(learnedQuery(a + "query"), heads(linear(routing, a + "key_proj")),
                                 v, bias: weights[a + "band_bias.position_bias"]!)
        let features = ffn(linear(attended, a + "output"), a + "ffn")
            .reshaped([2, mag.dim(1), 80, 64])
        return norm(convolution(features, encoder + "output.0"), encoder + "output.1")
    }

    private func decode(_ x: MLXArray) -> (MLXArray, MLXArray) {
        let projected = convolution(x, decoder + "input.0", transpose: true)
        let a = decoder + "attention."
        let features = norm(projected, decoder + "input.1").reshaped([-1, 80, 64])
        let routing = norm(features, a + "input_norm")
        let key = heads(linear(routing, a + "key_proj"))
        func branch(_ name: String) -> MLXArray {
            let path = a + name
            let v = heads(linear(routing, path + "_value_proj"))
            let attended = attention(learnedQuery(path + "_query"), key, v,
                                     bias: weights[a + "band_bias.position_bias"]!)
            let output = ffn(linear(attended, path + "_output"), path + "_ffn")
                .reshaped([2, x.dim(1), 442, 32])
            let head = decoder + name + "_output."
            let (values, gates) = convolution(norm(output, head + "0"), head + "1").split(axis: -1)
            let result = values * sigmoid(gates)
            result.eval()
            return result
        }
        return (branch("mag"), branch("pha"))
    }

    private func rotaryAttention(_ x: MLXArray, _ a: String) -> MLXArray {
        let qkv = heads(linear(norm(x, a + "input_norm"), a + "weight"), count: 8)
            .split(parts: 3, axis: -1)
        func rotate(_ y: MLXArray) -> MLXArray {
            MLXFast.RoPE(y, dimensions: 16, traditional: true, base: 10_000, scale: 1, offset: 0)
        }
        let output = attention(rotate(qkv[0]), rotate(qkv[1]), qkv[2])
        return x + linear(output, a + "output")
    }

    private func block(_ x: MLXArray, prefix: String) -> MLXArray {
        let time = x.dim(1)
        let bands = rotaryAttention(x.reshaped([-1, 80, 128]), prefix + "band_block.attention.")
        let z = ffn(bands, prefix + "band_block.ffn", band: true)
            .reshaped([2, time, 80, 128]).transposed(0, 2, 1, 3).reshaped([160, time, 128])
        z.eval()
        let temporal = rotaryAttention(z, prefix + "time_block.attention.")
        return bidirectionalGRU(temporal, prefix + "time_block.ffn.")
            .reshaped([2, 80, time, 128]).transposed(0, 2, 1, 3)
    }

    // PyTorch gate order is reset, update, new. Keep the two candidate biases
    // separate because the reset gate multiplies only the recurrent contribution.
    private let step = compile { (args: [MLXArray]) -> [MLXArray] in
        let h = args[0]
        let i = args[1].split(parts: 3, axis: -1)
        let r = (h.matmul(args[2]) + args[3]).split(parts: 3, axis: -1)
        let reset = sigmoid(i[0] + r[0])
        let update = sigmoid(i[1] + r[1])
        let next = tanh(i[2] + reset * r[2])
        return [next + update * (h - next)]
    }

    private func bidirectionalGRU(_ x: MLXArray, _ path: String) -> MLXArray {
        func both(_ name: String) -> MLXArray {
            let key = path + "gru." + name + "_l0"
            return stacked([weights[key]!, weights[key + "_reverse"]!], axis: 0)
        }
        let z = norm(x, path + "norm").transposed(1, 0, 2)
        let sequence = stacked([z, flipped(z, axis: 0)], axis: 1)
        let inputs = sequence.matmul(both("weight_ih")) + both("bias_ih").expandedDimensions(axis: 1)
        let w = both("weight_hh")
        let b = both("bias_hh").expandedDimensions(axis: 1)
        eval(inputs, w, b)
        var h = MLXArray.zeros([2, x.dim(0), 256], dtype: x.dtype)
        var states: [MLXArray] = []
        states.reserveCapacity(x.dim(1))
        for t in 0..<x.dim(1) {
            h = step([h, inputs[t], w, b])[0]
            states.append(h)
        }
        let result = stacked(states, axis: 0)
        let joined = concatenated([result[0..., 0], flipped(result[0..., 1], axis: 0)], axis: -1)
        return x + linear(joined.transposed(1, 0, 2), path + "output") + weights[path + "output.bias"]!
    }
}
