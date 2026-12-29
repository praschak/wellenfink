import Foundation

@main
struct OggSmoke {
    static func main() throws {
        let frameCount = 13_230
        var pcm = Data()
        for index in 0..<(frameCount * 2) {
            let value = (index % 257 - 128) * 64 + (index % 11)
            var sample = Int32(value)
            withUnsafeBytes(of: &sample) { pcm.append(contentsOf: $0.prefix(3)) }
        }
        let stream = OggFLACStream(serial: 0x12345678)
        var output = stream.headers
        let block = OggFLACStream.framesPerPage
        for offset in stride(from: 0, to: frameCount, by: block) {
            let end = min(offset + block, frameCount)
            output.append(try stream.append(pcm: pcm.subdata(in: offset*6..<end*6), frameCount: end - offset))
        }
        output.append(stream.finish())
        let directory = URL(fileURLWithPath: "macOS/.derived")
        try pcm.write(to: directory.appendingPathComponent("native-ogg-input.pcm"))
        try output.write(to: directory.appendingPathComponent("native-probe.ogg"))
        print("ogg_bytes=\(output.count) header_bytes=\(stream.headers.count) pcm_bytes=\(pcm.count)")
    }
}
