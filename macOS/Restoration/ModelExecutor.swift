import Foundation
import MLX

enum ModelPriority { case live, offline }

struct ModelResult: Sendable {
    let samples: [Float]
    let seconds: Double
}

enum ModelExecutionError: LocalizedError {
    case invalidInput, invalidOutput, overloaded
    var errorDescription: String? {
        switch self {
        case .invalidInput: "The source contains invalid stereo samples."
        case .invalidOutput: "The restoration model returned invalid audio."
        case .overloaded: "The audio processor is busy. Please try again."
        }
    }
}

/// Admission must stay responsive while Metal is busy. The lock protects only
/// the waiting lists. All model lifetimes and GPU calls belong to the worker.
final class ModelExecutor: @unchecked Sendable {
    private struct Request: Sendable {
        let model: RestorationModel
        let input: [Float]
        let deadline: DispatchTime
        let completion: @Sendable (Result<ModelResult, Error>) -> Void
    }

    private let worker = DispatchQueue(label: "ApolloLiveRadio.model", qos: .userInitiated)
    private let lock = NSLock()
    private var live: [Request] = []
    private var offline: [Request] = []
    private var busy = false
    private let loader: (RestorationModel) throws -> any WindowRestoring
    private var resident: (id: String, engine: any WindowRestoring)?
    private var releaseWork: DispatchWorkItem?

    init(loader: @escaping (RestorationModel) throws -> any WindowRestoring = { try $0.load() }) {
        self.loader = loader
    }

    convenience init(factory: @escaping () throws -> any WindowRestoring) {
        self.init(loader: { _ in try factory() })
    }

    func run(
        _ input: [Float], priority: ModelPriority = .live,
        model: RestorationModel = ModelCatalog.apollo, deadline: DispatchTime = .distantFuture,
        completion: @escaping @Sendable (Result<ModelResult, Error>) -> Void
    ) {
        let request = Request(model: model, input: input, deadline: deadline, completion: completion)
        lock.lock()
        guard (priority == .live ? live.count : offline.count) < 4 else {
            lock.unlock()
            completion(.failure(ModelExecutionError.overloaded))
            return
        }
        if priority == .live { live.append(request) } else { offline.append(request) }
        let start = !busy
        busy = true
        lock.unlock()
        if start { worker.async { self.drain() } }
    }

    private func next() -> Request? {
        lock.lock()
        defer { lock.unlock() }
        if !live.isEmpty { return live.removeFirst() }
        if !offline.isEmpty { return offline.removeFirst() }
        busy = false
        return nil
    }

    func evict(_ id: String) {
        worker.async {
            guard self.resident?.id == id else { return }
            self.resident = nil
            Memory.clearCache()
        }
    }

    private func drain() {
        releaseWork?.cancel()
        while let request = next() {
            let result = Result { try autoreleasepool { try perform(request) } }
            request.completion(result)
        }
        let release = DispatchWorkItem { [weak self] in
            self?.resident = nil
            Memory.clearCache()
        }
        releaseWork = release
        worker.asyncAfter(deadline: .now() + 30, execute: release)
    }

    private func perform(_ request: Request) throws -> ModelResult {
        let start = DispatchTime.now()
        guard start < request.deadline else { throw CancellationError() }
        let input = request.input
        guard !input.isEmpty, input.count.isMultiple(of: 2), input.allSatisfy(\.isFinite) else {
            throw ModelExecutionError.invalidInput
        }
        if resident?.id != request.model.id {
            resident = nil
            Memory.clearCache()
            resident = (request.model.id, try loader(request.model))
        }
        guard let engine = resident?.engine else { throw ModelExecutionError.invalidOutput }
        let samples = try engine.restoreWindow(input)
        guard samples.count == input.count, samples.allSatisfy(\.isFinite) else {
            throw ModelExecutionError.invalidOutput
        }
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e9
        return ModelResult(samples: samples, seconds: elapsed)
    }
}
