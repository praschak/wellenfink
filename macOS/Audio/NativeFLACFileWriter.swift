import AudioToolbox
import AVFoundation
import Foundation

final class NativeFLACFileWriter {
    let destination: URL
    private let source: URL
    private let temporary: URL
    private let handle: FileHandle
    private let encoder = FlacEncoder()
    private var floatingPointFile: FileHandle?
    private var samplePeak: Float = 0
    private var stagedSamples = 0
    private(set) var appliedGain: Float = 1
    private var pendingPCM = Data()
    private var encodedFrames: Int64 = 0
    private(set) var writtenFrames: Int64 = 0
    private(set) var clippedSamples: Int64 = 0
    private var closed = false
    private var cleaned = false

    init(source: URL, destination: URL, metadata: FLACMetadata?, protectPeaks: Bool = false) throws {
        self.source = source
        self.destination = destination
        try Self.validateDestination(source: source, destination: destination)
        // A save-panel grant covers the selected URL, not arbitrary siblings.
        // Stage on the same volume in a private sandbox-compatible directory.
        let directory = try FileManager.default.url(for: .itemReplacementDirectory,
            in: .userDomainMask, appropriateFor: destination, create: true)
        temporary = directory.appendingPathComponent("restored.flac")
        do {
            guard FileManager.default.createFile(atPath: temporary.path, contents: nil) else {
                throw NativeFileWriterError.cannotWrite
            }
            handle = try FileHandle(forWritingTo: temporary)
            if protectPeaks {
                let pcm = directory.appendingPathComponent("restored.f32")
                guard FileManager.default.createFile(atPath: pcm.path, contents: nil) else {
                    throw NativeFileWriterError.cannotWrite
                }
                floatingPointFile = try FileHandle(forUpdating: pcm)
            }
            var cookie = encoder.streamInfo()
            let blocks = encoder.metadataData(metadata)
            if !blocks.isEmpty { cookie[0] &= 0x7f }
            try handle.write(contentsOf: Data("fLaC".utf8) + cookie + blocks)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    deinit { cancel() }

    func append(_ samples: [Float]) throws {
        guard !closed else { throw NativeFileWriterError.closed }
        if let floatingPointFile {
            for sample in samples {
                guard sample.isFinite else { throw NativeFileWriterError.invalidOutput }
                samplePeak = max(samplePeak, abs(sample))
            }
            try samples.withUnsafeBufferPointer { try floatingPointFile.write(contentsOf: Data(buffer: $0)) }
            stagedSamples += samples.count
        } else {
            try encode(samples)
        }
    }

    private func encode(_ samples: [Float]) throws {
        let packet = PCM24Encoder.encode(interleaved: samples)
        guard packet.frameCount > 0 else { return }
        pendingPCM.append(packet.data)
        writtenFrames += Int64(packet.frameCount)
        clippedSamples += Int64(packet.clippedSamples)
        let fullFrames = (pendingPCM.count / 6 / 4096) * 4096
        try flush(fullFrames)
    }

    // Measure the final overlap-add signal before quantization. One linked gain preserves
    // stereo balance and dynamics, even when the largest peak is in the last window.
    private func encodeProtected(_ file: FileHandle, shouldCancel: () -> Bool,
                                 progress: (Double) -> Void) throws {
        let minusThreeDB: Float = 0.7079458
        let ceiling: Float = 0.9885531 // -0.1 dBFS sample peak, with room for rounding
        appliedGain = min(minusThreeDB, ceiling / max(samplePeak, 1))
        try file.seek(toOffset: 0)
        var remaining = stagedSamples
        while remaining > 0 {
            if shouldCancel() { throw CancellationError() }
            let count = min(remaining, 131_072)
            let byteCount = count * MemoryLayout<Float>.stride
            guard let bytes = try file.read(upToCount: byteCount), bytes.count == byteCount else {
                throw NativeFileWriterError.invalidOutput
            }
            var samples = [Float](repeating: 0, count: count)
            _ = samples.withUnsafeMutableBytes { bytes.copyBytes(to: $0) }
            for i in samples.indices { samples[i] *= appliedGain }
            try encode(samples)
            remaining -= count
            progress(1 - Double(remaining) / Double(stagedSamples))
        }
        try file.close()
        floatingPointFile = nil
        guard clippedSamples == 0 else { throw NativeFileWriterError.invalidOutput }
    }

    func finish(shouldCancel: () -> Bool = { false }, encodingProgress: (Double) -> Void = { _ in }) throws {
        guard !closed else { throw NativeFileWriterError.closed }
        if let floatingPointFile {
            try encodeProtected(floatingPointFile, shouldCancel: shouldCancel, progress: encodingProgress)
        }
        try flush(pendingPCM.count / 6)
        guard encodedFrames == writtenFrames else { throw NativeFileWriterError.invalidOutput }
        try operation("Closing the temporary output") { try handle.close() }
        closed = true
        try operation("Finalizing FLAC stream information") { try finalizeStreamInfo() }
        try validate(shouldCancel: shouldCancel)
        if shouldCancel() { throw CancellationError() }
        try Self.validateDestination(source: source, destination: destination)
        try operation("Moving the completed output into place") {
            try FileManager.default.moveItem(at: temporary, to: destination)
            cleanUp()
        }
    }

    private func operation(_ name: String, _ body: () throws -> Void) throws {
        do {
            try body()
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as NativeFileWriterError {
            throw error
        } catch {
            throw NativeFileWriterError.finalizationFailed("\(name): \(String(reflecting: error))")
        }
    }

    func cancel() {
        try? floatingPointFile?.close()
        floatingPointFile = nil
        if !closed { try? handle.close() }
        closed = true
        cleanUp()
    }

    private func cleanUp() {
        guard !cleaned else { return }
        cleaned = true
        try? FileManager.default.removeItem(at: temporary.deletingLastPathComponent())
    }

    private func flush(_ frameCount: Int) throws {
        guard frameCount > 0 else { return }
        let encoded = try encoder.encode(
            pcm: pendingPCM.prefix(frameCount * 6), frameCount: frameCount,
            sampleOffset: Int(encodedFrames), fixedBlockSize: true
        )
        try handle.write(contentsOf: encoded.packetData)
        encodedFrames += Int64(frameCount)
        pendingPCM.removeFirst(frameCount * 6)
    }

    private func finalizeStreamInfo() throws {
        guard writtenFrames >= 0, UInt64(writtenFrames) <= 0xfffffffff else {
            throw NativeFileWriterError.invalidOutput
        }
        let updater = try FileHandle(forWritingTo: temporary)
        try updater.seek(toOffset: 18)
        let packed = (UInt64(44_100) << 44) | (UInt64(1) << 41) | (UInt64(23) << 36)
            | UInt64(writtenFrames)
        var encoded = Data()
        for shift in stride(from: 56, through: 0, by: -8) {
            encoded.append(UInt8((packed >> UInt64(shift)) & 0xff))
        }
        try updater.write(contentsOf: encoded)
        try updater.close()
    }

    private func validate(shouldCancel: () -> Bool) throws {
        do {
            let reader = try NativeFileReader(url: temporary)
            guard reader.sourceSampleRate == 44_100 else { throw NativeFileWriterError.invalidOutput }
            var decoded: Int64 = 0
            while let samples = try reader.read() {
                if shouldCancel() { throw CancellationError() }
                guard samples.count % 2 == 0, samples.allSatisfy(\.isFinite) else {
                    throw NativeFileWriterError.invalidOutput
                }
                decoded += Int64(samples.count / 2)
            }
            guard decoded == writtenFrames else {
                throw NativeFileWriterError.validationFailed("Decoded \(decoded) frames, expected \(writtenFrames)")
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as NativeFileWriterError {
            throw error
        } catch {
            throw NativeFileWriterError.validationFailed(String(reflecting: error))
        }
    }

    private static func validateDestination(source: URL, destination: URL) throws {
        if source.standardizedFileURL.path == destination.standardizedFileURL.path {
            throw NativeFileWriterError.sameFile
        }
        if FileManager.default.fileExists(atPath: destination.path) {
            throw NativeFileWriterError.destinationExists
        }
    }
}

enum NativeFileWriterError: LocalizedError {
    case sameFile
    case destinationExists
    case cannotWrite
    case invalidOutput
    case validationFailed(String)
    case finalizationFailed(String)
    case closed

    var errorDescription: String? {
        switch self {
        case .sameFile: return "Input and output must be different files."
        case .destinationExists: return "The destination already exists. Choose a new filename."
        case .cannotWrite: return "The temporary output file could not be created."
        case .invalidOutput: return "The completed FLAC file did not pass native decoding validation."
        case .validationFailed(let message): return "The completed FLAC file is invalid: \(message)"
        case .finalizationFailed(let message): return "The FLAC file could not be finalized: \(message)"
        case .closed: return "The output file is already closed."
        }
    }
}
