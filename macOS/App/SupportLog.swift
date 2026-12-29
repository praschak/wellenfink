import Foundation
import Observation

/// Only known event types and numeric counters cross into the support log.
/// Never pass through source headers, error descriptions, station names or identifiers.
@MainActor @Observable
final class SupportLog {
    private static let key = "supportLogging"
    private let defaults: UserDefaults?
    private let files: SupportFiles
    private let queue = DispatchQueue(label: "Wellenfink.support", qos: .utility)
    private(set) var enabled: Bool
    private(set) var hasLog: Bool
    private(set) var writeFailed = false
    @ObservationIgnored private var streams: [UUID: StreamSample] = [:]
    @ObservationIgnored private var nextStream = 0
    @ObservationIgnored private var network: NetworkSample?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var context: String?

    init(directory: URL, defaults: UserDefaults?, limit: Int = 256 * 1024) {
        self.defaults = defaults
        files = SupportFiles(directory: directory, limit: limit)
        enabled = defaults?.bool(forKey: Self.key) ?? false
        hasLog = files.exists
    }

    func setEnabled(_ value: Bool) {
        if enabled && !value { record(.disabled) }
        streams.removeAll()
        network = nil
        enabled = value
        defaults?.set(value, forKey: Self.key)
        if value { writeFailed = false }
    }

    enum Event: String {
        case disabled, quit, sleep, wake, issueMarked, libraryError, previewClosed, listenersDisconnected
        case previewOriginal, previewRestored, playbackStartFailed, networkRestart
    }

    func record(_ event: Event) {
        guard enabled else { return }
        append(event.rawValue)
    }

    func configuration(model: RestorationModel, host: SharingHost) {
        guard enabled else { return }
        let info = ProcessInfo.processInfo
        let os = info.operatingSystemVersion
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        let details = "Wellenfink \(Product.version) (\(build)) macOS=\(os.majorVersion).\(os.minorVersion).\(os.patchVersion) cores=\(info.processorCount) memoryGiB=\(info.physicalMemory >> 30) defaultModel=\(model.id) addressMode=\(host.rawValue)"
        context = details
        append(details)
    }

    private struct NetworkSample: Equatable {
        let enabled, ready, failed: Bool
        let clients, stations, dropped: Int
        let clipped: Int64
    }

    func sharing(_ state: NativeSharingState, force: Bool = false) {
        guard enabled else { return }
        let value = NetworkSample(enabled: state.enabled, ready: state.address != nil && state.port != nil,
                                  failed: state.error != nil, clients: state.listeners,
                                  stations: state.listenerCounts.count, dropped: state.droppedClients,
                                  clipped: state.clippedSamples)
        guard force || value != network else { return }
        network = value
        append("server enabled=\(value.enabled) ready=\(value.ready) error=\(value.failed) listeners=\(value.clients) stations=\(value.stations) droppedClients=\(value.dropped) clippedSamples=\(value.clipped)")
    }

    private struct StreamSample {
        let number: Int
        let time: ContinuousClock.Instant
        let lastIncident: ContinuousClock.Instant?
        let phase: NativeRadioState.Phase
        let local, error: Bool
        let retries, underruns: Int
        let sourceDrops, outputDrops, bypassed: Int64
    }

