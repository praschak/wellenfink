import Foundation
import MLX

enum SustainedHarness {
    static func run() throws -> [String: Any] {
        let seconds = try requestedSeconds()
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let source = root.appendingPathComponent("macOS/.derived/sustained-fixture.mp3")
        let compressed = try Data(contentsOf: source)
        guard !compressed.isEmpty else { throw TimelineHarnessError.failed("The sustained fixture is empty") }
        PacedFixtureState.shared.configure(data: compressed)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PacedFixtureURLProtocol.self]
        let monitor = SustainedSnapshotMonitor()
        let spec = CommandLine.arguments.contains("--mpascnet") ? ModelCatalog.mpascnet : ModelCatalog.apollo
        let url = root.appendingPathComponent("macOS/Restoration/\(spec.id).safetensors")
        let executor = ModelExecutor(factory: {
            try spec.makeEngine(ModelArchive.load(from: url, expectedSourceSHA256: spec.sourceDigest,
                                                   expectedArchiveSHA256: spec.archiveDigest))
        })
        let session = NativeRadioSession(
            modelExecutor: executor, model: spec, urlSessionConfiguration: configuration, onState: monitor.record
        )
        let started = Date()
        try session.start(url: URL(string: "http://fixture.invalid/live.mp3")!)
        session.setVolume(0)
        defer { session.stop() }

        var firstRestored: Double?
        var firstPlayed: Double?
        var lastRestored: Int64 = 0
        var lastPlayed: Int64 = -1
        var lastProgress = Date()
        var inferenceTimes: [Double] = []
        var memorySamples: [UInt64] = []
        var lastMemorySample = Date.distantPast
        while Date().timeIntervalSince(started) < Double(seconds) {
            let snapshot = monitor.snapshot
            let elapsed = Date().timeIntervalSince(started)
            guard snapshot.phase != .failed, snapshot.error == nil else {
                throw TimelineHarnessError.failed("Sustained session failed: \(snapshot)")
            }
            guard snapshot.bypassedFrames == 0, snapshot.renderUnderruns == 0,
                  snapshot.sourceDroppedFrames == 0, snapshot.playbackDroppedFrames == 0,
                  snapshot.reconnections == 0 else {
                throw TimelineHarnessError.failed("Sustained session lost continuity: \(snapshot)")
            }
            if snapshot.restoredFrames > lastRestored {
                if firstRestored == nil { firstRestored = elapsed }
                if let value = snapshot.inferenceSeconds { inferenceTimes.append(value) }
                lastRestored = snapshot.restoredFrames
            }
            if snapshot.playedFrames > 0 && firstPlayed == nil { firstPlayed = elapsed }
            if snapshot.playedFrames != lastPlayed {
                lastPlayed = snapshot.playedFrames
                lastProgress = Date()
            }
            guard Date().timeIntervalSince(lastProgress) < 15 else {
                throw TimelineHarnessError.failed("Playback made no progress for 15 seconds")
            }
            if Date().timeIntervalSince(lastMemorySample) >= 1 {
                memorySamples.append(try physicalMemory().current)
                lastMemorySample = Date()
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        let snapshot = monitor.snapshot
        let minimumFrames = Int64(max(0, seconds - 12)) * 44_100
        guard let firstRestored, let firstPlayed,
              snapshot.restoredFrames >= minimumFrames, snapshot.playedFrames >= minimumFrames else {
            throw TimelineHarnessError.failed("Sustained session did not advance far enough: \(snapshot)")
        }
        let memory = try physicalMemory()
        let warm = inferenceTimes.count > 1 ? Array(inferenceTimes.dropFirst()) : inferenceTimes
        return [
            "model": spec.id,
            "requested_seconds": seconds,
            "restored_frames": snapshot.restoredFrames,
            "played_frames": snapshot.playedFrames,
            "bypassed_frames": snapshot.bypassedFrames,
            "render_underruns": snapshot.renderUnderruns,
            "source_dropped_frames": snapshot.sourceDroppedFrames,
            "playback_dropped_frames": snapshot.playbackDroppedFrames,
            "reconnections": snapshot.reconnections,
            "first_restored_seconds": firstRestored,
            "first_played_seconds": firstPlayed,
            "inference_count": inferenceTimes.count,
            "warm_inference_p50_seconds": percentile(warm, 0.50),
            "warm_inference_p95_seconds": percentile(warm, 0.95),
            "warm_inference_p99_seconds": percentile(warm, 0.99),
            "warm_inference_max_seconds": warm.max() ?? 0,
            "process_starting_physical_footprint_bytes": memorySamples.first ?? 0,
            "process_sampled_max_physical_footprint_bytes": memorySamples.max() ?? 0,
            "process_current_physical_footprint_bytes": memory.current,
            "process_lifetime_max_physical_footprint_bytes": memory.lifetimeMaximum,
            "mlx_active_bytes": Memory.activeMemory,
            "mlx_cache_bytes": Memory.cacheMemory,
            "mlx_peak_bytes": Memory.peakMemory,
        ]
    }

    private static func requestedSeconds() throws -> Int {
        guard let flag = CommandLine.arguments.firstIndex(of: "--seconds") else { return 120 }
        let index = flag + 1
        guard CommandLine.arguments.indices.contains(index),
              let seconds = Int(CommandLine.arguments[index]), (20...86_400).contains(seconds) else {
            throw TimelineHarnessError.failed("Use --seconds with a value from 20 to 86400")
        }
        return seconds
    }

    private static func physicalMemory() throws -> (current: UInt64, lifetimeMaximum: UInt64) {
        var current: UInt64 = 0
        var lifetimeMaximum: UInt64 = 0
        var intervalMaximum: UInt64 = 0
        let status = apollo_benchmark_physical_footprint(&current, &lifetimeMaximum, &intervalMaximum)
        guard status == 0 else {
            throw TimelineHarnessError.failed("Unable to read physical memory (status \(status))")
        }
        return (current, lifetimeMaximum)
    }

    private static func percentile(_ values: [Double], _ fraction: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let index = min(sorted.count - 1, Int(ceil(Double(sorted.count) * fraction)) - 1)
        return sorted[max(0, index)]
    }
}

final class SustainedSnapshotMonitor: @unchecked Sendable {
    private let lock = NSLock()
    private var latest = NativeRadioState()

    var snapshot: NativeRadioState {
        lock.lock()
        defer { lock.unlock() }
        return latest
    }

    func record(_ state: NativeRadioState) {
        lock.lock()
        latest = state
        lock.unlock()
    }
}
