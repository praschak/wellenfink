import AudioToolbox
import AVFoundation
import Foundation

enum FileConversionHarness {
    static func runIdentity() throws -> [String: Int64] {
        var result: [String: Int64] = [:]
        for count in [1, 441, 264_600, 264_601, 308_700, 309_141] {
            let directory = derivedDirectory()
            let source = directory.appendingPathComponent("identity-input-\(count).wav")
            let destination = directory.appendingPathComponent("identity-restored-\(count).flac")
            try createWAV(url: source, frameCount: count)
            let snapshot = try convertIdentity(source: source, destination: destination)
            guard snapshot.writtenFrames == Int64(count) else {
                throw TimelineHarnessError.failed("Identity file length mismatch: \(snapshot)")
            }
            let original = try readAll(source)
            let restored = try readAll(destination)
            guard original.count == restored.count else {
                throw TimelineHarnessError.failed("Identity file decoded length mismatch at \(count)")
            }
            var maximumError: Float = 0
            for (actual, expected) in zip(restored, original) {
                maximumError = max(maximumError, abs(actual - expected))
            }
            guard maximumError <= 0.000001 else {
                throw TimelineHarnessError.failed("Identity file PCM error \(maximumError) at \(count)")
            }
            result["identity_\(count)_frames"] = snapshot.writtenFrames
            if count == 308_700 { result["identity_frames"] = snapshot.writtenFrames }
        }
        let resampledSource = derivedDirectory().appendingPathComponent("identity-48k.wav")
        let resampledDestination = derivedDirectory().appendingPathComponent("identity-48k.flac")
        try createWAV(url: resampledSource, frameCount: 48_000, sampleRate: 48_000)
        let resampled = try convertIdentity(source: resampledSource, destination: resampledDestination)
        let expectedResampled = Int64((48_000.0 * 44_100 / 48_000).rounded())
        guard abs(resampled.writtenFrames - expectedResampled) <= 2 else {
            throw TimelineHarnessError.failed("48 kHz resampling length mismatch: \(resampled)")
        }
        result["resampled_frames"] = resampled.writtenFrames
        result["resampled_expected_frames"] = expectedResampled
        result["resampled_tolerance_frames"] = 2
        result["cancelled_frames"] = try runCancellation()
        return result
    }

    static func runRealModel() throws -> [String: Int64] {
        let directory = derivedDirectory()
        let short = directory.appendingPathComponent("real-short.wav")
        let boundary = directory.appendingPathComponent("real-boundary.wav")
        try createWAV(url: short, frameCount: 44_100)
        try createWAV(url: boundary, frameCount: 308_700)
        let longer = directory.appendingPathComponent("real-extended.wav")
        try createWAV(url: longer, frameCount: 529_200)
        let cases = [
            ("real", longer),
            ("real_short", short),
            ("real_overlap", boundary),
        ]
        let spec = CommandLine.arguments.contains("--mpascnet") ? ModelCatalog.mpascnet : ModelCatalog.apollo
        let modelURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("macOS/Restoration/\(spec.id).safetensors")
        let executor = ModelExecutor(factory: {
            try spec.makeEngine(ModelArchive.load(from: modelURL, expectedSourceSHA256: spec.sourceDigest,
                                                   expectedArchiveSHA256: spec.archiveDigest))
        })
        var result: [String: Int64] = [:]
        for (name, source) in cases {
            let destination = directory.appendingPathComponent("\(name)-restored.flac")
            try? FileManager.default.removeItem(at: destination)
            let monitor = ConversionSnapshotMonitor()
            let converter = NativeFileConverter(modelExecutor: executor, model: spec, onState: monitor.record)
            let expected = try readAll(source).count / 2
            try converter.start(source: source, destination: destination)
            try monitor.wait(timeout: 90)
            let snapshot = monitor.snapshot
            guard snapshot.phase == .succeeded, snapshot.writtenFrames == Int64(expected) else {
                throw TimelineHarnessError.failed("Real file conversion failed for \(name): \(snapshot)")
            }
            result["\(name)_frames"] = snapshot.writtenFrames
            result["\(name)_clipped_samples"] = snapshot.clippedSamples
            if name == "real" { result["expected_frames"] = Int64(expected) }
        }
        return result
    }

