import Foundation

enum MonitoringMode: Hashable, Sendable {
    case original
    case restored
}

struct PlaybackRead: Sendable {
    let samples: [Float]
    let startFrame: Int64
    let title: String?
}

final class PlaybackTimeline: @unchecked Sendable {
    private struct Chunk {
        let restored: [Float]
        let original: [Float]
        let metadata: MetadataTimeline?
        let startFrame: Int64
    }

    private let channels: Int
    private let capacityFrames: Int
    private let lock = NSLock()
    private var chunks: [Chunk] = []
    // Local playback may consume its queue ahead of any network cursor.
    // Retain only the restored channel buffers in the bounded shared history.
    private var history: [Chunk] = []
    private var finished = false
    private var localMonitoring = true
    private var localStart: DispatchTime = .now()

    /// Anchor the local sample clock to the first inference deadline. Otherwise
    /// a fast first window leaves no reserve for a slower subsequent window.
    func setLocalStart(_ deadline: DispatchTime) {
        lock.withLock { localStart = deadline }
    }

    var readyForLocalPlayback: Bool {
        lock.withLock { !finished && bufferedFrames > 0 && .now() >= localStart }
    }
    private var firstChunkOffset = 0
    private var bufferedFrames = 0
    private var published = 0 as Int64
    private var consumed = 0 as Int64
    private var currentTitle: String?
    private var previousMode: MonitoringMode?
    private var fadeRemaining = 0
    private var droppedFrameCount: Int64 = 0

    init(channels: Int = 2, capacityFrames: Int = 60 * 44_100) {
        self.channels = channels
        self.capacityFrames = capacityFrames
    }

