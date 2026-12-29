import Foundation

struct LiveWindowPlan {
    static let chunkFrames = 229_320
    static let paddingFrames = 26_460
    static let overlapFrames = 8_820
    static let windowFrames = 282_240
    static let hopFrames = 220_500

    static func inputStart(window: Int) -> Int {
        precondition(window >= 0)
        return window == 0 ? 0 : window * hopFrames - paddingFrames
    }
}

final class LiveOverlap {
    private let channels: Int
    private var pendingTail: [Float]?

    init(channels: Int) {
        precondition(channels > 0)
        self.channels = channels
    }

    func join(_ restored: [Float]) throws -> [Float] {
        guard restored.count == channels * LiveWindowPlan.windowFrames else {
            throw LiveOverlapError.invalidFrameCount
        }
        let first = pendingTail == nil
        let validStart = first ? 0 : LiveWindowPlan.paddingFrames
        var valid: [Float] = []
        valid.reserveCapacity(channels * LiveWindowPlan.chunkFrames)
        for channel in 0..<channels {
            let start = channel * LiveWindowPlan.windowFrames + validStart
            valid.append(contentsOf: restored[start..<(start + LiveWindowPlan.chunkFrames)])
        }

        var ready: [Float] = []
        ready.reserveCapacity(channels * LiveWindowPlan.hopFrames)
        if let pendingTail {
            for channel in 0..<channels {
                let validOffset = channel * LiveWindowPlan.chunkFrames
                let pendingOffset = channel * LiveWindowPlan.overlapFrames
                for index in 0..<LiveWindowPlan.overlapFrames {
                    let fade = Float(index) / Float(LiveWindowPlan.overlapFrames - 1)
                    ready.append(
                        pendingTail[pendingOffset + index] * (1 - fade)
                        + valid[validOffset + index] * fade
                    )
                }
                let middleStart = validOffset + LiveWindowPlan.overlapFrames
                let middleEnd = validOffset + LiveWindowPlan.chunkFrames - LiveWindowPlan.overlapFrames
                ready.append(contentsOf: valid[middleStart..<middleEnd])
            }
        } else {
            for channel in 0..<channels {
                let start = channel * LiveWindowPlan.chunkFrames
                ready.append(contentsOf: valid[start..<(start + LiveWindowPlan.hopFrames)])
            }
        }

        var nextTail: [Float] = []
        nextTail.reserveCapacity(channels * LiveWindowPlan.overlapFrames)
        for channel in 0..<channels {
            let start = channel * LiveWindowPlan.chunkFrames
                + LiveWindowPlan.chunkFrames - LiveWindowPlan.overlapFrames
            nextTail.append(contentsOf: valid[start..<(start + LiveWindowPlan.overlapFrames)])
        }
        pendingTail = nextTail
        return ready
    }

    func flush() -> [Float] {
        defer { pendingTail = nil }
        return pendingTail ?? []
    }
}

enum LiveOverlapError: LocalizedError {
    case invalidFrameCount

    var errorDescription: String? {
        "Expected one complete channel-planar Apollo live window."
    }
}
