import SwiftUI
import Foundation
import Observation

struct Production: Equatable, Sendable {
    let output: Double
    let restored: Double
    let passed: Double
    var inference: Double?
    var input: Double?
    var valid: Bool {
        [output, restored, passed].allSatisfy { $0.isFinite && $0 >= 0 } &&
            abs(output - restored - passed) <= 0.16
    }
}

struct SignalHistory: Equatable {
    struct Interval: Equatable {
        var seconds: Double
        let fractionPassed: Double
    }
    private(set) var intervals: [Interval] = []
    var warning: Bool { (intervals.last?.fractionPassed ?? 0) > 0 }
    var observed: Double { intervals.reduce(0) { $0 + $1.seconds } }
    var passed: Double { intervals.reduce(0) { $0 + $1.seconds * $1.fractionPassed } }
    @MainActor var summary: String {
        L10n.radio("Last %@ observed · %@ restored · %@ passed through", duration(observed), duration(observed - passed), duration(passed))
    }
    static func duration(_ seconds: Double) -> String {
        seconds.formatted(.number.precision(.fractionLength(0...1))) + " s"
    }
    private func duration(_ value: Double) -> String { Self.duration(value) }

    mutating func append(seconds: Double, passed: Double) {
        intervals.append(Interval(seconds: seconds, fractionPassed: min(1, max(0, passed / seconds))))
        // Keep whole observations. Never guess where a fallback occurred inside a mixed interval.
        while intervals.count > 1 && (observed > 60.001 || intervals.count > 120) { intervals.removeFirst() }
    }
}

struct ProductionTracker {
    private var previous: Production?
    private var identity = ""
    private var lastSample: Date?
    private var waitingSince: Date?
    private(set) var activity: Date?
    private(set) var history = SignalHistory()

    mutating func observe(_ sample: Production, identity key: String, listeners: Int,
                          at now: Date, maximumGap: Double = 18) -> RadioPhase {
        guard listeners > 0 else { self = Self(); return .ready }
        let elapsed = lastSample.map { now.timeIntervalSince($0) } ?? 0
        if key != identity || elapsed > maximumGap || elapsed < 0 {
            self = Self()
        }
        identity = key
        lastSample = now
        if waitingSince == nil { waitingSince = now }
        guard sample.valid else {
            previous = nil
            history = SignalHistory()
            activity = nil
            return .stalled
        }
        defer { previous = sample }
        if let previous {
            let output = sample.output - previous.output
            let passed = sample.passed - previous.passed
            let restored = sample.restored - previous.restored
            if output < 0 || passed < 0 || restored < 0 || abs(output - passed - restored) > 0.16 ||
                output > 60 || (output == 0 && (passed > 0 || restored > 0)) {
                history = SignalHistory()
                activity = nil
                waitingSince = now
                return .preparing
            }
            if output > 0 {
                history.append(seconds: output, passed: passed)
                activity = now
            }
        }
        return phase(at: now)
    }

    func phase(at now: Date) -> RadioPhase {
        if let start = activity ?? waitingSince, now.timeIntervalSince(start) >= 16 { return .stalled }
        return activity == nil ? .preparing : .streaming
    }
}

@Observable @MainActor
final class StreamMonitor {
    private(set) var face = StreamFace()
    var navigation = Workspace.radio
    @ObservationIgnored weak var store: StationStore?
    @ObservationIgnored private var tracker = ProductionTracker()
    @ObservationIgnored private var deadline: Task<Void, Never>?
    @ObservationIgnored private var surfaces = Set<String>()
    @ObservationIgnored private var sleeping = false
    @ObservationIgnored private var simulated = false
    @ObservationIgnored private var identity = ""

    func visible(_ surface: String, _ shown: Bool) {
        if shown { surfaces.insert(surface) } else { surfaces.remove(surface) }
    }

    func sleep(_ asleep: Bool) {
        sleeping = asleep
        if asleep { stop() } else { refreshNative() }
    }

    func stop() {
        deadline?.cancel()
        tracker = ProductionTracker()
        identity = ""
    }

    func publish(_ next: StreamFace) {
        guard next != face else { return }
        let changed = !surfaces.isEmpty && !simulated && face.status != next.status
        face = next
        if changed { AccessibilityNotification.Announcement(next.status).post() }
    }

    func refreshNative() {
        guard !simulated, !sleeping, let store else { return }
        guard let station = store.currentStation else {
            stop()
            publish(StreamFace())
            return
        }
        let state = store.status(for: station)
        let sharing = store.sharingState
        let count = sharing.listenerCounts[station.id] ?? 0
        let id = station.id.uuidString
        let counters = Production(output: (Double(state.restoredFrames) + Double(state.bypassedFrames)) / 44100,
                                  restored: Double(state.restoredFrames) / 44100,
                                  passed: Double(state.bypassedFrames) / 44100, inference: state.inferenceSeconds)
        let key = id + "-\(state.reconnections)"
        let now = Date()
        var phase = tracker.observe(counters, identity: key, listeners: count, at: now)
        var issue: StreamFace.Issue?
        if sharing.error != nil {
            phase = .unavailable
            issue = sharing.error == "No private network interface is available."
                ? .network
                : .port(store.streamPort)
        } else if !sharing.enabled || sharing.address == nil { phase = .checking }
        else if state.phase == .failed && count > 0 { phase = .unavailable; issue = .source }
        else if state.phase == .reconnecting && count > 0 { phase = .stalled }
        let clients = sharing.connections.filter { $0.stationID == station.id }
        let next = StreamFace(seed: id, artwork: station.artwork, name: station.name,
            title: clients.compactMap(\.title).first ?? state.title, phase: phase, listeners: count,
            model: store.model(for: station).name, source: station.url.host,
            endpoint: sharing.error == nil ? store.sharingURL(for: station) : nil, issue: issue,
            history: tracker.history, clients: clients, counters: count > 0 ? counters : nil,
            lastActive: tracker.activity, reconnectPaused: store.reconnectHolds[station.id] != nil)
        let reset = identity != key || face.lastActive != next.lastActive || face.phase != phase
        identity = key
        publish(next)
        if reset {
            deadline?.cancel()
            if phase == .streaming || phase == .preparing {
                deadline = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(16.1)) } catch { return }
                    self?.refreshNative()
                }
            }
        }
    }

    #if DEBUG
    func simulate(_ fixture: StreamFace) {
        simulated = true
        stop()
        publish(fixture)
    }
    #endif
}

#if DEBUG
extension StreamFace {
    static func fixture(_ phase: RadioPhase, title: String = "Amber Mark — Lose My Cool", fallback: Bool = false) -> Self {
        var history = SignalHistory()
        if phase == .streaming {
            for i in 0..<12 { history.append(seconds: 5, passed: fallback && i == 11 ? 2 : 0) }
        }
        return Self(seed: "", name: "Radio Meridian", title: phase == .streaming ? title : nil, phase: phase,
            listeners: phase == .streaming ? 2 : (phase == .preparing ? 1 : 0),
            model: "Apollo", source: "radio.example",
            endpoint: phase == .unavailable ? nil : "http://studio.local:8091/radio/fixture/stream.flac",
            issue: phase == .unavailable ? .network : nil, history: history,
            clients: phase == .streaming ? [
                StreamListener(id: UUID(), stationID: UUID(), address: "192.168.1.20", player: "Roon"),
                StreamListener(id: UUID(), stationID: UUID(), address: "192.168.1.21", player: "Sonos")
            ] : [])
    }
}
#endif
