import Foundation

enum TimelineHarness {
    static func runIdentity() throws {
        let source = SourceRing()
        let output = PlaybackTimeline()
        let metadata = MetadataTimeline()
        let monitor = SnapshotMonitor()
        let executor = ModelExecutor(factory: { IdentityWindowRestorer() })
        let coordinator = RestorationCoordinator(
            source: source, output: output, modelExecutor: executor,
            metadata: metadata, onUpdate: monitor.record
        )
        metadata.record("First", at: 0)
        metadata.record("Second", at: 220_500)
        metadata.record("Third", at: 441_000)
        try source.write(interleaved: interleavedSource(frameCount: 696_780))
        for window in 0..<3 {
            let start = LiveWindowPlan.inputStart(window: window)
            let input = try source.readWindow(start: Int64(start), frameCount: LiveWindowPlan.windowFrames)!
            for channel in 0..<2 {
                for index in 0..<LiveWindowPlan.windowFrames {
                    let actual = input[channel * LiveWindowPlan.windowFrames + index]
                    let expected = sample(at: start + index, channel: channel)
                    guard abs(actual - expected) <= 0.000001 else {
                        throw TimelineHarnessError.failed("Source window \(window) differs at \(index), channel \(channel): \(actual) != \(expected)")
                    }
                }
            }
        }
        coordinator.start()
        try monitor.wait(timeout: 10) { $0.restoredFrames >= 661_500 }
        coordinator.stop()

        var actual: [Float] = []
        var titles: [String] = []
        while let read = output.read(maximumFrames: 4410, mode: .restored) {
            actual.append(contentsOf: read.samples)
            if let title = read.title, titles.last != title { titles.append(title) }
        }
        guard actual.count == 2 * 661_500 else {
            throw TimelineHarnessError.failed("Identity output has \(actual.count / 2) frames")
        }
        var maximumError: Float = 0
        var firstError = ""
        for frame in 0..<661_500 {
            for channel in 0..<2 {
                let expected = sample(at: frame, channel: channel)
                let value = actual[frame * 2 + channel]
                let error = abs(value - expected)
                maximumError = max(maximumError, error)
                if error > 0.000001 && firstError.isEmpty {
                    firstError = "frame \(frame), channel \(channel), actual \(value), expected \(expected)"
                }
            }
        }
        guard maximumError <= 0.000001 else {
            throw TimelineHarnessError.failed("Identity output error \(maximumError): \(firstError)")
        }
        guard titles == ["First", "Second", "Third"] else {
            throw TimelineHarnessError.failed("Unexpected title sequence \(titles)")
        }
    }

    static func runDeadlineRecovery() throws {
        let source = SourceRing()
        let output = PlaybackTimeline()
        let restorer = BlockingWindowRestorer()
        let executor = ModelExecutor(factory: { restorer })
        let monitor = SnapshotMonitor()
        let coordinator = RestorationCoordinator(
            source: source, output: output, modelExecutor: executor,
            metadata: MetadataTimeline(), onUpdate: monitor.record
        )
        try source.write(interleaved: interleavedSource(frameCount: 476_280))
        coordinator.start()
        try monitor.wait(timeout: 7) { $0.bypassedFrames >= 220_500 }
        restorer.release()
        try monitor.wait(timeout: 3) { $0.restoredFrames >= 220_500 }
        coordinator.stop()
        guard restorer.callCount == 2 else {
            throw TimelineHarnessError.failed("Unexpected model call count \(restorer.callCount)")
        }

        var actual: [Float] = []
        while let read = output.read(maximumFrames: 4410, mode: .restored) {
            actual.append(contentsOf: read.samples)
        }
        guard actual.count == 2 * 441_000 else {
            throw TimelineHarnessError.failed("Deadline output has \(actual.count / 2) frames")
        }
        for frame in 0..<441_000 {
            for channel in 0..<2 {
                guard abs(actual[frame * 2 + channel] - sample(at: frame, channel: channel)) <= 0.000001 else {
                    throw TimelineHarnessError.failed("Deadline output discontinuity at frame \(frame)")
                }
            }
        }
    }

