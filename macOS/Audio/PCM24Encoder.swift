import Foundation

struct PCM24Packet {
    let data: Data
    let frameCount: Int
    let clippedSamples: Int
}

enum PCM24Encoder {
    /// Exact signed Q1.23 scaling preserves every decoded 24-bit integer.
    static func encode(interleaved samples: [Float]) -> PCM24Packet {
        var output = Data(count: samples.count * 3)
        var clipped = 0
        output.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            for (index, sample) in samples.enumerated() {
                if !sample.isFinite || abs(sample) > 1 { clipped += 1 }
                let finite = sample.isFinite ? sample : 0
                let scaled = min(Float(8_388_607), max(-8_388_608, finite * 8_388_608))
                let integer = Int32(scaled.rounded())
                bytes[index * 3] = UInt8(truncatingIfNeeded: integer)
                bytes[index * 3 + 1] = UInt8(truncatingIfNeeded: integer >> 8)
                bytes[index * 3 + 2] = UInt8(truncatingIfNeeded: integer >> 16)
            }
        }
        return PCM24Packet(data: output, frameCount: samples.count / 2, clippedSamples: clipped)
    }
}
