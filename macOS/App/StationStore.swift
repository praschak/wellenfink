import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

struct Station: Identifiable, Codable, Hashable {
    var id = UUID()
    var name: String
    var url: URL
    // Required by the 0.3.x JSON decoder. Never used for display, sorting or selection.
    private(set) var legacyFlag: Bool? = false
    enum CodingKeys: String, CodingKey {
        case id, name, url, modelID, shareToken, overrides, discovered
        case legacyFlag = "isFavorite"
    }
    var modelID: String?
    var shareToken: UUID? = UUID()
    var overrides: StationInfo?
    var discovered: StationInfo?

    var artwork: Data? { overrides?.artwork ?? discovered?.artwork }

    var info: StationInfo {
        StationInfo(summary: overrides?.descriptionText ?? discovered?.descriptionText,
                    artwork: artwork)
    }

    var route: StationRoute? {
        shareToken.map { StationRoute(id: id, token: $0, name: name, info: info) }
    }
}

enum PlaybackChange {
    case defaultModel(String)
    case stationModel(UUID, String?)
    case port(UInt16)
}

@MainActor
final class StationStore: ObservableObject {
    @Published private(set) var stations: [Station] = [] { didSet { monitor.refreshNative() } }
    @Published var isAddingStation = false
    @Published var editingStation: Station?
    @Published var libraryError: String? {
        didSet { if libraryError != nil { supportLog.record(.libraryError) } }
    }
    let supportLog: SupportLog

    func setDiagnosticLogging(_ enabled: Bool) {
        supportLog.setEnabled(enabled)
        if enabled { diagnosticSnapshot() }
    }

    func diagnosticSnapshot() {
        guard supportLog.enabled else { return }
        supportLog.configuration(model: selectedModel, host: sharingHost)
        supportLog.sharing(sharingState, force: true)
        for station in stations where sessions[station.id] != nil || station.id == playingStationID {
            supportLog.stream(station.id, model: model(for: station), state: status(for: station), force: true)
        }
        files.logCurrent()
    }
    let monitor = StreamMonitor()
    @Published private(set) var streamPort: UInt16 = 8091
    var currentStation: Station? {
        stations.first { $0.id == selectedStationID } ?? audibleStations.first ?? stations.first
    }
    @Published private(set) var pendingPort: UInt16?
    @Published private(set) var portError: String?
    private var pendingServer: (id: UUID, server: PrivateShareServer, confirmed: Bool)?
    private var portTimeout: Task<Void, Never>?
    #if DEBUG
    private var insertedListenerFixture = false
    #endif