    static func runMonitoringSwitch() throws {
        let timeline = PlaybackTimeline()
        let metadata = MetadataTimeline()
        metadata.record("Before", at: 0)
        metadata.record("After", at: 256)
        var original: [Float] = []
        var restored: [Float] = []
        for channel in 0..<2 {
            for frame in 0..<512 {
                let value = Float(sin(Double(frame) * 0.03)) * 0.1 + (channel == 0 ? 0.01 : -0.01)
                original.append(value)
                restored.append(value * 0.8 + Float(sin(Double(frame) * 0.17)) * 0.01)
            }
        }
        try timeline.publish(restored: restored, original: original, start: 0, metadata: metadata)
        guard let before = timeline.read(maximumFrames: 256, mode: .original) else {
            throw TimelineHarnessError.failed("Missing original comparison audio")
        }
        for frame in 0..<256 {
            for channel in 0..<2 {
                guard before.samples[frame * 2 + channel] == original[channel * 512 + frame] else {
                    throw TimelineHarnessError.failed("Original comparison is misaligned")
                }
            }
        }
        guard let after = timeline.read(maximumFrames: 256, mode: .restored) else {
            throw TimelineHarnessError.failed("Missing restored comparison audio")
        }
        for frame in 0..<256 {
            for channel in 0..<2 {
                let source = channel * 512 + 256 + frame
                let bound = max(abs(original[source]), abs(restored[source])) + 0.000001
                guard abs(after.samples[frame * 2 + channel]) <= bound else {
                    throw TimelineHarnessError.failed("A/B ramp exceeds the aligned input levels")
                }
                if frame == 255 {
                    guard abs(after.samples[frame * 2 + channel] - restored[source]) <= 0.000001 else {
                        throw TimelineHarnessError.failed("A/B ramp did not reach restored output")
                    }
                }
            }
        }
        guard after.title == "After" else {
            throw TimelineHarnessError.failed("Metadata did not advance at the expected frame")
        }
    }

