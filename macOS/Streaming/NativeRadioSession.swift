import Foundation

struct NativeRadioState: Sendable {
    enum Phase: Sendable {
        case stopped
        case connecting
        case buffering
        case restored
        case original
        case reconnecting
        case sharingOnly
        case failed
    }

    var phase: Phase = .stopped
    var title: String?
    var sourceFormat: String?
    var sourceDescription: String?
    var restoredFrames: Int64 = 0
    var bypassedFrames: Int64 = 0
    var inferenceSeconds: Double?
    var reconnections = 0
    var bufferedFrames: Int64 = 0
    var sourceDroppedFrames: Int64 = 0
    var playbackDroppedFrames: Int64 = 0
    var renderUnderruns = 0
    var playedFrames: Int64 = 0
    var localMonitoring = false
    var error: String?
    var captureIssue: CaptureIssue?
}

/// Preserve actionable codes without storing localized descriptions or failing URLs.
enum CaptureIssue: Sendable {
    case http(Int), network(Int), decoder(Int), invalidResponse, streamEnded, other

    init(_ error: Error) {
        switch error {
        case NativeHTTPError.badStatus(let status): self = .http(status)
        case is NativeHTTPError, NativeRadioError.missingResponse: self = .invalidResponse
        case NativeRadioError.streamEnded: self = .streamEnded
        case let failure as URLError: self = .network(failure.errorCode)
        case let failure as StreamDecoderError:
            switch failure {
            case .openFailed(let code), .formatUnavailable(let code), .converterFailed(let code), .parseFailed(let code):
                self = .decoder(Int(code))
            case .invalidPacket, .closed: self = .decoder(0)
            }
        default: self = .other
        }
    }
}

final class NativeRadioSession: @unchecked Sendable {
    private let onState: (NativeRadioState) -> Void
    private let model: RestorationModel
    private let lifecycle = NSRecursiveLock()
    private let modelExecutor: ModelExecutor
    private let urlSessionConfiguration: URLSessionConfiguration
    private let captureQueue = DispatchQueue(label: "ApolloLiveRadio.capture")
    private let stateLock = NSLock()
    private var identifier: UInt64 = 0
    private var state = NativeRadioState()
    private var connection: NativeHTTPConnection?
    private var coordinator: RestorationCoordinator?
    private var player: NativePlayer?
    private var sourceRing: SourceRing?
    private var playbackTimeline: PlaybackTimeline?
    private var currentURL: URL?
    private var attempt = 0
    private var monitoringMode: MonitoringMode = .restored
    private var localVolume: Float = 0.75

    init(
        modelExecutor: ModelExecutor = ModelExecutor(),
        model: RestorationModel = ModelCatalog.apollo,
        urlSessionConfiguration: URLSessionConfiguration = .ephemeral,
        onState: @escaping (NativeRadioState) -> Void
    ) {
        self.model = model
        self.modelExecutor = modelExecutor
        self.urlSessionConfiguration = urlSessionConfiguration
        self.onState = onState
    }

    func start(url: URL, localMonitoring: Bool = true) throws {
        try open(url: url, attempt: 0, localMonitoring: localMonitoring)
    }

    func stop() {
        lifecycle.lock()
        defer { lifecycle.unlock() }
        let resources: (NativeHTTPConnection?, PlaybackTimeline?, RestorationCoordinator?, NativePlayer?)
        stateLock.lock()
        identifier &+= 1
        resources = (connection, playbackTimeline, coordinator, player)
        connection = nil
        coordinator = nil
        player = nil
        sourceRing = nil
        playbackTimeline = nil
        currentURL = nil
        state = NativeRadioState()
        stateLock.unlock()
        resources.0?.close()
        resources.1?.finish()
        resources.2?.stop()
        resources.3?.stop()
        publishState()
    }

