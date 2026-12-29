import Foundation
import Network
import SystemConfiguration

struct StationRoute: Sendable {
    let id: UUID
    let token: UUID
    let name: String
    var info = StationInfo()
    var waitingForInfo = false
    var artworkPath: String { "/radio/\(token.uuidString.lowercased())/artwork.jpg" }

    var streamPath: String { Self.streamPath(for: token) }
    static func streamPath(for token: UUID) -> String { "/radio/\(token.uuidString.lowercased())/stream.flac" }
    var legacyPath: String { "/radio/\(token.uuidString.lowercased())/stream.ogg" }
    var playlistPath: String { "/radio/\(token.uuidString.lowercased())/station.m3u" }
    var displayName: String {
        let cleaned = name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        return String(cleaned.prefix(160))
    }

    func headers(icy: Bool, base: String? = nil) -> String {
        var response = "HTTP/1.1 200 OK\r\nContent-Type: application/ogg\r\nCache-Control: no-store\r\nConnection: close\r\nicy-name: \(displayName)\r\n"
        if let text = info.descriptionText { response += "icy-description: \(text)\r\n" }
        if info.artwork != nil, let base {
            let url = base + artworkPath
            response += "icy-logo: \(url)\r\nicy-logo-url: \(url)\r\n"
        }
        if icy { response += "icy-metaint: 16384\r\n" }
        return response + "\r\n"
    }
}

enum SharingHost: String, CaseIterable {
    case nip, bonjour, address
    static let preferred = SharingHost.nip
    var label: String {
        switch self {
        case .bonjour: "Mac hostname (.local)"
        case .address: "Private IP address"
        case .nip: "IPv4 hostname (nip.io)"
        }
    }
}

struct StreamListener: Identifiable, Sendable, Equatable {
    let id: UUID
    let stationID: UUID
    let address: String
    let player: String?
    var title: String?

    var destination: String { player.map { "\($0) · \(address)" } ?? address }

    static func summary(_ clients: [StreamListener], preview: Bool, playerLabel: String = "Player",
                        previewLabel: String = "Preview", connecting: String = "Connecting…") -> String {
        let names = clients.map { $0.player ?? playerLabel } + (preview ? [previewLabel] : [])
        guard let first = names.first else { return connecting }
        if names.count == 2, names[0] != names[1] { return names.joined(separator: ", ") }
        return names.count == 1 ? first : "\(first) +\(names.count - 1)"
    }

    static func playerName(_ agent: String) -> String? {
        let names = ["Roon", "Sonos", "VLC", "MusicBee", "foobar2000", "mpv", "Kodi", "Safari", "Chrome"]
        return names.first { agent.localizedCaseInsensitiveContains($0) }
    }
}

struct NativeSharingState: Sendable {
    var connections: [StreamListener] = []
    var enabled = false
    var address: String?
    var hostname: String?
    var port: UInt16?
    var error: String?
    var listenerCounts: [UUID: Int] = [:]
    var listeners: Int { listenerCounts.values.reduce(0, +) }
    var droppedClients = 0
    var clippedSamples: Int64 = 0

    func baseURL(_ mode: SharingHost) -> String? {
        guard let address, let port else { return nil }
        let host: String
        if address == "127.0.0.1" { host = address }
        else if mode == .bonjour, let hostname {
            host = hostname
        } else if mode == .nip && !address.contains(":") {
            host = "stream.\(address).nip.io"
        } else {
            host = address.contains(":") ? "[\(address.replacingOccurrences(of: "%", with: "%25"))]" : address
        }
        return "http://\(host):\(port)"
    }
}

/// All server state and callbacks live on one serial queue. Each encoder has
/// its own worker so FLAC compression never blocks admission or the UI.
final class PrivateShareServer: @unchecked Sendable {
    static let defaultPort: UInt16 = 8091
    private let queue: DispatchQueue
    private let timelineProvider: (StationRoute) -> PlaybackTimeline?
    private let onState: (NativeSharingState) -> Void
    private let loopbackOnly: Bool
    private let port: UInt16
    private var state = NativeSharingState()
    private var monitor: NWPathMonitor?
    private var listener: NWListener?
    private var boundAddress: String?
    private var retry: DispatchWorkItem?
    private var hostMode = SharingHost.preferred

    func setHostMode(_ mode: SharingHost) {
        queue.async { self.hostMode = mode }
    }
    private var clients: [UUID: ShareClient] = [:]
    private var handshakes: [ObjectIdentifier: NWConnection] = [:]
    private var routes: [String: StationRoute] = [:]

    init(
        queue: DispatchQueue = .main, loopbackOnly: Bool = false,
        port: UInt16 = defaultPort,
        timelineProvider: @escaping (StationRoute) -> PlaybackTimeline?,
        onState: @escaping (NativeSharingState) -> Void
    ) {
        self.queue = queue
        self.timelineProvider = timelineProvider
        self.loopbackOnly = loopbackOnly
        self.port = port
        self.onState = onState
    }

