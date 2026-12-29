import Foundation

@main
struct FlacSmoke {
    static func main() {
        let frameCount = CommandLine.arguments.dropFirst().first.flatMap(Int.init) ?? 4410
        var pcm = Data()
        pcm.reserveCapacity(frameCount * 6)
        for index in 0..<(frameCount * 2) {
            let value = (index % 257 - 128) * 64 + (index % 11)
            var sample = Int32(value)
            withUnsafeBytes(of: &sample) { raw in
                pcm.append(contentsOf: raw.prefix(3))
            }
        }

        let fixed = CommandLine.arguments.contains("--fixed")
        do {
            try pcm.write(to: URL(fileURLWithPath: "macOS/.derived/native-input.pcm"))
            let encoded = try FlacEncoder().encode(pcm: pcm, frameCount: frameCount, fixedBlockSize: fixed)
            print("cookie_bytes=\(encoded.magicCookie.count)")
            print("packet_bytes=\(encoded.packetData.count)")
            print("cookie_prefix=\(encoded.magicCookie.prefix(24).map { String(format: "%02x", $0) }.joined())")
            print("packet_prefix=\(encoded.packetData.prefix(16).map { String(format: "%02x", $0) }.joined())")
            let destination = URL(fileURLWithPath: "macOS/.derived/native-probe.flac")
            try encoded.nativeFLACData.write(to: destination)
            print("file=\(destination.path)")
        } catch {
            print("error=\(error.localizedDescription)")
            exit(1)
        }
    }
}
