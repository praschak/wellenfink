import Foundation

@main
struct FLACWriterSmoke {
    static func main() throws {
        let directory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("macOS/.derived")
        let source = directory.appendingPathComponent("decoder-source.wav")
        let destination = directory.appendingPathComponent("writer-smoke.flac")
        try? FileManager.default.removeItem(at: destination)
        let writer = try NativeFLACFileWriter(source: source, destination: destination, metadata: nil)
        let samples = (0..<(8820 * 2)).map { Float(sin(Double($0) * 0.01)) * 0.1 }
        try writer.append(samples)
        try writer.finish()
        print("frames=\(writer.writtenFrames)")
    }
}
