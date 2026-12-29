import Foundation

struct Spectrum {
    let channels: Int
    let timeFrames: Int
    let sampleCount: Int
    let real: [Float]
    let imaginary: [Float]
}

final class SpectralTransformer {
    static let hop = 441
    static let bins = 442

    private let plan: UnsafeMutableRawPointer

    init() throws {
        guard let plan = apollo_stft_create() else {
            throw STFTError.conversionFailed(-2)
        }
        self.plan = plan
    }

    deinit {
        apollo_stft_destroy(plan)
    }

    func analyze(_ input: [Float], channels: Int) throws -> Spectrum {
        guard channels > 0, !input.isEmpty, input.count % channels == 0 else {
            throw STFTError.conversionFailed(-1)
        }
        let sampleCount = input.count / channels
        let timeFrames = sampleCount / Self.hop + 1
        let spectrumSize = timeFrames * Self.bins
        var real = [Float](repeating: 0, count: channels * spectrumSize)
        var imaginary = [Float](repeating: 0, count: channels * spectrumSize)
        let status = input.withUnsafeBufferPointer { source in
            real.withUnsafeMutableBufferPointer { realBuffer in
                imaginary.withUnsafeMutableBufferPointer { imaginaryBuffer in
                    apollo_stft_analyze(
                        plan, source.baseAddress, Int32(channels), Int32(sampleCount),
                        realBuffer.baseAddress, imaginaryBuffer.baseAddress
                    )
                }
            }
        }
        guard status == 0 else { throw STFTError.conversionFailed(status) }
        return Spectrum(
            channels: channels, timeFrames: timeFrames, sampleCount: sampleCount,
            real: real, imaginary: imaginary
        )
    }

    func synthesize(_ spectrum: Spectrum) throws -> [Float] {
        let spectrumSize = spectrum.timeFrames * Self.bins
        guard spectrum.channels > 0,
              spectrum.sampleCount > 0,
              spectrum.timeFrames == spectrum.sampleCount / Self.hop + 1,
              spectrum.real.count == spectrum.channels * spectrumSize,
              spectrum.imaginary.count == spectrum.channels * spectrumSize else {
            throw STFTError.conversionFailed(-1)
        }
        var output = [Float](repeating: 0, count: spectrum.channels * spectrum.sampleCount)
        let status = spectrum.real.withUnsafeBufferPointer { real in
            spectrum.imaginary.withUnsafeBufferPointer { imaginary in
                output.withUnsafeMutableBufferPointer { destination in
                    apollo_stft_synthesize(
                        plan, real.baseAddress, imaginary.baseAddress,
                        Int32(spectrum.channels), Int32(spectrum.sampleCount),
                        destination.baseAddress
                    )
                }
            }
        }
        guard status == 0 else { throw STFTError.conversionFailed(status) }
        return output
    }
}