    func updateRoutes(_ stations: [StationRoute]) {
        queue.async { [self] in
            routes.removeAll(keepingCapacity: true)
            for station in stations {
                routes[station.streamPath] = station
                routes[station.legacyPath] = station
                routes[station.playlistPath] = station
                if station.info.artwork != nil { routes[station.artworkPath] = station }
            }
            for client in clients.values where routes[client.route.streamPath]?.id != client.route.id {
                client.stop()
            }
        }
    }

    func enable() {
        queue.async { [self] in
            guard !state.enabled else { return }
            state.enabled = true
            publish()
            if loopbackOnly {
                startListener(address: "127.0.0.1", interface: nil)
                return
            }
            let monitor = NWPathMonitor()
            self.monitor = monitor
            monitor.pathUpdateHandler = { [weak self, weak monitor] path in
                guard let self, let monitor, self.monitor === monitor else { return }
                let selected = PrivateInterfaceSelector.select(from: path)
                if let selected, self.boundAddress == selected.address, self.listener != nil { return }
                self.stopListener()
                guard let selected else {
                    self.state.error = "No private network interface is available."
                    self.publish()
                    return
                }
                self.startListener(address: selected.address, interface: selected.interface)
            }
            monitor.start(queue: queue)
        }
    }

    // Snapshot client IDs so a player that reconnects with a new model stays connected.
    func disconnect(_ ids: Set<UUID>) {
        queue.async { [self] in
            for id in ids { clients.removeValue(forKey: id)?.stop() }
            state.connections.removeAll { ids.contains($0.id) }
            publish()
        }
    }

    func disable() {
        queue.async { [self] in
            monitor?.cancel()
            monitor = nil
            stopListener()
            state = NativeSharingState()
            publish()
        }
    }

    private func stopListener() {
        retry?.cancel()
        retry = nil
        listener?.cancel()
        listener = nil
        boundAddress = nil
        state.address = nil
        state.hostname = nil
        state.port = nil
        handshakes.values.forEach { $0.cancel() }
        handshakes.removeAll()
        clients.values.forEach { $0.stop() }
        clients.removeAll()
        state.connections.removeAll()
    }

