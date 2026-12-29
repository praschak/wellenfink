import Foundation

final class OfflineChunker {
    private let chunkFrames = 264_600
    private let overlapFrames = 44_100
    private let paddingFrames = 44_100
    private var paddedFrames: Int { chunkFrames + 2 * paddingFrames }
    private var hopFrames: Int { chunkFrames - overlapFrames }

    private let source = SourceRing(channels: 2, capacityFrames: 573_300)
    private let restore: ([Float]) throws -> [Float]
    private let sink: ([Float]) throws -> Void
    private let shouldCancel: () -> Bool
    private var nextIndex: Int64 = 0
    private var pendingAudio: [Float] = []
    private var pendingWeight: [Float] = []
    private var writtenFrames: Int64 = 0
    private(set) var completed = false

    init(
        restore: @escaping ([Float]) throws -> [Float],
        sink: @escaping([Float]) throws -> Void,
        shouldCancel: @escaping () -> Bool = { false }
    ) {
        self.restore = restore
        self.sink = sink
        self.shouldCancel = shouldCancel
    }

    func append(_ samples: [Float]) throws {
        try source.write(interleaved: samples)
        try process(final: false)
    }

    func finish() throws {
        try process(final: true)
    }

    private func process(final: Bool) throws {
        if completed { return }
        let total = source.endFrame
        if final && total <= chunkFrames {
            guard total > 0 else { throw OfflineChunkerError.invalidLength }
            let input = try source.readWindow(start: 0, frameCount: Int(total))!
            if shouldCancel() { throw CancellationError() }
            let output = try restore(input)
            if shouldCancel() { throw CancellationError() }
            guard output.count == input.count, output.allSatisfy(\.isFinite) else {
                throw OfflineChunkerError.invalidModelOutput
            }
            try emit(output)
            completed = true
            return
        }
        while true {
            let start = nextIndex * Int64(hopFrames)
            if !final && start + Int64(chunkFrames) >= total { return }
            let count = final ? 1 + (total - Int64(chunkFrames) + Int64(hopFrames) - 1) / Int64(hopFrames) : Int64.max
            guard nextIndex < count else {
                completed = true
                return
            }
            let last = final && nextIndex == count - 1
            let end = min(start + Int64(chunkFrames), total)
            var paddedStart = max(0, start - Int64(paddingFrames))
            if last { paddedStart = max(0, total - Int64(paddedFrames)) }
            let available = max(0, total - paddedStart)
            let readCount = min(Int64(paddedFrames), available)
            if !final && readCount < paddedFrames { return }
            var input = [Float](repeating: 0, count: 2 * paddedFrames)
            if readCount > 0 {
                guard let partial = try source.readWindow(start: paddedStart, frameCount: Int(readCount)) else {
                    return
                }
                for channel in 0..<2 {
                    input.replaceSubrange(
                        channel * paddedFrames..<(channel * paddedFrames + Int(readCount)),
                        with: partial[channel * Int(readCount)..<((channel + 1) * Int(readCount))]
                    )
                }
            }
            if shouldCancel() { throw CancellationError() }
            let restored = try restore(input)
            if shouldCancel() { throw CancellationError() }
            guard restored.count == input.count, restored.allSatisfy(\.isFinite) else {
                throw OfflineChunkerError.invalidModelOutput
            }
            let validLength = Int(end - start)
            let validStart = Int(start - paddedStart)
            let fadeLength = min(overlapFrames, validLength)
            let fadeIn = nextIndex > 0
            let fadeOut = !last
            var weights = [Float](repeating: 1, count: validLength)
            if fadeIn {
                for index in 0..<fadeLength { weights[index] = Float(index) / Float(fadeLength - 1) }
            }
            if fadeOut {
                for index in 0..<fadeLength {
                    weights[validLength - fadeLength + index] = 1 - Float(index) / Float(fadeLength - 1)
                }
            }
            var weighted = [Float](repeating: 0, count: validLength * 2)
            for channel in 0..<2 {
                for index in 0..<validLength {
                    weighted[channel * validLength + index] = restored[
                        channel * paddedFrames + validStart + index
                    ] * weights[index]
                }
            }
            let emitEnd = validLength - (fadeOut ? overlapFrames : 0)
            var ready: [Float] = []
            ready.reserveCapacity(emitEnd * 2)
            if pendingWeight.isEmpty {
                for channel in 0..<2 {
                    for index in 0..<emitEnd {
                        ready.append(weighted[channel * validLength + index] / weights[index])
                    }
                }
            } else {
                guard pendingWeight.count == overlapFrames, pendingAudio.count == overlapFrames * 2 else {
                    throw OfflineChunkerError.invalidLength
                }
                for channel in 0..<2 {
                    for index in 0..<overlapFrames {
                        let divisor = pendingWeight[index] + weights[index]
                        guard divisor > 0 else { throw OfflineChunkerError.uncoveredOutput }
                        ready.append((
                            pendingAudio[channel * overlapFrames + index]
                            + weighted[channel * validLength + index]
                        ) / divisor)
                    }
                    for index in overlapFrames..<emitEnd {
                        ready.append(weighted[channel * validLength + index] / weights[index])
                    }
                }
            }
            try emit(ready)
            if fadeOut {
                pendingWeight = Array(weights.suffix(overlapFrames))
                pendingAudio = []
                for channel in 0..<2 {
                    let start = channel * validLength + validLength - overlapFrames
                    pendingAudio.append(contentsOf: weighted[start..<(start + overlapFrames)])
                }
            } else {
                pendingWeight = []
                pendingAudio = []
            }
            nextIndex += 1
            if last {
                guard writtenFrames == total else { throw OfflineChunkerError.invalidLength }
                completed = true
                return
            }
        }
    }

    private func emit(_ planar: [Float]) throws {
        let frames = planar.count / 2
        var interleaved = [Float](repeating: 0, count: planar.count)
        for frame in 0..<frames {
            interleaved[frame * 2] = planar[frame]
            interleaved[frame * 2 + 1] = planar[frames + frame]
        }
        try sink(interleaved)
        writtenFrames += Int64(frames)
    }
}

enum OfflineChunkerError: LocalizedError {
    case invalidLength
    case invalidModelOutput
    case uncoveredOutput

    var errorDescription: String? {
        switch self {
        case .invalidLength: return "Offline chunking produced an unexpected frame count."
        case .invalidModelOutput: return "The model returned invalid samples during file conversion."
        case .uncoveredOutput: return "The offline overlap left an uncovered sample."
        }
    }
}