    static func runMetadata(source: URL) throws -> [String: Int64] {
        let expected = NativeFileReader.metadata(for: source)
        guard expected.title == "Native Title", expected.artist == "Native Artist",
              expected.album == "Native Album", expected.track == "7",
              let artwork = expected.artwork, !artwork.isEmpty else {
            throw TimelineHarnessError.failed("Input metadata was not read correctly: \(expected)")
        }
        let destination = derivedDirectory().appendingPathComponent("metadata-restored.flac")
        let snapshot = try convertIdentity(source: source, destination: destination)
        let actual = NativeFileReader.metadata(for: destination)
        guard actual.title == expected.title, actual.artist == expected.artist,
              actual.album == expected.album, actual.track == expected.track,
              actual.artwork == artwork, actual.artworkMIME == expected.artworkMIME else {
            throw TimelineHarnessError.failed("Output metadata was not preserved: \(actual)")
        }
        return [
            "metadata_frames": snapshot.writtenFrames,
            "metadata_artwork_bytes": Int64(artwork.count),
        ]
    }

    private static func convertIdentity(source: URL, destination: URL) throws -> FileConversionState {
        try? FileManager.default.removeItem(at: destination)
        let monitor = ConversionSnapshotMonitor()
        let converter = NativeFileConverter(
            modelExecutor: ModelExecutor(factory: { IdentityFileRestorer() }), onState: monitor.record
        )
        try converter.start(source: source, destination: destination)
        try monitor.wait(timeout: 30)
        guard monitor.snapshot.phase == .succeeded else {
            throw TimelineHarnessError.failed("Identity file conversion failed: \(monitor.snapshot)")
        }
        return monitor.snapshot
    }

    private static func runCancellation() throws -> Int64 {
        let directory = derivedDirectory()
        let source = directory.appendingPathComponent("cancel-input.wav")
        let destination = directory.appendingPathComponent("cancel-output.flac")
        try createWAV(url: source, frameCount: 308_700)
        try? FileManager.default.removeItem(at: destination)
        for name in try FileManager.default.contentsOfDirectory(atPath: directory.path)
        where name.hasPrefix("cancel-output.apollo-") {
            try FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
        let monitor = ConversionSnapshotMonitor()
        let restorer = ControlledFileRestorer()
        let converter = NativeFileConverter(
            modelExecutor: ModelExecutor(factory: { restorer }), onState: monitor.record
        )
        defer { restorer.release() }
        try converter.start(source: source, destination: destination)
        guard restorer.waitForBlock(timeout: 30) else {
            throw TimelineHarnessError.failed("The second file window did not start")
        }
        converter.cancel()
        restorer.release()
        try monitor.wait(timeout: 30)
        let snapshot = monitor.snapshot
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasPrefix("cancel-output.apollo-") }
        guard snapshot.phase == .cancelled,
              !FileManager.default.fileExists(atPath: destination.path), leftovers.isEmpty else {
            throw TimelineHarnessError.failed("Cancellation failed: \(snapshot), leftovers: \(leftovers)")
        }
        return snapshot.writtenFrames
    }

    static func runBundledModel() throws -> [String: Int64] {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        guard let bundle = Bundle(url: root.appendingPathComponent(
            "macOS/.derived/Build/Products/Release/ApolloLiveRadio.app"
        )) else {
            throw TimelineHarnessError.failed("The Release app bundle could not be opened")
        }
        let source = derivedDirectory().appendingPathComponent("bundled-model-input.wav")
        try createWAV(url: source, frameCount: 44_100)
        let input = try readAll(source)
        var result: [String: Int64] = [:]
        for spec in ModelCatalog.all {
            let engine = try spec.downloadURL == nil ? spec.load(in: bundle) :
                spec.makeEngine(spec.verifiedArchive(at: root.appendingPathComponent("macOS/Restoration/" + spec.id + ".safetensors")))
            let output = try engine.restoreWindow(input)
            guard output.count == input.count, output.allSatisfy(\.isFinite), output != input else {
                throw TimelineHarnessError.failed("Invalid bundled model output for \(spec.name)")
            }
            result[spec.id + "_frames"] = Int64(output.count / 2)
        }
        return result
    }