    static func runStreamDecoding() throws -> Int {
        let url = streamFixtureURL()
        let compressed = try Data(contentsOf: url)
        var stream = Data()
        for offset in stride(from: 0, to: compressed.count, by: 257) {
            stream.append(compressed.subdata(in: offset..<min(offset + 257, compressed.count)))
            if offset == 0 {
                var metadata = Data("StreamTitle='Fixture One';".utf8)
                metadata.append(Data(repeating: 0, count: (16 - metadata.count % 16) % 16))
                stream.append(UInt8(metadata.count / 16))
                stream.append(metadata)
            } else if offset + 257 < compressed.count {
                stream.append(0)
            }
        }
        let controlSplitter = ICYStreamSplitter(metadataInterval: 257)
        var controlBytes = Data()
        for offset in stride(from: 0, to: stream.count, by: 7) {
            controlBytes.append(controlSplitter.process(stream.subdata(in: offset..<min(offset + 7, stream.count))).audio)
        }
        guard controlBytes == compressed else {
            throw TimelineHarnessError.failed("Direct ICY decode differs: \(controlBytes.count) bytes")
        }
        FixtureURLProtocolState.shared.configure(data: stream, metadataInterval: "257")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FixtureURLProtocol.self]
        let connection = NativeHTTPConnection(
            url: URL(string: "http://fixture.invalid/live.mp3")!, configuration: configuration
        )
        var samples: [Float] = []
        var decoder: NativeStreamDecoder?
        var splitter: ICYStreamSplitter?
        var decodedBytes = Data()
        var titles: [String] = []
        connection.start()
        while let data = try connection.read() {
            if decoder == nil {
                guard let response = connection.response else { throw TimelineHarnessError.failed("Missing fixture response") }
                splitter = ICYStreamSplitter(metadataInterval: response.metadataInterval)
                decoder = try NativeStreamDecoder(fileTypeHint: response.fileTypeHint) { samples.append(contentsOf: $0) }
            }
            let result = splitter!.process(data)
            decodedBytes.append(result.audio)
            for event in result.events {
                switch event {
                case .audio(let audio): try decoder!.append(audio)
                case .title(let title): titles.append(title)
                }
            }
        }
        try decoder?.finish()
        decoder?.close()
        connection.close()
        guard decodedBytes == compressed else { throw TimelineHarnessError.failed("ICY audio bytes differ") }
        guard titles == ["Fixture One"] else { throw TimelineHarnessError.failed("Unexpected fixture titles \(titles)") }
        let energy = samples.reduce(0.0) { $0 + Double($1) * Double($1) }
        guard samples.count / 2 > 15_000, samples.allSatisfy(\.isFinite), energy > 1 else {
            throw TimelineHarnessError.failed("Stream decoding produced invalid PCM")
        }
        return samples.count / 2
    }

    static func runNativeSession() throws -> [String: Int64] {
        let compressed = try Data(contentsOf: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("macOS/.derived/session-fixture.mp3"))
        var stream = Data()
        for offset in stride(from: 0, to: compressed.count, by: 4096) {
            stream.append(compressed.subdata(in: offset..<min(offset + 4096, compressed.count)))
            if offset == 0 {
                var metadata = Data("StreamTitle='Native Fixture';".utf8)
                metadata.append(Data(repeating: 0, count: (16 - metadata.count % 16) % 16))
                stream.append(UInt8(metadata.count / 16))
                stream.append(metadata)
            } else if offset + 4096 < compressed.count {
                stream.append(0)
            }
        }
        FixtureURLProtocolState.shared.configure(data: stream, metadataInterval: "4096", holdOpen: true)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FixtureURLProtocol.self]
        let monitor = RadioSnapshotMonitor()
        let modelURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("macOS/Restoration/apollo.safetensors")
        let executor = ModelExecutor(factory: {
            try ApolloModel(archive: ModelArchive.load(
                from: modelURL,
                expectedSourceSHA256: "99d9af7f1ff20e63c393035513a655392818d66b4d7fc23d658175c1f15e8d76"
            ))
        })
        let session = NativeRadioSession(
            modelExecutor: executor,
            urlSessionConfiguration: configuration, onState: monitor.record
        )
        try session.start(url: URL(string: "http://fixture.invalid/live.mp3")!)
        session.setVolume(0.05)
        defer { session.stop() }
        try monitor.wait(timeout: 30) {
            $0.restoredFrames >= 441_000 && $0.playedFrames >= 22_050
        }
        let snapshot = monitor.snapshot()
        guard snapshot.error == nil, snapshot.bypassedFrames == 0,
              snapshot.renderUnderruns == 0, snapshot.title == "Native Fixture" else {
            throw TimelineHarnessError.failed("Native session state is invalid: \(snapshot)")
        }
        return [
            "restored_frames": snapshot.restoredFrames,
            "played_frames": snapshot.playedFrames,
            "render_underruns": Int64(snapshot.renderUnderruns),
        ]
    }

    static func runReconnect() throws -> Int64 {
        let compressed = try Data(contentsOf: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("macOS/.derived/session-fixture.mp3"))
        FixtureURLProtocolState.shared.configure(
            data: compressed, metadataInterval: "0", holdOpen: false, holdAfterFirst: true
        )
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FixtureURLProtocol.self]
        let monitor = RadioSnapshotMonitor()
        let session = NativeRadioSession(
            modelExecutor: ModelExecutor(factory: { IdentityWindowRestorer() }),
            urlSessionConfiguration: configuration, onState: monitor.record
        )
        try session.start(url: URL(string: "http://fixture.invalid/live.mp3")!)
        session.setVolume(0.05)
        defer { session.stop() }
        try monitor.wait(timeout: 20) {
            $0.reconnections == 1 && $0.restoredFrames >= 220_500 && $0.playedFrames >= 22_050
                && $0.phase == .restored && $0.error == nil
                && FixtureURLProtocolState.shared.requests >= 2
        }
        let snapshot = monitor.snapshot()
        guard snapshot.error == nil, snapshot.bypassedFrames == 0,
              snapshot.renderUnderruns == 0, snapshot.reconnections == 1 else {
            throw TimelineHarnessError.failed("Reconnect state is invalid: \(snapshot)")
        }
        return Int64(snapshot.reconnections)
    }

    static func runStoppedReconnect() throws {
        let compressed = try Data(contentsOf: streamFixtureURL())
        FixtureURLProtocolState.shared.configure(data: compressed, metadataInterval: "0")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FixtureURLProtocol.self]
        let monitor = RadioSnapshotMonitor()
        let session = NativeRadioSession(
            modelExecutor: ModelExecutor(factory: { IdentityWindowRestorer() }),
            urlSessionConfiguration: configuration, onState: monitor.record
        )
        try session.start(url: URL(string: "http://fixture.invalid/live.mp3")!)
        defer { session.stop() }
        try monitor.wait(timeout: 5) { $0.reconnections == 1 }
        session.stop()
        let requestCount = FixtureURLProtocolState.shared.requests
        Thread.sleep(forTimeInterval: 1.3)
        let snapshot = monitor.snapshot()
        guard snapshot.phase == .stopped, snapshot.error == nil,
              FixtureURLProtocolState.shared.requests == requestCount else {
            throw TimelineHarnessError.failed("A stopped session attempted to reconnect")
        }
    }

    private static func streamFixtureURL() -> URL {
        Bundle(for: TimelineHarnessBundleToken.self)
            .url(forResource: "stream-fixture", withExtension: "mp3")
            ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("macOS/Tests/stream-fixture.mp3")
    }

    private static func interleavedSource(frameCount: Int) -> [Float] {
        var result: [Float] = []
        result.reserveCapacity(2 * frameCount)
        for frame in 0..<frameCount {
            result.append(sample(at: frame, channel: 0))
            result.append(sample(at: frame, channel: 1))
        }
        return result
    }

    private static func sample(at frame: Int, channel: Int) -> Float {
        let value = Float(frame % 2001 - 1000) * 0.0005
        return channel == 0 ? value : -value
    }
}

