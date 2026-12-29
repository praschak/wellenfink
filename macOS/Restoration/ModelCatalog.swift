import Foundation

/// A job consumes one finite, channel-planar stereo window at 44.1 kHz.
/// Engines return the same number of samples, aligned to the original timeline.
protocol WindowRestoring {
    func restoreWindow(_ input: [Float]) throws -> [Float]
}

struct RestorationModel: Identifiable, Sendable {
    let id: String
    let name: String
    let summary: String
    let byteCount: Int64
    let downloadURL: URL?
    let license: String
    let sourceDigest: String
    let archiveDigest: String
    let tensorCount: Int
    let makeEngine: @Sendable (ModelArchive) throws -> any WindowRestoring

    func file(in directory: URL) -> URL {
        directory.appendingPathComponent(id + "-" + archiveDigest + ".safetensors")
    }

    func archive(in bundle: Bundle) throws -> ModelArchive {
        guard let url = bundle.url(forResource: id, withExtension: "safetensors") else {
            throw ModelArchiveError.invalidTensor(id + ".safetensors")
        }
        return try verifiedArchive(at: url)
    }

    func verifiedArchive(at url: URL) throws -> ModelArchive {
        guard try url.resourceValues(forKeys: [.fileSizeKey]).fileSize == Int(byteCount) else {
            throw ModelArchiveError.invalidTensor(id)
        }
        let archive = try ModelArchive.load(from: url, expectedSourceSHA256: sourceDigest,
                                            expectedArchiveSHA256: archiveDigest)
        guard archive.tensors.count == tensorCount else { throw ModelArchiveError.invalidHeader }
        return archive
    }

    func load(from directory: URL) throws -> any WindowRestoring {
        if downloadURL == nil { return try load(in: .main) }
        return try makeEngine(verifiedArchive(at: file(in: directory)))
    }

    func load(in bundle: Bundle = .main) throws -> any WindowRestoring {
        try makeEngine(archive(in: bundle))
    }
}

enum ModelCatalog {
    static let apollo = RestorationModel(
        id: "apollo", name: "Apollo",
        summary: "Restores the complex spectrum in 80 fixed frequency bands.",
        byteCount: 66_368_656,
        downloadURL: URL(string: "https://github.com/praschak/wellenfink/releases/download/models-v1/apollo.safetensors")!,
        license: "CC BY-SA 4.0",
        sourceDigest: "99d9af7f1ff20e63c393035513a655392818d66b4d7fc23d658175c1f15e8d76",
        archiveDigest: "aefa4749a552fb2def50c57a7504da1384c0083668af75e9217049defb0a7e66",
        tensorCount: 654, makeEngine: { try ApolloModel(archive: $0) }
    )
    static let mpascnet = RestorationModel(
        id: "mpascnet", name: "MPASCNet",
        summary: "Adapts frequency bands to the signal and restores magnitude and phase separately.",
        byteCount: 25_963_992, downloadURL: nil, license: "CC BY 4.0",
        sourceDigest: "641ba891ca4cfb4589e932b174b73569d2d78ead3d5e750f3f9d5eb6d416bc19",
        archiveDigest: "ff794edbe40e277904ae031f88d0b7c943fc4dcf8b3c643ad3c804f28a05937a",
        tensorCount: 181, makeEngine: { try MPASCNet(archive: $0) }
    )
    static let all = [mpascnet, apollo]

    static func resolve(_ id: String?) -> RestorationModel {
        all.first { $0.id == id } ?? mpascnet
    }
}
