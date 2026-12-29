import CryptoKit
import Foundation
import MLX

struct TensorDescriptor {
    let name: String
    let dtype: String
    let shape: [Int]
    let offsets: (lower: Int, upper: Int)
}

struct ModelArchive {
    let sourceSHA256: String
    let tensors: [String: TensorDescriptor]
    private let bytes: Data

    static func load(from url: URL, expectedSourceSHA256: String? = nil,
                     expectedArchiveSHA256: String? = nil) throws -> ModelArchive {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        if let expectedArchiveSHA256 {
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard digest == expectedArchiveSHA256 else { throw ModelArchiveError.sourceDigestMismatch }
        }
        guard data.count >= 8 else {
            throw ModelArchiveError.truncatedHeader
        }
        guard let headerLength = Int(exactly: data.prefix(8).withUnsafeBytes {
            UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self))
        }), headerLength > 0, headerLength <= 4_194_304, headerLength <= data.count - 8 else {
            throw ModelArchiveError.truncatedHeader
        }
        let headerData = data.subdata(in: 8..<(8 + headerLength))
        guard let object = try JSONSerialization.jsonObject(with: headerData) as? [String: Any] else {
            throw ModelArchiveError.invalidHeader
        }
        var sourceDigest = ""
        if let metadata = object["__metadata__"] as? [String: String] {
            sourceDigest = metadata["source_sha256"] ?? ""
        }
        if let expectedSourceSHA256,
           sourceDigest.caseInsensitiveCompare(expectedSourceSHA256) != .orderedSame {
            throw ModelArchiveError.sourceDigestMismatch
        }
        var descriptors: [String: TensorDescriptor] = [:]
        for (name, value) in object where name != "__metadata__" {
            guard let tensor = value as? [String: Any],
                  let dtype = tensor["dtype"] as? String,
                  let shape = tensor["shape"] as? [Int],
                  let offsets = tensor["data_offsets"] as? [Int],
                  offsets.count == 2 else {
                throw ModelArchiveError.invalidTensor(name)
            }
            let lower = offsets[0]
            let upper = offsets[1]
            guard lower >= 0, upper >= lower,
                  upper <= data.count - 8 - headerLength else {
                throw ModelArchiveError.invalidTensor(name)
            }
            var size = 4
            for dimension in shape {
                guard dimension > 0, dimension <= data.count / size else {
                    throw ModelArchiveError.invalidTensor(name)
                }
                size *= dimension
            }
            guard dtype == "F32", size == upper - lower else {
                throw ModelArchiveError.invalidTensor(name)
            }
            descriptors[name] = TensorDescriptor(
                name: name, dtype: dtype, shape: shape, offsets: (lower, upper)
            )
        }
        var offset = 0
        for entry in descriptors.values.sorted(by: { $0.offsets.lower < $1.offsets.lower }) {
            guard entry.offsets.lower == offset else { throw ModelArchiveError.invalidHeader }
            offset = entry.offsets.upper
        }
        guard offset == data.count - 8 - headerLength else { throw ModelArchiveError.invalidHeader }
        return ModelArchive(
            sourceSHA256: sourceDigest,
            tensors: descriptors,
            bytes: data.suffix(from: 8 + headerLength)
        )
    }

    func mlxArray(named name: String, shape: [Int]) throws -> MLXArray {
        MLXArray(try float32Values(named: name, shape: shape), shape)
    }

    func float32Values(named name: String, shape expectedShape: [Int]? = nil) throws -> [Float] {
        guard let tensor = tensors[name], tensor.dtype == "F32" else {
            throw ModelArchiveError.invalidTensor(name)
        }
        if let expectedShape, tensor.shape != expectedShape {
            throw ModelArchiveError.shapeMismatch(name)
        }
        let count = tensor.shape.reduce(1, *)
        guard tensor.offsets.upper - tensor.offsets.lower == count * 4 else {
            throw ModelArchiveError.invalidTensor(name)
        }
        // Apple Silicon is little-endian. Copy once, including unaligned legacy headers.
        return [Float](unsafeUninitializedCapacity: count) { buffer, initialized in
            _ = bytes.copyBytes(to: UnsafeMutableRawBufferPointer(buffer),
                                from: (bytes.startIndex + tensor.offsets.lower)..<(bytes.startIndex + tensor.offsets.upper))
            initialized = count
        }
    }
}

enum ModelArchiveError: LocalizedError {
    case truncatedHeader
    case invalidHeader
    case sourceDigestMismatch
    case invalidTensor(String)
    case shapeMismatch(String)

    var errorDescription: String? {
        switch self {
        case .truncatedHeader:
            return "The model archive is incomplete."
        case .invalidHeader:
            return "The model archive header is invalid."
        case .sourceDigestMismatch:
            return "The model weights do not match the verified checkpoint."
        case .invalidTensor(let name):
            return "The model tensor \(name) is missing or invalid."
        case .shapeMismatch(let name):
            return "The model tensor \(name) has an unexpected shape."
        }
    }
}