    func stream(_ id: UUID, model: RestorationModel, state: NativeRadioState, force: Bool = false) {
        guard enabled else { return }
        let previous = streams[id]
        let now = ContinuousClock.now
        var lastIncident = previous?.lastIncident
        if !force, let previous, previous.phase == state.phase, previous.local == state.localMonitoring,
           previous.retries == state.reconnections, previous.error == (state.error != nil) {
            let incident = previous.underruns != state.renderUnderruns ||
                previous.sourceDrops != state.sourceDroppedFrames ||
                previous.outputDrops != state.playbackDroppedFrames ||
                previous.bypassed != state.bypassedFrames
            // Don't write on every render callback, even in a sustained underrun.
            if incident {
                if let lastIncident, now - lastIncident < .seconds(1) { return }
                lastIncident = now
            } else if now - previous.time < .seconds(30) { return }
        }
        if previous == nil { nextStream += 1 }
        let value = StreamSample(number: previous?.number ?? nextStream, time: now,
                                 lastIncident: lastIncident, phase: state.phase,
                                 local: state.localMonitoring, error: state.error != nil,
                                 retries: state.reconnections, underruns: state.renderUnderruns,
                                 sourceDrops: state.sourceDroppedFrames, outputDrops: state.playbackDroppedFrames,
                                 bypassed: state.bypassedFrames)
        streams[id] = value
        let inference = state.inferenceSeconds.map { String(format: "%.1f", $0 * 1000) } ?? "-"
        let issue = state.captureIssue.map { " cause=\($0)" } ?? ""
        append("stream=\(value.number) model=\(model.id) phase=\(value.phase) preview=\(value.local) retries=\(value.retries) bufferFrames=\(state.bufferedFrames) restoredFrames=\(state.restoredFrames) bypassedFrames=\(value.bypassed) sourceDrops=\(value.sourceDrops) outputDrops=\(value.outputDrops) underruns=\(value.underruns) inferenceMs=\(inference) error=\(value.error)\(issue)")
    }

    func ended(_ id: UUID) {
        guard enabled, let sample = streams.removeValue(forKey: id) else { return }
        append("stream=\(sample.number) ended")
    }

    func conversion(_ state: FileConversionState, model: RestorationModel) {
        guard enabled else { return }
        append("conversion=\(state.phase) model=\(model.id) writtenFrames=\(state.writtenFrames) clippedSamples=\(state.clippedSamples) metadataWarning=\(state.metadataWarning != nil)")
    }

    private func append(_ message: String) {
        let timestamp = Date.now
        let epoch = generation
        let header = context == message ? nil : context
        if !hasLog { hasLog = true }
        queue.async { [weak self, files] in
            do {
                let time = timestamp.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true, timeZone: .current))
                try files.append(Data("\(time) \(message)\n".utf8), context: header)
            } catch {
                Task { @MainActor [weak self] in
                    guard let self, self.generation == epoch else { return }
                    self.writeFailed = true
                }
            }
        }
    }

    func report() async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [files] in continuation.resume(with: Result { try files.read() }) }
        }
    }

    func clear() async throws {
        generation += 1
        hasLog = false
        writeFailed = false
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                queue.async { [files] in continuation.resume(with: Result { try files.remove() }) }
            }
        } catch {
            hasLog = true
            throw error
        }
    }
}

/// All writes, reads and deletions run in submission order on one utility queue.
private struct SupportFiles: Sendable {
    let directory: URL
    let limit: Int
    private var current: URL { directory.appendingPathComponent("current.log") }
    private var previous: URL { directory.appendingPathComponent("previous.log") }
    private var manager: FileManager { .default }
    var exists: Bool { manager.fileExists(atPath: current.path) || manager.fileExists(atPath: previous.path) }

    func append(_ line: Data, context: String?) throws {
        guard line.count <= limit else { throw CocoaError(.fileWriteOutOfSpace) }
        if manager.fileExists(atPath: current.path) {
            let file = try FileHandle(forWritingTo: current)
            defer { try? file.close() }
            if try file.seekToEnd() <= UInt64(limit - line.count) {
                try file.write(contentsOf: line)
                return
            }
            if manager.fileExists(atPath: previous.path) { try manager.removeItem(at: previous) }
            try manager.moveItem(at: current, to: previous)
        }
        try manager.createDirectory(at: directory, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        // Keep build and model information available even after both files rotate.
        let header = context.map { Data(($0 + "\n").utf8) } ?? Data()
        let contents = header.count + line.count <= limit ? header + line : line
        try contents.write(to: current, options: .atomic)
    }

    func read() throws -> String {
        var result = Data()
        for file in [previous, current] where manager.fileExists(atPath: file.path) {
            result.append(try Data(contentsOf: file))
        }
        return String(decoding: result, as: UTF8.self)
    }

    func remove() throws {
        for file in [previous, current] where manager.fileExists(atPath: file.path) {
            try manager.removeItem(at: file)
        }
    }
}