private final class TimelineHarnessBundleToken {}

private final class IdentityWindowRestorer: WindowRestoring {
    func restoreWindow(_ input: [Float]) throws -> [Float] { input }
}

private final class BlockingWindowRestorer: WindowRestoring, @unchecked Sendable {
    private let condition = NSCondition()
    private var blocked = true
    private var calls = 0

    var callCount: Int {
        condition.lock()
        defer { condition.unlock() }
        return calls
    }

    func restoreWindow(_ input: [Float]) throws -> [Float] {
        condition.lock()
        calls += 1
        while blocked { condition.wait() }
        condition.unlock()
        return input
    }

    func release() {
        condition.lock()
        blocked = false
        condition.broadcast()
        condition.unlock()
    }
}

private final class SnapshotMonitor: @unchecked Sendable {
    private let condition = NSCondition()
    private var latest: RestorationSnapshot?

    func record(_ snapshot: RestorationSnapshot) {
        condition.lock()
        latest = snapshot
        condition.broadcast()
        condition.unlock()
    }

    func wait(timeout: Double, until predicate: (RestorationSnapshot) -> Bool) throws {
        let deadline = Date().addingTimeInterval(timeout)
        condition.lock()
        defer { condition.unlock() }
        while true {
            if let latest, predicate(latest) { return }
            if !condition.wait(until: deadline) {
                throw TimelineHarnessError.failed("Timed out waiting for the timeline")
            }
        }
    }
}

private final class RadioSnapshotMonitor: @unchecked Sendable {
    private let condition = NSCondition()
    private var latest = NativeRadioState()
    var traceEnabled = false

    func record(_ state: NativeRadioState) {
        condition.lock()
        latest = state
        condition.broadcast()
        condition.unlock()
        if traceEnabled {
            FileHandle.standardError.write(Data("phase=\(state.phase) restored=\(state.restoredFrames) played=\(state.playedFrames) buffered=\(state.bufferedFrames) source=\(state.sourceFormat ?? "nil") error=\(state.error ?? "nil")\n".utf8))
        }
    }

    func snapshot() -> NativeRadioState {
        condition.lock()
        defer { condition.unlock() }
        return latest
    }

    func wait(timeout: Double, until predicate: (NativeRadioState) -> Bool) throws {
        let deadline = Date().addingTimeInterval(timeout)
        condition.lock()
        defer { condition.unlock() }
        while !predicate(latest) {
            if !condition.wait(until: deadline) {
                throw TimelineHarnessError.failed("Timed out waiting for native playback: \(latest)")
            }
        }
    }
}

enum TimelineHarnessError: LocalizedError {
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .failed(let message): return message
        }
    }
}