    static func writeMetadataProbe() throws {
        let metadata = FLACMetadata(title: "Native Title", artist: "Native Artist", album: "Native Album", track: "7")
        let encoded = try FlacEncoder().encode(pcm: Data(count: 6), frameCount: 1)
        try encoded.fileData(metadata: metadata).write(to: derivedDirectory().appendingPathComponent("metadata.flac"))
    }

    private static func derivedDirectory() -> URL {
        URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("macOS/.derived")
    }

    private static func createWAV(url: URL, frameCount: Int, sampleRate: Int = 44_100) throws {
        var data = Data("RIFF".utf8)
        data.appendLE32(UInt32(36 + frameCount * 4))
        data.append(Data("WAVEfmt ".utf8))
        data.appendLE32(16)
        data.appendLE16(1)
        data.appendLE16(2)
        data.appendLE32(sampleRate)
        data.appendLE32(sampleRate * 4)
        data.appendLE16(4)
        data.appendLE16(16)
        data.append(Data("data".utf8))
        data.appendLE32(UInt32(frameCount * 4))
        for frame in 0..<frameCount {
            data.appendLE16(Int16((sin(Double(frame) * 0.017) * 8000).rounded()))
            data.appendLE16(Int16((sin(Double(frame) * 0.023) * 8000).rounded()))
        }
        try data.write(to: url)
    }

    private static func readAll(_ url: URL) throws -> [Float] {
        let reader = try NativeFileReader(url: url)
        var samples: [Float] = []
        while let chunk = try reader.read() { samples.append(contentsOf: chunk) }
        return samples
    }
}

private final class IdentityFileRestorer: WindowRestoring {
    func restoreWindow(_ input: [Float]) throws -> [Float] { input }
}

private final class ControlledFileRestorer: WindowRestoring {
    private let condition = NSCondition()
    private var calls = 0
    private var blocked = false
    private var released = false

    func restoreWindow(_ input: [Float]) throws -> [Float] {
        condition.lock()
        calls += 1
        if calls >= 2 {
            blocked = true
            condition.broadcast()
            while !released { condition.wait() }
        }
        condition.unlock()
        return input
    }

    func waitForBlock(timeout: Double) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        condition.lock()
        defer { condition.unlock() }
        while !blocked && !released {
            if !condition.wait(until: deadline) { return false }
        }
        return blocked
    }

    func release() {
        condition.lock()
        released = true
        condition.broadcast()
        condition.unlock()
    }
}

private final class ConversionSnapshotMonitor: @unchecked Sendable {
    private let condition = NSCondition()
    private var latest = FileConversionState()

    var snapshot: FileConversionState {
        condition.lock()
        defer { condition.unlock() }
        return latest
    }

    func record(_ state: FileConversionState) {
        condition.lock()
        latest = state
        condition.broadcast()
        condition.unlock()
    }

    func wait(timeout: Double) throws {
        let deadline = Date().addingTimeInterval(timeout)
        condition.lock()
        defer { condition.unlock() }
        while latest.phase == .running || latest.phase == .idle {
            if !condition.wait(until: deadline) {
                throw TimelineHarnessError.failed("File conversion timed out: \(latest)")
            }
        }
    }

}


private extension Data {
    mutating func appendLE16<T: BinaryInteger>(_ value: T) {
        append(UInt8(value & 0xff))
        append(UInt8((value >> 8) & 0xff))
    }

    mutating func appendLE32<T: BinaryInteger>(_ value: T) {
        for shift in stride(from: 0, through: 24, by: 8) {
            append(UInt8((value >> shift) & 0xff))
        }
    }
}
