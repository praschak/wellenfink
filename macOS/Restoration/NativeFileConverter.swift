import Foundation

struct FileConversionState: Sendable {
    enum Phase: Sendable {
        case idle
        case running
        case succeeded
        case failed
        case cancelled
    }

    var phase: Phase = .idle
    var progress: Double = 0
    var sourceName: String?
    var output: URL?
    var writtenFrames: Int64 = 0
    var clippedSamples: Int64 = 0
    var metadataWarning: String?
    var failure: (any Error)?
}

final class NativeFileConverter: @unchecked Sendable {
    private let queue = DispatchQueue(label: "ApolloLiveRadio.fileConversion")
    private let headroom: Bool
    private let model: RestorationModel
    private let modelExecutor: ModelExecutor
    private let onState: (FileConversionState) -> Void
    private let lock = NSLock()
    private var state = FileConversionState()
    private var cancelled = false
    private var nextProgress = DispatchTime.now() // serial worker queue only

    init(
        modelExecutor: ModelExecutor, model: RestorationModel = ModelCatalog.apollo,
        headroom: Bool = false, onState: @escaping (FileConversionState) -> Void
    ) {
        self.headroom = headroom
        self.model = model
        self.modelExecutor = modelExecutor
        self.onState = onState
    }

    func start(source: URL, destination: URL, uniqueName: Bool = false) throws {
        lock.lock()
        guard state.phase != .running else {
            lock.unlock()
            throw NativeFileConverterError.alreadyRunning
        }
        cancelled = false
        state = FileConversionState(phase: .running, sourceName: source.lastPathComponent)
        let snapshot = state
        lock.unlock()
        onState(snapshot)
        queue.async {
            self.run(source: source, destination: uniqueName ? self.availableURL(destination) : destination)
        }
    }

    // Batch jobs are sequential. Check on the worker queue, including previous outputs.
    // The writer still validates the destination again before publishing the FLAC.
    private func availableURL(_ suggested: URL) -> URL {
        var candidate = suggested
        var suffix = 2
        while !isCancelled() && FileManager.default.fileExists(atPath: candidate.path) {
            let name = suggested.deletingPathExtension().lastPathComponent + " " + String(suffix) + ".flac"
            candidate = suggested.deletingLastPathComponent().appendingPathComponent(name)
            suffix += 1
        }
        return candidate
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    private func run(source: URL, destination: URL) {
        nextProgress = .now()
        var writer: NativeFLACFileWriter?
        do {
            if isCancelled() { throw CancellationError() }
            let reader = try NativeFileReader(url: source)
            let metadata = NativeFileReader.metadata(for: source)
            writer = try NativeFLACFileWriter(
                source: source, destination: destination, metadata: metadata, protectPeaks: headroom
            )
            lock.lock()
            state.metadataWarning = metadata.warning
            lock.unlock()
            let chunker = OfflineChunker(
                restore: { try self.restore($0) },
                sink: { try writer?.append($0) },
                shouldCancel: { self.isCancelled() }
            )
            var readFrames: Int64 = 0
            while true {
                if isCancelled() { throw CancellationError() }
                guard let samples = try reader.read() else { break }
                readFrames += Int64(samples.count / 2)
                try chunker.append(samples)
                let progress = min(0.99, Double(readFrames) / Double(max(1, reader.totalOutputFrames)))
                update(progress: headroom ? 0.9 * progress : progress, writer: writer)
            }
            if isCancelled() { throw CancellationError() }
            try chunker.finish()
            if isCancelled() { throw CancellationError() }
            try writer?.finish(shouldCancel: isCancelled, encodingProgress: { fraction in
                self.update(progress: 0.9 + 0.09 * fraction, writer: writer)
            })
            lock.lock()
            state.phase = .succeeded
            state.progress = 1
            state.output = destination
            state.writtenFrames = writer?.writtenFrames ?? 0
            state.clippedSamples = writer?.clippedSamples ?? 0
            let snapshot = state
            lock.unlock()
            onState(snapshot)
        } catch {
            writer?.cancel()
            lock.lock()
            state.phase = error is CancellationError ? .cancelled : .failed
            state.failure = error is CancellationError ? nil : error
            let snapshot = state
            lock.unlock()
            onState(snapshot)
        }
    }

    private func restore(_ input: [Float]) throws -> [Float] {
        let semaphore = DispatchSemaphore(value: 0)
        let box = ModelResultBox()
        let deadline = DispatchTime.now() + .seconds(30)
        modelExecutor.run(input, priority: .offline, model: model, deadline: deadline) { result in
            box.result = result
            semaphore.signal()
        }
        while semaphore.wait(timeout: .now() + .milliseconds(100)) != .success {
            if isCancelled() { throw CancellationError() }
            if DispatchTime.now() >= deadline { throw NativeFileConverterError.inferenceTimeout }
        }
        switch box.result {
        case .success(let result): return result.samples
        case .failure(let error): throw error
        case nil: throw NativeFileConverterError.inferenceTimeout
        }
    }

    private func isCancelled() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    private func update(progress: Double, writer: NativeFLACFileWriter?) {
        lock.lock()
        state.progress = progress
        state.writtenFrames = writer?.writtenFrames ?? 0
        state.clippedSamples = writer?.clippedSamples ?? 0
        // Keep accounting exact even when decoding many buffers in one burst.
        // Start, cancellation, failure and success bypass this UI rate limit.
        let now = DispatchTime.now()
        guard now >= nextProgress else { lock.unlock(); return }
        nextProgress = now + .milliseconds(100)
        let snapshot = state
        lock.unlock()
        onState(snapshot)
    }
}

private final class ModelResultBox: @unchecked Sendable {
    var result: Result<ModelResult, Error>?
}

enum NativeFileConverterError: LocalizedError {
    case alreadyRunning
    case inferenceTimeout

    var errorDescription: String? {
        switch self {
        case .alreadyRunning: return "A file conversion is already running."
        case .inferenceTimeout: return "The model did not finish the file window within 30 seconds."
        }
    }
}