    var droppedFrames: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return droppedFrameCount
    }

    var availableFrames: Int {
        lock.lock()
        defer { lock.unlock() }
        return bufferedFrames
    }

    var publishedFrames: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return published
    }

    var latestTitle: String? {
        lock.withLock { history.last?.metadata?.title(at: published) }
    }

    var consumedFrames: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return consumed
    }

    func publish(restored: [Float], original: [Float], start: Int64, metadata: MetadataTimeline?) throws {
        guard restored.count == original.count, restored.count % channels == 0 else {
            throw PlaybackTimelineError.discontinuity
        }
        let frameCount = restored.count / channels
        guard frameCount > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        guard !finished, start == published else { throw PlaybackTimelineError.discontinuity }
        // Remote listeners only need restored history. Keep one original
        // window so local A/B monitoring can join without another capture.
        if !localMonitoring {
            chunks.removeAll(keepingCapacity: true)
            firstChunkOffset = 0
            bufferedFrames = 0
            consumed = start
        }
        chunks.append(Chunk(restored: restored, original: original, metadata: metadata, startFrame: start))
        bufferedFrames += frameCount
        published += Int64(frameCount)
        history.append(Chunk(restored: restored, original: [], metadata: metadata, startFrame: start))
        while let first = history.first, history.count > 1,
              published - first.startFrame > Int64(capacityFrames) {
            history.removeFirst()
        }
        while bufferedFrames > capacityFrames, !chunks.isEmpty {
            let dropped = chunks[0].restored.count / channels - firstChunkOffset
            bufferedFrames -= dropped
            consumed += Int64(dropped)
            droppedFrameCount += Int64(dropped)
            chunks.removeFirst()
            firstChunkOffset = 0
        }
    }

    func read(maximumFrames: Int, mode: MonitoringMode) -> PlaybackRead? {
        guard maximumFrames > 0 else { return nil }
        lock.lock()
        defer { lock.unlock() }
        guard !chunks.isEmpty else { return nil }
        let start = consumed
        var output: [Float] = []
        output.reserveCapacity(min(maximumFrames, bufferedFrames) * channels)
        while output.count / channels < maximumFrames, !chunks.isEmpty {
            let chunk = chunks[0]
            let chunkFrames = chunk.restored.count / channels
            let available = chunkFrames - firstChunkOffset
            let count = min(available, maximumFrames - output.count / channels)
            if previousMode != mode {
                fadeRemaining = previousMode == nil ? 0 : 256
                previousMode = mode
            }
            let target = mode == .restored ? chunk.restored : chunk.original
            let fadeCount = min(count, fadeRemaining)
            if fadeCount > 0 {
                let source = mode == .restored ? chunk.original : chunk.restored
                for index in 0..<fadeCount {
                    let fade = 1 - Float(fadeRemaining - 1) / 256
                    for channel in 0..<channels {
                        let position = channel * chunkFrames + firstChunkOffset + index
                        output.append(source[position] * (1 - fade) + target[position] * fade)
                    }
                    fadeRemaining -= 1
                }
            }
            appendInterleaved(target, frames: chunkFrames, offset: firstChunkOffset + fadeCount,
                              count: count - fadeCount, to: &output)
            firstChunkOffset += count
            consumed += Int64(count)
            if let metadata = chunk.metadata {
                currentTitle = metadata.title(at: consumed)
            }
            bufferedFrames -= count
            if firstChunkOffset == chunkFrames {
                chunks.removeFirst()
                firstChunkOffset = 0
            }
        }
        return PlaybackRead(samples: output, startFrame: start, title: currentTitle)
    }

    func availableSharedFrames(from start: Int64) throws -> Int64 {
        try lock.withLock {
            guard !finished else { throw PlaybackTimelineError.ended }
            if let first = history.first, start < first.startFrame { throw PlaybackTimelineError.overrun }
            return max(0, published - start)
        }
    }

    func readShared(start: Int64, maximumFrames: Int) throws -> PlaybackRead? {
        guard start >= 0, maximumFrames > 0 else { return nil }
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { throw PlaybackTimelineError.ended }
        guard start < published, let first = history.first else { return nil }
        guard start >= first.startFrame else { throw PlaybackTimelineError.overrun }
        var output: [Float] = []
        output.reserveCapacity(min(maximumFrames, Int(published - start)) * channels)
        var position = start
        var metadata: MetadataTimeline?
        while position < published && output.count / channels < maximumFrames {
            guard let chunk = history.first(where: {
                position >= $0.startFrame && position < $0.startFrame + Int64($0.restored.count / channels)
            }) else { throw PlaybackTimelineError.overrun }
            let chunkFrames = chunk.restored.count / channels
            let offset = Int(position - chunk.startFrame)
            let count = min(chunkFrames - offset, maximumFrames - output.count / channels)
            appendInterleaved(chunk.restored, frames: chunkFrames, offset: offset, count: count, to: &output)
            position += Int64(count)
            metadata = chunk.metadata
        }
        return PlaybackRead(samples: output, startFrame: start, title: metadata?.title(at: position))
    }

    // Both consumers hold the timeline lock. Keep the normal stereo path
    // free of per-sample branching, including outside the 256-frame fade.
    private func appendInterleaved(_ samples: [Float], frames: Int, offset: Int, count: Int,
                                   to output: inout [Float]) {
        let range = offset..<(offset + count)
        if channels == 2 {
            for i in range {
                output.append(samples[i])
                output.append(samples[frames + i])
            }
        } else {
            for i in range {
                for channel in 0..<channels { output.append(samples[channel * frames + i]) }
            }
        }
    }

    func finish() {
        lock.lock()
        finished = true
        history.removeAll()
        lock.unlock()
    }

    func setLocalMonitoring(_ enabled: Bool) {
        lock.lock()
        localMonitoring = enabled
        defer { lock.unlock() }
        while chunks.count > 1 {
            let remaining = chunks.removeFirst().restored.count / channels - firstChunkOffset
            firstChunkOffset = 0
            consumed += Int64(remaining)
            bufferedFrames -= remaining
        }
    }

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        history.removeAll()
        finished = false
        localStart = .now()
        chunks.removeAll()
        firstChunkOffset = 0
        bufferedFrames = 0
        published = 0
        consumed = 0
        droppedFrameCount = 0
        currentTitle = nil
        previousMode = nil
        fadeRemaining = 0
    }
}

enum PlaybackTimelineError: LocalizedError {
    case ended
    case discontinuity
    case overrun

    var errorDescription: String? {
        switch self {
        case .ended: return "The station has stopped."
        case .discontinuity:
            return "The restored audio does not match the expected output position."
        case .overrun:
            return "The listener fell behind the bounded restored-audio history."
        }
    }
}