    /// Bind the replacement first. A busy port must leave working links and listeners intact.
    func changePort(_ port: UInt16, disconnect: Bool = false) {
        guard pendingPort == nil, port > 0, port != streamPort,
              disconnect || sharingState.listeners == 0 else { return }
        portError = nil
        if stations.isEmpty {
            savePort(port)
            return
        }
        let generation = UUID()
        let server = makeServer(generation: generation, port: port)
        pendingServer = (generation, server, disconnect)
        pendingPort = port
        portTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            self?.cancelPortChange(L10n.settings("Couldn’t open port %@. Check your network and try again.", String(port)))
        }
        server.enable()
    }

    private func savePort(_ port: UInt16) {
        streamPort = port
        defaults?.set(Int(port), forKey: "stationPort")
        supportLog.record(.networkRestart)
    }

    private func cancelPortChange(_ error: String? = nil) {
        portTimeout?.cancel()
        portTimeout = nil
        pendingServer?.server.disable()
        pendingServer = nil
        pendingPort = nil
        portError = error
    }

    private func receiveServerState(_ state: NativeSharingState, generation: UUID) {
        guard state.enabled else { return }
        if let pending = pendingServer, pending.id == generation, let port = pendingPort {
            if state.error != nil {
                cancelPortChange(L10n.settings("Couldn’t open port %@. Check the network or try another port.", String(port)))
                return
            }
            guard state.address != nil, state.port == port else { return }
            guard pending.confirmed || sharingState.listeners == 0 else {
                cancelPortChange(L10n.settings("A listener just connected. Apply again to confirm the change."))
                return
            }
            pendingServer = nil // Transfer ownership before retiring the old listener.
            stopSharing()
            savePort(port)
            serverGeneration = generation
            shareServer = pending.server
            pending.server.setHostMode(sharingHost)
            updateRoutes()
        }
        guard generation == serverGeneration else { return }
        #if DEBUG
        if !insertedListenerFixture, state.address != nil, let id = currentStation?.id,
           ProcessInfo.processInfo.arguments.contains("-uitesting"),
           ProcessInfo.processInfo.arguments.contains("-listener-fixture") {
            insertedListenerFixture = true
            var active = state
            active.connections = [StreamListener(id: UUID(), stationID: id, address: "192.168.1.20",
                                                 player: "Roon", title: "Studio Session")]
            active.listenerCounts = [id: 1]
            updateSharing(active)
            remoteStates[id] = NativeRadioState(phase: .sharingOnly, restoredFrames: 44_100)
            return
        }
        #endif
        updateSharing(state)
    }

    func retrySharing() {
        guard sharingState.listeners == 0 else { return }
        stopSharing()
        ensureSharing()
    }

    @Published private(set) var selectedModel: RestorationModel { didSet { monitor.refreshNative() } }
    let models: ModelLibrary
    let files: FileQueue
    var fileModel: RestorationModel { files.modelOverride ?? selectedModel }
    private let defaults: UserDefaults?
    @Published private(set) var remoteStates: [UUID: NativeRadioState] = [:] { didSet { monitor.refreshNative() } }
    @Published var sharingHost: SharingHost {
        didSet {
            defaults?.set(sharingHost.rawValue, forKey: "sharingHost")
            shareServer?.setHostMode(sharingHost)
            supportLog.configuration(model: selectedModel, host: sharingHost)
            monitor.refreshNative()
        }
    }
    private let loopbackOnly: Bool
    private let sourceConfiguration: URLSessionConfiguration
    private var sessions: [UUID: (token: UUID, radio: NativeRadioSession, model: RestorationModel)] = [:] {
        didSet { updateActivity() }
    }
    private var activity: NSObjectProtocol?
    private var receivedHeaders: Set<UUID> = []

    private func updateActivity() {
        if sessions.isEmpty, let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        } else if !sessions.isEmpty && activity == nil {
            // Only real playback holds off App Nap and idle system sleep. The display can sleep.
            activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled],
                                                           reason: "Playing or streaming live radio")
        }
    }

    var previewStation: Station? { stations.first { $0.id == playingStationID } }
    var audibleStations: [Station] {
        stations.filter { $0.id == playingStationID || sharingState.listenerCounts[$0.id] != nil }
    }
    func status(for station: Station) -> NativeRadioState {
        playingStationID == station.id ? radioState : remoteStates[station.id] ?? NativeRadioState()
    }
    private var idleTimers: [UUID: Task<Void, Never>] = [:]
    private var loadFailed = false

    func affectedStations(_ change: PlaybackChange) -> Set<UUID> {
        switch change {
        case .defaultModel(let id):
            guard id != selectedModel.id else { return [] }
            return Set(stations.filter { $0.modelID == nil }.map(\.id))
        case .stationModel(let id, let modelID):
            guard let station = stations.first(where: { $0.id == id }),
                  model(for: station).id != (modelID ?? selectedModel.id) else { return [] }
            return [id]
        case .port:
            return Set(stations.map(\.id))
        }
    }

    func impact(of change: PlaybackChange) -> (listeners: Int, preview: Bool) {
        let ids = affectedStations(change)
        let listeners = ids.reduce(0) { $0 + (sharingState.listenerCounts[$1] ?? 0) }
        if case .port = change { return (listeners, false) }
        return (listeners, playingStationID.map(ids.contains) ?? false)
    }

    func selectModel(_ id: String, disconnect: Bool = false) {
        guard !files.isRunning, id != selectedModel.id,
              let model = models.installed.first(where: { $0.id == id }) else { return }
        let impact = impact(of: .defaultModel(id))
        guard disconnect || (impact.listeners == 0 && !impact.preview) else { return }
        guard playingStationID != nil || radioState.phase == .stopped || radioState.phase == .failed else { return }
        let affected = affectedStations(.defaultModel(id))
        selectedModel = model
        supportLog.configuration(model: model, host: sharingHost)
        defaults?.set(model.id, forKey: "restorationModel")
        endStreams(affected, keepPreview: false)
    }

    @Published private(set) var reconnectHolds: [UUID: Task<Void, Never>] = [:] {
        didSet { monitor.refreshNative() }
    }

    func disconnectListeners(for id: UUID) {
        guard sharingState.listenerCounts[id] != nil else { return }
        reconnectHolds[id]?.cancel()
        reconnectHolds[id] = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
            self?.reconnectHolds[id] = nil
        }
        supportLog.record(.listenersDisconnected)
        endStreams([id], keepPreview: true)
    }

    func allowConnections(for id: UUID) {
        reconnectHolds.removeValue(forKey: id)?.cancel()
    }

    private func endStreams(_ ids: Set<UUID>, keepPreview: Bool) {
        let clients = sharingState.connections.filter { ids.contains($0.stationID) }
        if !clients.isEmpty { shareServer?.disconnect(Set(clients.map(\.id))) }
        for id in ids where sessions[id] != nil || id == playingStationID || remoteStates[id] != nil {
            if !keepPreview || playingStationID != id { discardSession(id) }
        }
    }

    @Published var selectedStationID: UUID? { didSet { monitor.refreshNative() } }
    @Published private(set) var playingStationID: UUID?
    @Published var radioState = NativeRadioState() { didSet { monitor.refreshNative() } }
    @Published var monitoringMode: MonitoringMode = .restored {
        didSet {
            session?.setMonitoringMode(monitoringMode)
            supportLog.record(monitoringMode == .restored ? .previewRestored : .previewOriginal)
        }
    }
    @Published var volume = 0.75 {
        didSet { session?.setVolume(Float(volume)) }
    }

    @Published var sharingState = NativeSharingState() {
        didSet {
            supportLog.sharing(sharingState)
            monitor.refreshNative()
        }
    }
    private let storageURL: URL
    private var session: NativeRadioSession? {
        playingStationID.flatMap { sessions[$0]?.radio }
    }
    private var shareServer: PrivateShareServer?
    private var serverGeneration = UUID()
    private let modelExecutor: ModelExecutor

    init(storageURL: URL? = nil, preferences: UserDefaults? = .standard,
         loopbackOnly: Bool = false, sourceConfiguration: URLSessionConfiguration = .ephemeral,
         modelExecutor: ModelExecutor? = nil, preview: Bool = false, modelDirectory: URL? = nil) {
        #if DEBUG
        let testing = preview || ProcessInfo.processInfo.arguments.contains("-uitesting")
        #else
        let testing = preview
        #endif
        self.loopbackOnly = testing || loopbackOnly
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let directory = modelDirectory ?? (testing || storageURL != nil
            ? FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            : base.appendingPathComponent("ApolloLiveRadio/Models", isDirectory: true))
        let library = ModelLibrary(directory: directory)
        models = library
        self.modelExecutor = modelExecutor ?? ModelExecutor(loader: { try $0.load(from: directory) })
        self.sourceConfiguration = sourceConfiguration
        defaults = testing ? nil : preferences
        sharingHost = SharingHost(rawValue: defaults?.string(forKey: "sharingHost") ?? "") ?? .preferred
        if let port = UInt16(exactly: defaults?.integer(forKey: "stationPort") ?? 0), port > 0 { streamPort = port }
        let preferred = defaults?.string(forKey: "restorationModel")
        selectedModel = library.installed.first { $0.id == preferred } ?? ModelCatalog.mpascnet
        #if DEBUG
        if testing && ProcessInfo.processInfo.arguments.contains("-installed-fixture") {
            library.simulateInstalled(ModelCatalog.apollo)
            selectedModel = ModelCatalog.apollo
        }
        #endif
        if let storageURL {
            self.storageURL = storageURL
        } else if testing {
            self.storageURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("ApolloLiveRadioUITests-\(UUID().uuidString).json")
        } else {
            let support = FileManager.default.urls(
                for: .applicationSupportDirectory, in: .userDomainMask
            ).first!
            let directory = support.appendingPathComponent("ApolloLiveRadio", isDirectory: true)
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            self.storageURL = directory.appendingPathComponent("stations.json")
        }
        let logDirectory = testing || storageURL != nil
            ? self.storageURL.appendingPathExtension("diagnostics")
            : self.storageURL.deletingLastPathComponent().appendingPathComponent("Diagnostics")
        supportLog = SupportLog(directory: logDirectory, defaults: defaults)
        files = FileQueue(executor: self.modelExecutor, log: supportLog)
        library.changed = { [weak self] in self?.modelAvailabilityChanged() }
        diagnosticSnapshot()
        if !testing {
            load()
            let covers = stations.prefix(8).compactMap(\.artwork)
            if !covers.isEmpty {
                DispatchQueue.global(qos: .utility).async {
                    for cover in covers { _ = SleeveCache.shared.artwork(cover) }
                }
            }
            if stations.count == 1 { selectedStationID = stations.first?.id }
        }
        monitor.store = self
        ensureSharing()
        monitor.refreshNative()
        #if DEBUG
        if testing, ProcessInfo.processInfo.arguments.contains("-panel-profile") {
            try? addStation(name: "Radio Meridian", source: "https://fixture.invalid/demo")
        }
        if testing, ProcessInfo.processInfo.arguments.contains("-artwork-fixture"),
           let data = NSImage(systemSymbolName: "radio", accessibilityDescription: nil)?.tiffRepresentation,
           let png = NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:]),
           let image = StationInfo.jpeg(png) {
            try? saveStation(nil, name: "Studio North", source: "https://fixture.invalid/north",
                             overrides: .init(summary: "Radio from Hamburg", artwork: image))
        }
        if testing, ProcessInfo.processInfo.arguments.contains("-two-stations") {
            try? addStation(name: "Radio Meridian", source: "https://fixture.invalid/one")
            try? addStation(name: "Studio North", source: "https://fixture.invalid/two")
        }
        if testing, ProcessInfo.processInfo.arguments.contains("-files-fixture") {
            let names = ["Studio Session.mp3", "Evening Show.m4a", "Soundcheck.wav", "Field Recording.flac"]
            files.add(names.map { FileManager.default.temporaryDirectory.appendingPathComponent($0) })
        }
        if testing, ProcessInfo.processInfo.arguments.contains("-preview-fixture"),
           ProcessInfo.processInfo.arguments.contains("-capture-preview") {
            Task { [weak self] in
                do {
                    try await Task.sleep(for: .seconds(3.3))
                    guard let self, let station = self.currentStation else { return }
                    self.togglePlayback(station)
                    try await Task.sleep(for: .seconds(1.3))
                    self.monitoringMode = .original
                    try await Task.sleep(for: .seconds(1.0))
                    self.monitoringMode = .restored
                    try await Task.sleep(for: .seconds(1.1))
                    self.stopPlayback()
                } catch { return }
            }
        }
        if testing, ProcessInfo.processInfo.arguments.contains("-design-fixture") {
            let args = ProcessInfo.processInfo.arguments
            if args.contains("-design-unavailable") {
                monitor.simulate(.fixture(.unavailable))
            } else if args.contains("-design-live") {
                monitor.simulate(.fixture(.streaming, fallback: true))
            } else if args.contains("-design-long") {
                monitor.simulate(.fixture(.streaming, title: "長い曲名 — Un été à Montréal · Ночной эфир · São Paulo à meia-noite"))
            } else {
                monitor.simulate(.fixture(.ready))
            }
        }
        #endif
    }

    func addStation(name: String, source: String) throws {
        try saveStation(nil, name: name, source: source)
    }

    func saveStation(_ station: Station?, name: String, source: String, overrides: StationInfo? = nil, newID: UUID = UUID()) throws {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSource = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            throw StationError.missingName
        }
        guard let url = URL(string: trimmedSource),
              let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme),
              url.host?.isEmpty == false, url.user == nil, url.password == nil,
              !trimmedSource.contains(where: { $0.isWhitespace }) else {
            throw StationError.invalidURL
        }
        guard !stations.contains(where: { $0.url == url && $0.id != station?.id }) else {
            throw StationError.duplicate
        }
        var updated = stations
        var entry = updated.first { $0.id == station?.id } ?? Station(id: newID, name: trimmedName, url: url)
        if let overrides {
            entry.overrides = overrides
            // Older libraries cached directory artwork separately. Never resurrect a removed image.
            entry.discovered?.artwork = nil
        }
        if entry.url != url { entry.discovered = nil }
        entry.name = trimmedName
        entry.url = url
        if let index = updated.firstIndex(where: { $0.id == entry.id }) {
            updated[index] = entry
        } else {
            updated.append(entry)
        }
        try persist(updated)
        if station?.url != url {
            discardSession(entry.id)
        }
        ensureSharing()
        selectedStationID = entry.id
        monitor.navigation = .radio
    }

    private func receiveMetadata(_ state: NativeRadioState, station: Station) {
        guard state.sourceFormat != nil || state.sourceDescription != nil,
              receivedHeaders.insert(station.id).inserted else { return }
        guard let text = StationInfo(summary: state.sourceDescription).descriptionText,
              let index = stations.firstIndex(where: { $0.id == station.id && $0.url == station.url }),
              stations[index].discovered?.summary != text else {
            updateRoutes()
            return
        }
        var updated = stations
        updated[index].discovered = StationInfo(summary: text, artwork: updated[index].discovered?.artwork)
        do { try persist(updated) } catch { libraryError = error.localizedDescription }
    }

    private func updateRoutes() {
        guard let shareServer else { return }
        shareServer.updateRoutes(stations.compactMap { station in
            guard var route = station.route else { return nil }
            route.waitingForInfo = route.info.descriptionText == nil && !receivedHeaders.contains(station.id)
            return route
        })
    }

    func remove(_ station: Station) {
        do {
            try persist(stations.filter { $0.id != station.id })
            allowConnections(for: station.id)
            discardSession(station.id)
            if station.id == selectedStationID { selectedStationID = nil }
            if stations.isEmpty { stopSharing() }
        } catch { libraryError = error.localizedDescription }
    }

    func presentAddStation(editing station: Station? = nil) {
        editingStation = station
        isAddingStation = true
    }

    func presentOpenPanel() {
        guard !files.isRunning else { return }
        let panel = NSOpenPanel()
        panel.title = L10n.files("Open Audio Files")
        panel.allowedContentTypes = [.audio]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        if panel.runModal() == .OK, files.add(panel.urls) {
            monitor.navigation = .files
        }
    }

    func model(for station: Station) -> RestorationModel {
        // Installing a previously missing override must never switch a live session.
        if let session = sessions[station.id] { return session.model }
        guard let override = station.modelID else { return selectedModel }
        return models.installed.first { $0.id == override } ?? ModelCatalog.mpascnet
    }

    private func modelAvailabilityChanged() {
        if models.status(selectedModel) != .installed { selectedModel = ModelCatalog.mpascnet }
        if let override = files.modelOverride, models.status(override) != .installed {
            files.clearModelOverride()
        }
        monitor.refreshNative()
    }

    func modelBusy(_ model: RestorationModel) -> Bool {
        (files.isRunning && fileModel.id == model.id) ||
            audibleStations.contains { self.model(for: $0).id == model.id }
    }

    func removeModel(_ model: RestorationModel) throws {
        guard model.downloadURL != nil, !modelBusy(model) else { return }
        let usingDefault = selectedModel.id == model.id
        let idle = sessions.compactMap { $0.value.model.id == model.id ? $0.key : nil }
        for id in idle { discardSession(id) }
        try models.remove(model)
        if usingDefault { defaults?.set(selectedModel.id, forKey: "restorationModel") }
        // Keep station overrides so a later reinstall restores them.
        modelExecutor.evict(model.id)
    }

    func canEditModel(_ id: UUID) -> Bool {
        sharingState.listenerCounts[id] == nil && (playingStationID != id || radioState.phase == .failed)
    }

    func setModel(_ modelID: String?, for station: Station, disconnect: Bool = false) {
        let affected = affectedStations(.stationModel(station.id, modelID))
        guard disconnect || affected.isEmpty || canEditModel(station.id),
              modelID == nil || models.installed.contains(where: { $0.id == modelID }),
              let index = stations.firstIndex(where: { $0.id == station.id }) else { return }
        var updated = stations
        updated[index].modelID = modelID
        do {
            try persist(updated)
            endStreams(affected, keepPreview: false)
        } catch { libraryError = error.localizedDescription }
    }

    func togglePlayback(_ station: Station) {
        guard let station = stations.first(where: { $0.id == station.id }) else { return }
        if playingStationID == station.id && radioState.phase != .failed {
            stopPlayback()
            return
        }
        stopPlayback()
        playingStationID = station.id
        radioState = NativeRadioState(phase: .connecting, localMonitoring: true)
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("-uitesting") && arguments.contains("-preview-fixture") {
            let fallback = arguments.contains("-fallback-fixture")
            radioState.phase = fallback ? .original : .restored
            radioState.title = fallback ? nil : "Studio Session"
            return
        }
        #endif
        do {
            _ = try acquire(station, local: true)
        } catch {
            radioState.phase = .failed
            radioState.error = error.localizedDescription
            playingStationID = nil
            libraryError = error.localizedDescription
        }
    }

    // A local monitor and any number of clients for the same station share
    // one upstream connection, restoration pipeline and metadata timeline.
    private func acquire(_ station: Station, local: Bool) throws -> NativeRadioSession {
        let id = station.id
        idleTimers.removeValue(forKey: id)?.cancel()
        releaseIdleSessions()
        if let existing = sessions[id]?.radio {
            if local {
                existing.setVolume(Float(volume))
                existing.setMonitoringMode(monitoringMode)
                try existing.startLocalMonitoring()
                remoteStates[id] = nil
            }
            return existing
        }

        receivedHeaders.remove(id)
        let token = UUID()
        let model = model(for: station)
        let radio = NativeRadioSession(modelExecutor: modelExecutor, model: model,
                                       urlSessionConfiguration: sourceConfiguration) { [weak self] state in
            DispatchQueue.main.async {
                guard let self, self.sessions[id]?.token == token else { return }
                self.supportLog.stream(id, model: model, state: state)
                self.receiveMetadata(state, station: station)
                if self.playingStationID == id {
                    self.radioState = state
                } else {
                    self.remoteStates[id] = state
                }
                if state.phase == .failed {
                    self.supportLog.ended(id)
                    self.sessions.removeValue(forKey: id)?.radio.stop()
                    if self.playingStationID == id {
                        self.playingStationID = nil
                        self.remoteStates[id] = state
                    }
                }
            }
        }
        sessions[id] = (token, radio, model)
        radio.setVolume(Float(volume))
        radio.setMonitoringMode(monitoringMode)
        do {
            try radio.start(url: station.url, localMonitoring: local)
            return radio
        } catch {
            supportLog.record(.playbackStartFailed)
            sessions.removeValue(forKey: id)?.radio.stop()
            throw error
        }
    }

    func stopPlayback() {
        guard let id = playingStationID else { return }
        supportLog.record(.previewClosed)
        if sharingState.listenerCounts[id] != nil {
            session?.stopLocalMonitoring()
            playingStationID = nil
            radioState = NativeRadioState()
        } else {
            discardSession(id)
        }
    }

    func endSession() {
        if let id = playingStationID { discardSession(id) }
    }

    private func discardSession(_ id: UUID) {
        supportLog.ended(id)
        idleTimers.removeValue(forKey: id)?.cancel()
        sessions.removeValue(forKey: id)?.radio.stop()
        if receivedHeaders.remove(id) != nil { updateRoutes() }
        remoteStates[id] = nil
        if playingStationID == id {
            playingStationID = nil
            radioState = NativeRadioState()
        }
    }

    private func releaseIdleSessions() {
        for id in Array(idleTimers.keys) { discardSession(id) }
    }

    private func updateSharing(_ state: NativeSharingState) {
        let previous = sharingState
        sharingState = state
        for id in previous.listenerCounts.keys where state.listenerCounts[id] == nil && id != playingStationID && sessions[id] != nil {
            // Allow a player to probe and reopen the same URL. Switching to
            // another station releases unused pipelines immediately.
            idleTimers[id] = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                self?.discardSession(id)
            }
        }
    }

    // Publishing a route does not start capture. Only a stream GET or Preview acquires a session.
    private func ensureSharing() {
        guard !stations.isEmpty, !loadFailed, shareServer == nil else { return }
        do {
            if stations.contains(where: { $0.shareToken == nil }) {
                var updated = stations
                for i in updated.indices where updated[i].shareToken == nil { updated[i].shareToken = UUID() }
                try persist(updated)
            }
        } catch {
            libraryError = error.localizedDescription
            return
        }

        let server = makeServer(generation: serverGeneration, port: loopbackOnly ? 0 : streamPort)
        shareServer = server
        sharingState.enabled = true
        server.setHostMode(sharingHost)
        updateRoutes()
        server.enable()
    }

    private func makeServer(generation: UUID, port: UInt16) -> PrivateShareServer {
        PrivateShareServer(
            queue: .main, loopbackOnly: loopbackOnly, port: port,
            timelineProvider: { [weak self] route in
                MainActor.assumeIsolated {
                    guard let self, self.serverGeneration == generation, self.sharingState.enabled,
                          self.reconnectHolds[route.id] == nil,
                          let station = self.stations.first(where: { $0.id == route.id && $0.shareToken == route.token })
                    else { return nil }
                    return try? self.acquire(station, local: false).sharingTimeline()
                }
            }, onState: { [weak self] state in
                MainActor.assumeIsolated {
                    self?.receiveServerState(state, generation: generation)
                }
            }
        )
    }

    private func stopSharing() {
        cancelPortChange()
        reconnectHolds.values.forEach { $0.cancel() }
        reconnectHolds.removeAll()
        serverGeneration = UUID()
        shareServer?.disable()
        shareServer = nil
        sharingState = NativeSharingState()
        releaseIdleSessions()
        for id in Array(sessions.keys) where id != playingStationID { discardSession(id) }
        remoteStates.removeAll()
    }

    func sharingURL(for station: Station) -> String? {
        guard let base = sharingState.baseURL(sharingHost),
              let token = stations.first(where: { $0.id == station.id })?.shareToken else { return nil }
        return base + StationRoute.streamPath(for: token)
    }

    func resetSharingURL(for station: Station) {
        guard let i = stations.firstIndex(where: { $0.id == station.id }) else { return }
        var updated = stations
        updated[i].shareToken = UUID()
        do { try persist(updated) } catch { libraryError = error.localizedDescription }
    }

    func stopAll() {
        monitor.stop()
        files.cancel()
        stopSharing()
        endSession()
        supportLog.record(.quit)
    }

    func refreshDiagnostics() {
        session?.refreshDiagnostics()
    }

    private func load() {
        guard FileManager.default.fileExists(atPath: storageURL.path) else { return }
        do {
            let saved = try JSONDecoder().decode([Station].self, from: Data(contentsOf: storageURL))
            let tokens = saved.compactMap(\.shareToken)
            guard Set(saved.map(\.id)).count == saved.count, Set(tokens).count == tokens.count else {
                throw StationError.unreadable
            }
            stations = saved
        } catch {
            loadFailed = true
            libraryError = StationError.unreadable.localizedDescription
        }
    }

    private func persist(_ updated: [Station]) throws {
        guard !loadFailed else { throw StationError.unreadable }
        try JSONEncoder().encode(updated).write(to: storageURL, options: .atomic)
        stations = updated
        updateRoutes()
    }
}

enum StationError: LocalizedError {
    case missingName
    case invalidURL
    case unreadable
    case duplicate

    var errorDescription: String? {
        switch self {
        case .unreadable:
            return "Your station library could not be read. The original file has been preserved."
        case .missingName:
            return "Enter a station name."
        case .invalidURL:
            return "Enter an HTTP or HTTPS stream URL without embedded credentials."
        case .duplicate:
            return "This stream is already in your library."
        }
    }
}