    func sharingTimeline() -> PlaybackTimeline? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return playbackTimeline
    }

    func stopLocalMonitoring() {
        lifecycle.lock()
        defer { lifecycle.unlock() }
        stateLock.lock()
        guard let player, state.localMonitoring else {
            stateLock.unlock()
            return
        }
        self.player = nil
        playbackTimeline?.setLocalMonitoring(false)
        state.localMonitoring = false
        state.phase = .sharingOnly
        stateLock.unlock()
        player.stop()
        publishState()
    }

    func startLocalMonitoring() throws {
        lifecycle.lock()
        defer { lifecycle.unlock() }
        stateLock.lock()
        guard let timeline = playbackTimeline else {
            stateLock.unlock()
            throw NativeRadioError.missingResponse
        }
        guard player == nil else { stateLock.unlock(); return }
        let current = identifier
        stateLock.unlock()
        let player = makePlayer(timeline: timeline, current: current)
        timeline.setLocalMonitoring(true)
        do { try player.start() } catch {
            timeline.setLocalMonitoring(false)
            throw error
        }
        stateLock.lock()
        self.player = player
        state.localMonitoring = true
        state.phase = state.restoredFrames > 0 ? .restored : .buffering
        stateLock.unlock()
        publishState()
    }

    func refreshDiagnostics() {
        publishState()
    }

    func setMonitoringMode(_ mode: MonitoringMode) {
        stateLock.lock()
        monitoringMode = mode
        let player = player
        stateLock.unlock()
        player?.setMode(mode)
    }

    func setVolume(_ volume: Float) {
        let volume = max(0, min(1, volume))
        stateLock.lock()
        localVolume = volume
        let player = player
        stateLock.unlock()
        player?.setVolume(volume)
    }

    private func makePlayer(timeline: PlaybackTimeline, current: UInt64) -> NativePlayer {
        let player = NativePlayer(timeline: timeline)
        player.setPlaybackHandler { [weak self] in self?.handle($0, current: current) }
        stateLock.lock()
        let mode = monitoringMode
        let volume = localVolume
        stateLock.unlock()
        player.setMode(mode)
        player.setVolume(volume)
        return player
    }

    private func open(url: URL, attempt: Int, localMonitoring: Bool? = nil) throws {
        lifecycle.lock()
        defer { lifecycle.unlock() }
        let monitor = localMonitoring ?? stateLock.withLock { state.localMonitoring }
        stop()
        stateLock.lock()
        identifier &+= 1
        let current = identifier
        self.currentURL = url
        self.attempt = attempt
        state.phase = attempt == 0 ? .connecting : .reconnecting
        state.localMonitoring = monitor
        state.reconnections = attempt
        stateLock.unlock()

        let source = SourceRing()
        let output = PlaybackTimeline()
        let metadata = MetadataTimeline()
        output.setLocalMonitoring(monitor)
        let player = monitor ? makePlayer(timeline: output, current: current) : nil
        let coordinator = RestorationCoordinator(
            source: source, output: output, modelExecutor: modelExecutor,
            metadata: metadata, model: model,
            onUpdate: { [weak self] in self?.handle($0, current: current) }
        )
        let connection = NativeHTTPConnection(url: url, configuration: urlSessionConfiguration)
        stateLock.lock()
        self.connection = connection
        self.coordinator = coordinator
        self.player = player
        self.sourceRing = source
        self.playbackTimeline = output
        stateLock.unlock()
        do {
            try player?.start()
        } catch {
            stateLock.lock()
            state.phase = .failed
            state.error = error.localizedDescription
            stateLock.unlock()
            connection.close()
            coordinator.stop()
            player?.stop()
            publishState()
            throw error
        }
        coordinator.start()
        connection.start()
        publishState()
        captureQueue.async {
            self.capture(
                connection: connection, source: source, metadata: metadata,
                url: url, attempt: attempt, current: current
            )
        }
    }

    private func capture(
        connection: NativeHTTPConnection, source: SourceRing, metadata: MetadataTimeline,
        url: URL, attempt: Int, current: UInt64
    ) {
        do {
            var splitter: ICYStreamSplitter?
            // AudioFileStream and its converter are owned by the capture queue.
            // Closing them from stop() can race a packet callback.
            var decoder: NativeStreamDecoder?
            defer { decoder?.close() }
            var contentType: String?
            var reportedRate = 0.0
            var reportedChannels = 0
            while true {
                guard isCurrent(current) else { return }
                guard let data = try connection.read() else { break }
                if splitter == nil {
                    guard let response = connection.response else { throw NativeRadioError.missingResponse }
                    contentType = response.contentType
                    splitter = ICYStreamSplitter(metadataInterval: response.metadataInterval)
                    let created = try NativeStreamDecoder(fileTypeHint: response.fileTypeHint) {
                        [weak self] samples in
                        self?.receive(samples, source: source, current: current)
                    }
                    decoder = created
                    updateState(current) {
                        $0.sourceFormat = response.contentType
                        $0.sourceDescription = response.stationDescription
                        $0.phase = .buffering
                    }
                }
                guard let decoder else { throw NativeRadioError.missingResponse }
                let result = splitter!.process(data)
                for event in result.events {
                    switch event {
                    case .audio(let audio):
                        try decoder.append(audio)
                    case .title(let title):
                        if isCurrent(current) { metadata.record(title, at: source.endFrame) }
                    }
                }
                if decoder.inputSampleRate > 0,
                   decoder.inputSampleRate != reportedRate || decoder.inputChannels != reportedChannels {
                    reportedRate = decoder.inputSampleRate
                    reportedChannels = decoder.inputChannels
                    let format = "\(reportedChannels) ch · \(Int(reportedRate)) Hz"
                    updateState(current) {
                        $0.sourceFormat = [contentType, format].compactMap { $0 }.joined(separator: " · ")
                    }
                }
            }
            if isCurrent(current) { throw NativeRadioError.streamEnded }
        } catch {
            if isCurrent(current) { reconnect(url: url, attempt: attempt, error: error, current: current) }
        }
    }

    private func receive(_ samples: [Float], source: SourceRing, current: UInt64) {
        guard isCurrent(current) else { return }
        do {
            try source.write(interleaved: samples)
        } catch {
            updateState(current) {
                $0.phase = .failed
                $0.error = error.localizedDescription
            }
        }
    }

    private func reconnect(url: URL, attempt: Int, error: Error, current: UInt64) {
        guard isCurrent(current) else { return }
        lifecycle.lock()
        defer { lifecycle.unlock() }
        guard isCurrent(current) else { return }
        guard attempt < 4 else {
            stateLock.lock()
            state.phase = .failed
            state.captureIssue = CaptureIssue(error)
            state.error = error.localizedDescription
            stateLock.unlock()
            playbackTimeline?.finish()
            connection?.close()
            coordinator?.stop()
            player?.stop()
            publishState()
            return
        }
        stateLock.lock()
        state.phase = .reconnecting
        state.captureIssue = CaptureIssue(error)
        state.error = error.localizedDescription
        state.reconnections = attempt + 1
        stateLock.unlock()
        publishState()
        let delay = min(8, 1 << attempt)
        captureQueue.asyncAfter(deadline: .now() + .seconds(delay)) {
            self.lifecycle.lock()
            defer { self.lifecycle.unlock() }
            guard self.isCurrent(current) else { return }
            try? self.open(url: url, attempt: attempt + 1)
        }
    }

    private func handle(_ snapshot: RestorationSnapshot, current: UInt64) {
        stateLock.lock()
        guard identifier == current else {
            stateLock.unlock()
            return
        }
        if snapshot.status == .stopped && state.phase == .failed {
            stateLock.unlock()
            return
        }
        if !state.localMonitoring { state.title = playbackTimeline?.latestTitle }
        state.restoredFrames = snapshot.restoredFrames
        state.bypassedFrames = snapshot.bypassedFrames
        state.inferenceSeconds = snapshot.inferenceSeconds
        switch snapshot.status {
        case .restoring: state.phase = state.localMonitoring ? .restored : .sharingOnly
        case .usingOriginal: state.phase = state.localMonitoring ? .original : .sharingOnly
        case .stopped: state.phase = .stopped
        case .failed: state.phase = .failed
        }
        state.error = snapshot.error
        stateLock.unlock()
        publishState()
    }

    private func handle(_ playback: PlaybackProgress, current: UInt64) {
        stateLock.lock()
        guard identifier == current else {
            stateLock.unlock()
            return
        }
        // Update the exact playhead for every buffer. Only publish a heartbeat
        // once per audio second unless a title, first buffer or underrun needs attention.
        let publish = state.playedFrames == 0 || state.title != playback.title ||
            state.playedFrames / 44_100 != playback.endFrame / 44_100 ||
            state.renderUnderruns != (player?.renderUnderruns ?? 0)
        state.playedFrames = playback.endFrame
        state.title = playback.title
        stateLock.unlock()
        if publish { publishState() }
    }

    private func isCurrent(_ current: UInt64) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return identifier == current
    }

    private func publishState() {
        stateLock.lock()
        state.bufferedFrames = Int64(playbackTimeline?.availableFrames ?? 0)
        state.sourceDroppedFrames = sourceRing?.droppedFrames ?? 0
        state.playbackDroppedFrames = playbackTimeline?.droppedFrames ?? 0
        state.renderUnderruns = player?.renderUnderruns ?? 0
        let snapshot = state
        stateLock.unlock()
        onState(snapshot)
    }

    private func updateState(_ current: UInt64, change: (inout NativeRadioState) -> Void) {
        stateLock.lock()
        guard identifier == current else {
            stateLock.unlock()
            return
        }
        change(&state)
        let snapshot = state
        stateLock.unlock()
        onState(snapshot)
    }
}

enum NativeRadioError: LocalizedError {
    case missingResponse
    case streamEnded

    var errorDescription: String? {
        switch self {
        case .missingResponse: return "The station did not provide a usable audio response."
        case .streamEnded: return "The radio stream ended."
        }
    }
}
