import Foundation

final class SourceRing: @unchecked Sendable {
    let channels: Int
    let capacityFrames: Int

    private let lock = NSLock()
    private var droppedFrameCount: Int64 = 0
    private var samples: [Float]
    private var origin: Int64 = 0
    private var end: Int64 = 0

    init(channels: Int = 2, capacityFrames: Int = 1_200_000) {
        precondition(channels > 0 && capacityFrames > 0)
        self.channels = channels
        self.capacityFrames = capacityFrames
        samples = [Float](repeating: 0, count: channels * capacityFrames)
    }

    var droppedFrames: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return droppedFrameCount
    }

    var endFrame: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return end
    }

    var availableFrames: Int {
        lock.lock()
        defer { lock.unlock() }
        return Int(end - origin)
    }

    func write(interleaved input: [Float]) throws {
        guard input.count % channels == 0 else { throw SourceRingError.invalidInput }
        let count = input.count / channels
        guard count <= capacityFrames else { throw SourceRingError.invalidInput }
        guard count > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        let overflow = max(0, count - (capacityFrames - Int(end - origin)))
        if overflow > 0 {
            origin += Int64(overflow)
            droppedFrameCount += Int64(overflow)
        }
        // Deinterleave in at most two contiguous regions per channel.
        let offset = Int(end % Int64(capacityFrames))
        let first = min(count, capacityFrames - offset)
        samples.withUnsafeMutableBufferPointer { storage in
            input.withUnsafeBufferPointer { source in
                for channel in 0..<channels {
                    let src = source.baseAddress! + channel
                    let dst = storage.baseAddress! + channel * capacityFrames
                    for i in 0..<first { dst[offset + i] = src[i * channels] }
                    if count > first {
                        for i in first..<count { dst[i - first] = src[i * channels] }
                    }
                }
            }
        }
        end += Int64(count)
    }

    func readWindow(start: Int64, frameCount: Int) throws -> [Float]? {
        guard start >= 0, frameCount > 0 else { throw SourceRingError.invalidInput }
        lock.lock()
        defer { lock.unlock() }
        guard start >= origin else { throw SourceRingError.overrun }
        guard Int64(frameCount) <= end - start else { return nil }
        let offset = Int(start % Int64(capacityFrames))
        let first = min(frameCount, capacityFrames - offset)
        var output: [Float] = []
        output.reserveCapacity(channels * frameCount)
        for channel in 0..<channels {
            let base = channel * capacityFrames
            let begin = base + offset
            output.append(contentsOf: samples[begin..<(begin + first)])
            if first < frameCount {
                output.append(contentsOf: samples[base..<(base + frameCount - first)])
            }
        }
        return output
    }

    func discard(before frame: Int64) {
        lock.lock()
        origin = max(origin, min(frame, end))
        lock.unlock()
    }

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        origin = 0
        end = 0
        droppedFrameCount = 0
    }
}

enum SourceRingError: LocalizedError, Equatable {
    case invalidInput
    case overrun

    var errorDescription: String? {
        switch self {
        case .invalidInput: return "The source PCM buffer has an invalid size."
        case .overrun: return "The source window was overwritten before it could be restored."
        }
    }
}