    private func startListener(address: String, interface: NWInterface?) {
        do {
            let parameters = NWParameters.tcp
            if let interface {
                parameters.requiredInterface = interface
            } else {
                parameters.requiredInterfaceType = .loopback
            }
            let endpointPort = NWEndpoint.Port(rawValue: port)!
            parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(address), port: .any)
            parameters.allowLocalEndpointReuse = true
            let listener = try NWListener(using: parameters, on: endpointPort)
            self.listener = listener
            boundAddress = address
            state.error = nil
            publish()
            listener.newConnectionHandler = { [weak self, weak listener] connection in
                guard let self, let listener, self.listener === listener else { connection.cancel(); return }
                self.accept(connection)
            }
            listener.stateUpdateHandler = { [weak self, weak listener] status in
                guard let self, let listener, self.listener === listener else { return }
                switch status {
                case .ready:
                    self.state.address = address
                    self.state.port = listener.port?.rawValue
                    if !self.loopbackOnly, let name = SCDynamicStoreCopyLocalHostName(nil) as String? {
                        self.state.hostname = name + ".local"
                    }
                    self.state.error = nil
                case .waiting(let error), .failed(let error):
                    self.state.error = "Cannot share on port \(self.port). \(error.localizedDescription)"
                    self.state.address = nil
                    if case .failed = status { self.scheduleRetry() }
                default: break
                }
                self.publish()
            }
            listener.start(queue: queue)
        } catch {
            state.error = error.localizedDescription
            scheduleRetry()
            publish()
        }
    }

    private func scheduleRetry() {
        stopListener()
        guard !loopbackOnly else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.state.enabled, self.listener == nil,
                  let path = self.monitor?.currentPath, let selected = PrivateInterfaceSelector.select(from: path)
            else { return }
            self.startListener(address: selected.address, interface: selected.interface)
        }
        retry = work
        queue.asyncAfter(deadline: .now() + 15, execute: work)
    }

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        if !state.enabled || clients.count + handshakes.count >= 4 {
            sendAndClose(connection, response: "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            return
        }
        let id = ObjectIdentifier(connection)
        handshakes[id] = connection
        queue.asyncAfter(deadline: .now() + 5) { [weak self, weak connection] in
            guard let self, let connection, self.handshakes.removeValue(forKey: id) != nil else { return }
            connection.cancel()
        }
        receiveHeaders(connection, buffer: Data())
    }

    private func receiveHeaders(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, complete, error in
            let id = ObjectIdentifier(connection)
            guard let self, self.handshakes[id] != nil else { connection.cancel(); return }
            if error != nil || (complete && data == nil) {
                self.handshakes[id] = nil
                connection.cancel()
                return
            }
            var buffer = buffer
            if let data { buffer.append(data) }
            if buffer.count > 8192 {
                self.handshakes[id] = nil
                self.sendAndClose(connection, response: "HTTP/1.1 431 Request Header Fields Too Large\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                return
            }
            guard let range = buffer.range(of: Data([13, 10, 13, 10])) else {
                self.receiveHeaders(connection, buffer: buffer)
                return
            }
            self.handshakes[id] = nil
            self.handle(Data(buffer[..<range.lowerBound]), connection: connection)
        }
    }

    private func handle(_ data: Data, connection: NWConnection) {
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\r\n")
        let fields = lines.first?.split(separator: " ") ?? []
        guard fields.count == 3, fields[2].hasPrefix("HTTP/") else {
            sendAndClose(connection, response: "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            return
        }
        let method = String(fields[0]).uppercased()
        let path = String(fields[1])
        guard method == "GET" || method == "HEAD" else {
            sendAndClose(connection, response: "HTTP/1.1 405 Method Not Allowed\r\nAllow: GET, HEAD\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            return
        }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[String(line[..<colon]).lowercased()] = line[line.index(after: colon)...]
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let icy = headers["icy-metadata"] == "1"
        guard let route = routes[path], let base = state.baseURL(hostMode) else {
            sendAndClose(connection, response: "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            return
        }
        if path == route.artworkPath, let art = route.info.artwork {
            sendAndClose(connection, response: "HTTP/1.1 200 OK\r\nContent-Type: image/jpeg\r\nCache-Control: private, no-cache\r\nContent-Length: \(art.count)\r\nConnection: close\r\n\r\n",
                         body: method == "HEAD" ? Data() : art)
            return
        }
        if path == route.playlistPath {
            let logo = route.info.artwork == nil ? "" : " tvg-logo=\"\(base)\(route.artworkPath)\""
            let description = route.info.descriptionText.map { "#EXTVLCOPT:meta-description=\($0)\n" } ?? ""
            let body = Data("#EXTM3U\n#EXTINF:-1\(logo),\(route.displayName)\n\(description)\(base)\(route.streamPath)\n".utf8)
            sendAndClose(connection, response: "HTTP/1.1 200 OK\r\nContent-Type: audio/x-mpegurl\r\nCache-Control: no-store\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n",
                         body: method == "HEAD" ? Data() : body)
            return
        }
        if method == "HEAD" {
            sendAndClose(connection, response: route.headers(icy: icy, base: base))
            return
        }
        guard let timeline = timelineProvider(route) else {
            sendAndClose(connection, response: "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            return
        }
        let id = UUID()
        let client = ShareClient(
            id: id, route: route, connection: connection, timeline: timeline, icyRequested: icy,
            onTitle: { [weak self] title in
                guard let self else { return }
                self.queue.async {
                    guard let index = self.state.connections.firstIndex(where: { $0.id == id }) else { return }
                    self.state.connections[index].title = title
                    self.publish()
                }
            },
            onClose: { [weak self] id, dropped, clipped in
                guard let self else { return }
                self.queue.async { self.close(id: id, dropped: dropped, clipped: clipped) }
            }
        )
        clients[id] = client
        var address = "Network listener"
        if case .hostPort(let peer, _) = connection.endpoint {
            address = String(describing: peer).components(separatedBy: "%")[0]
        }
        state.connections.append(StreamListener(id: id, stationID: route.id, address: address,
                                                player: StreamListener.playerName(headers["user-agent"] ?? "")))
        publish()
        start(client, base: base, timeout: .now() + .milliseconds(1200))
    }

    private func start(_ client: ShareClient, base: String, timeout: DispatchTime) {
        guard clients[client.id] != nil, let route = routes[client.route.streamPath] else { return }
        // Give a cold source a bounded opportunity to supply its ICY fields.
        if route.waitingForInfo && .now() < timeout {
            queue.asyncAfter(deadline: .now() + .milliseconds(50)) { [weak self] in
                self?.start(client, base: base, timeout: timeout)
            }
        } else {
            client.start(metadata: route, base: base)
        }
    }

    private func close(id: UUID, dropped: Bool, clipped: Int64) {
        guard clients.removeValue(forKey: id) != nil else { return }
        state.connections.removeAll { $0.id == id }
        if dropped { state.droppedClients += 1 }
        state.clippedSamples += clipped
        publish()
    }

    private func sendAndClose(_ connection: NWConnection, response: String, body: Data = Data()) {
        var data = Data(response.utf8)
        data.append(body)
        connection.send(content: data, completion: .contentProcessed { _ in connection.cancel() })
    }

    private func publish() {
        state.listenerCounts = clients.values.reduce(into: [:]) { $0[$1.route.id, default: 0] += 1 }
        onState(state)
    }
}
