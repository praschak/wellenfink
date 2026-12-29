import Foundation

enum STFTRoundTrip {
    static func validate(_ input: [Float]) throws -> Float {
        guard !input.isEmpty else { return 0 }
        var output = [Float](repeating: 0, count: input.count)
        var maximumError: Float = 0
        let status = input.withUnsafeBufferPointer { source in
            apollo_stft_roundtrip(
                source.baseAddress,
                Int32(input.count),
                &output,
                &maximumError
            )
        }
        guard status == 0 else {
            throw STFTError.conversionFailed(status)
        }
        return maximumError
    }
}

enum STFTError: LocalizedError {
    case conversionFailed(Int32)

    var errorDescription: String? {
        "The 882-point transform failed with status \(self)."
    }
}
