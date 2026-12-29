import Foundation

struct RestorationSnapshot {
    enum Status {
        case restoring
        case usingOriginal
        case stopped
        case failed
    }

    let status: Status
    let restoredFrames: Int64
    let bypassedFrames: Int64
    let inferenceSeconds: Double?
    let error: String?
}

final class RestorationCoordinator: @unchecked Sendable {
    private final class PendingWindow {
        let input: [Float]
        let index: Int
        let deadline: DispatchTime
        var failure: Error?

        init(input: [Float], index: Int, deadline: DispatchTime) {
            self.input = input
            self.index = index
            self.deadline = deadline
        }
    }

    private let source: SourceRing
    private let output: PlaybackTimeline
    private let modelExecutor: ModelExecutor
    private let metadata: MetadataTimeline
    private let onUpdate: (RestorationSnapshot) -> Void
    private let timelineQueue = DispatchQueue(label: "ApolloLiveRadio.timeline")
    private let model: RestorationModel
    private let timeout: DispatchTimeInterval
    private var timer: DispatchSourceTimer?
    private var pending: PendingWindow?
    private var workerBusy = false
    private var active = false
    private var windowIndex = 0
    private var outputFrame: Int64 = 0
    private var restoredFrames: Int64 = 0
    private var bypassedFrames: Int64 = 0
    private var lastInferenceSeconds: Double?
    private let restoredOverlap = LiveOverlap(channels: 2)
    private let originalOverlap = LiveOverlap(channels: 2)

    init(
        source: SourceRing, output: PlaybackTimeline,
        modelExecutor: ModelExecutor,
        metadata: MetadataTimeline,
        model: RestorationModel = ModelCatalog.apollo,
        timeout: DispatchTimeInterval = .milliseconds(4500),
        onUpdate: @escaping (RestorationSnapshot) -> Void
    ) {
        self.model = model
        self.timeout = timeout
        self.source = source
        self.output = output
        self.modelExecutor = modelExecutor
        self.metadata = metadata
        self.onUpdate = onUpdate
    }

    func start() {
        timelineQueue.async { [weak self] in
            guard let self, !self.active else { return }
            let timer = DispatchSource.makeTimerSource(queue: self.timelineQueue)
            timer.setEventHandler { [weak self] in self?.tick() }
            self.timer = timer
            timer.resume()
            self.active = true
            self.tick()
        }
    }

    func stop() {
        timelineQueue.async {
            self.timer?.cancel()
            self.timer = nil
            self.active = false
            self.pending = nil
            self.onUpdate(RestorationSnapshot(
                status: .stopped,
                restoredFrames: self.restoredFrames,
                bypassedFrames: self.bypassedFrames,
                inferenceSeconds: self.lastInferenceSeconds,
                error: nil
            ))
        }
    }

    private func tick() {
        guard active else { return }
        if pending == nil {
            do {
                let start = Int64(LiveWindowPlan.inputStart(window: windowIndex))
                guard let input = try source.readWindow(start: start, frameCount: LiveWindowPlan.windowFrames) else {
                    timer?.schedule(deadline: .now() + .milliseconds(50), leeway: .milliseconds(5))
                    return
                }
                let deadline = DispatchTime.now() + timeout
                if windowIndex == 0 { output.setLocalStart(deadline + .milliseconds(100)) }
                pending = PendingWindow(input: input, index: windowIndex, deadline: deadline)
            } catch {
                active = false
                onUpdate(snapshot(status: .failed, error: error))
                return
            }
        }
        guard let pending else { return }
        if DispatchTime.now() >= pending.deadline {
            advance(pending, result: nil)
            return
        }
        // An overdue worker cannot prevent the next original window going out.
        timer?.schedule(deadline: pending.deadline)
        guard !workerBusy else { return }
        workerBusy = true
        let index = pending.index
        modelExecutor.run(pending.input, model: model, deadline: pending.deadline) { [weak self] result in
            guard let self else { return }
            self.timelineQueue.async {
                self.workerBusy = false
                guard self.active else { return }
                guard let window = self.pending, window.index == index,
                      DispatchTime.now() < window.deadline else {
                    self.tick()
                    return
                }
                switch result {
                case .success(let value):
                    self.lastInferenceSeconds = value.seconds
                    self.advance(window, result: value.samples)
                case .failure(let error):
                    window.failure = error
                    self.advance(window, result: nil)
                }
            }
        }
    }

    private func advance(_ pending: PendingWindow, result: [Float]?) {
        do {
            let bypassed = result == nil
            let restored = result ?? pending.input
            let restoredOutput = try restoredOverlap.join(restored)
            let originalOutput = try originalOverlap.join(pending.input)
            try output.publish(
                restored: restoredOutput, original: originalOutput,
                start: outputFrame, metadata: metadata
            )
            outputFrame += Int64(restoredOutput.count / 2)
            if bypassed {
                bypassedFrames += Int64(restoredOutput.count / 2)
            } else {
                restoredFrames += Int64(restoredOutput.count / 2)
            }
            self.pending = nil
            windowIndex += 1
            source.discard(before: Int64(LiveWindowPlan.inputStart(window: windowIndex)))
            timer?.schedule(deadline: .now())
            onUpdate(snapshot(status: bypassed ? .usingOriginal : .restoring, error: pending.failure))
        } catch {
            active = false
            onUpdate(snapshot(status: .failed, error: error))
        }
    }

    private func snapshot(status: RestorationSnapshot.Status, error: Error?) -> RestorationSnapshot {
        RestorationSnapshot(
            status: status,
            restoredFrames: restoredFrames,
            bypassedFrames: bypassedFrames,
            inferenceSeconds: lastInferenceSeconds,
            error: error?.localizedDescription
        )
    }
}
