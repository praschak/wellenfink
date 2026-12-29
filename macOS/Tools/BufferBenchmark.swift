import Foundation

/// Small deterministic benchmark, independent of model loading, networking and audio hardware.
/// swiftc -O Audio/{SourceRing,PlaybackTimeline}.swift Streaming/MetadataTimeline.swift \
///   Tools/BufferBenchmark.swift -o .derived/buffers
@main
struct BufferBenchmark {
    static func main() throws {
        let input = (0..<8192).map { Float($0 % 601) / 601 }
        let frames = 220_500
        let planes = (0..<(2 * frames)).map { Float($0) }
        for run in 0..<6 {
            let ring = SourceRing()
            let start = DispatchTime.now().uptimeNanoseconds
            for _ in 0..<12_000 { try ring.write(interleaved: input) }
            let write = DispatchTime.now().uptimeNanoseconds - start
            let last = try ring.readWindow(start: ring.endFrame - 4096, frameCount: 4096)!
            for i in 0..<4096 {
                precondition(last[i] == input[i * 2] && last[4096 + i] == input[i * 2 + 1])
            }
            let timeline = PlaybackTimeline()
            var sum = Float(0)
            let readStart = DispatchTime.now().uptimeNanoseconds
            for block in 0..<100 {
                let offset = Int64(block * frames)
                try timeline.publish(restored: planes, original: planes, start: offset, metadata: nil)
                for i in 0..<50 {
                    let remote = try timeline.readShared(start: offset + Int64(i * 4410), maximumFrames: 4410)!
                    let local = timeline.read(maximumFrames: 4410, mode: .restored)!
                    sum += local.samples[i] + remote.samples[i]
                }
            }
            let read = DispatchTime.now().uptimeNanoseconds - readStart
            if run > 0 { print("write_ms=\(Double(write)/1e6) read_ms=\(Double(read)/1e6) checksum=\(sum)") }
        }
    }
}
