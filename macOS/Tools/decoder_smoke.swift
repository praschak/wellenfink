import AudioToolbox
import Foundation

@main
struct DecoderSmoke {
    static func main() {
        do {
            guard CommandLine.arguments.count > 1 else { exit(2) }
            let data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
            let path = CommandLine.arguments[1]
            let hint = path.hasSuffix(".mp3") ? kAudioFileMP3Type : (path.hasSuffix(".aac") ? kAudioFileAAC_ADTSType : kAudioFileFLACType)
            var failures = 0
            for chunkSize in [data.count, 4096, 7, 1] {
                var samples: [Float] = []
                let decoder = try NativeStreamDecoder(fileTypeHint: hint) { samples.append(contentsOf: $0) }
                for offset in stride(from: 0, to: data.count, by: chunkSize) {
                    try decoder.append(data.subdata(in: offset..<min(offset + chunkSize, data.count)))
                }
                try decoder.finish()
                let wasReady = decoder.isReady
                decoder.close()
                let frames = samples.count / 2
                let energy = samples.reduce(0.0) { $0 + Double($1) * Double($1) }
                print("chunk_bytes=\(chunkSize) frames=\(frames) energy=\(energy) ready=\(wasReady) packets=\(decoder.receivedPackets) attempts=\(decoder.conversionAttempts) input=\(decoder.inputSampleRate)x\(decoder.inputChannels) bytes=\(decoder.parsedBytes) properties=\(decoder.propertyEvents) last=\(decoder.lastProperty)")
                if !wasReady || frames <= 15_000 || samples.count % 2 != 0 || !samples.allSatisfy(\.isFinite) || energy <= 1 {
                    failures += 1
                }
            }
            if failures > 0 { exit(1) }
        } catch {
            FileHandle.standardError.write(Data("Decoder failed: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }
}
