import Foundation

@main
struct ArchiveSmoke {
    static func main() throws {
        let archive = try ModelArchive.load(
            from: URL(fileURLWithPath: "macOS/Restoration/apollo.safetensors"),
            expectedSourceSHA256: "99d9af7f1ff20e63c393035513a655392818d66b4d7fc23d658175c1f15e8d76"
        )
        let weight = try archive.float32Values(
            named: "net.0.band_net.input_norm.weight", shape: [256]
        )
        print("tensors=\(archive.tensors.count)")
        print("source=\(archive.sourceSHA256)")
        print("weight_count=\(weight.count)")
        print("first_weight=\(weight[0])")
    }
}
