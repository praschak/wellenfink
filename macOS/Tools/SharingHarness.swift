import Foundation

enum SharingHarness {
    static func run() throws -> [String: Int] {
        let timeline = PlaybackTimeline()
        let metadata = MetadataTimeline()
        metadata.record("Shared Fixture", at: 0)
        let frameCount = 20 * 44_100
        var restored = [Float](repeating: 0, count: frameCount * 2)
        for channel in 0..<2 {
            for frame in 0..<frameCount {
                restored[channel * frameCount + frame] = Float(sin(Double(frame) * (channel == 0 ? 0.017 : 0.023))) * 0.1
            }
        }
        try timeline.publish(restored: restored, original: restored, start: 0, metadata: metadata)
        let monitor = SharingSnapshotMonitor()
        let pixel = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")!
        guard let jpeg = StationInfo.jpeg(pixel) else { throw TimelineHarnessError.failed("Logo conversion failed") }
        let first = StationRoute(id: UUID(), token: UUID(), name: "First Station",
                                 info: StationInfo(summary: "Independent radio", artwork: jpeg))
        let second = StationRoute(id: UUID(), token: UUID(), name: "Second Station")
        let alternate = PlaybackTimeline()
        let anotherTitle = MetadataTimeline()
        anotherTitle.record("Second Fixture", at: 0)
        try alternate.publish(restored: restored, original: restored, start: 0, metadata: anotherTitle)
        let server = PrivateShareServer(
            queue: DispatchQueue(label: "ApolloLiveRadio.loopback"), loopbackOnly: true, port: 0,
            timelineProvider: { route in
                monitor.countRequest()
                return route.id == first.id ? timeline : alternate
            }, onState: monitor.record
        )
        server.updateRoutes([first, second])
        server.enable()
        defer { server.disable() }
        try monitor.wait(timeout: 10) { $0.address != nil || $0.error != nil }
        guard let base = monitor.snapshot.baseURL(.address),
              let streamURL = URL(string: base + first.streamPath),
              let alternateURL = URL(string: base + second.streamPath) else {
            throw TimelineHarnessError.failed(monitor.snapshot.error ?? "Sharing listener did not become ready")
        }
        var head = URLRequest(url: streamURL)
        head.httpMethod = "HEAD"
        head.setValue("1", forHTTPHeaderField: "Icy-MetaData")
        let headResult = try request(head)
        guard headResult.response.statusCode == 200, headResult.data.isEmpty,
              headResult.response.value(forHTTPHeaderField: "Content-Type") == "application/ogg",
              headResult.response.value(forHTTPHeaderField: "icy-metaint") == "16384",
              headResult.response.value(forHTTPHeaderField: "icy-description") == "Independent radio",
              headResult.response.value(forHTTPHeaderField: "icy-logo") == base + first.artworkPath,
              headResult.response.value(forHTTPHeaderField: "icy-name") == first.name, monitor.snapshot.listeners == 0 else {
            throw TimelineHarnessError.failed("HEAD created work or returned invalid headers")
        }
        let logo = try request(URLRequest(url: URL(string: base + first.artworkPath)!))
        guard logo.data == jpeg, logo.response.value(forHTTPHeaderField: "Content-Type") == "image/jpeg" else {
            throw TimelineHarnessError.failed("Private logo route failed")
        }
        let root = streamURL
        let wrong = URL(string: "/wrong", relativeTo: root)!.absoluteURL
        guard try request(URLRequest(url: wrong)).response.statusCode == 404 else {
            throw TimelineHarnessError.failed("Invalid token was accepted")
        }

        let playlist = try request(URLRequest(url: URL(string: base + second.playlistPath)!))
        guard String(decoding: playlist.data, as: UTF8.self).contains(alternateURL.absoluteString),
              monitor.requests == 0 else { throw TimelineHarnessError.failed("A probe started a session") }
        let other = StreamingCapture(url: alternateURL, icy: true, targetBytes: 200_000)
        let plain = StreamingCapture(url: streamURL, icy: false, targetBytes: 200_000)
        let icy = StreamingCapture(url: streamURL, icy: true, targetBytes: 200_000)
        other.start()
        plain.start()
        icy.start()
        try monitor.wait(timeout: 10) { $0.listenerCounts == [first.id: 2, second.id: 1] }
        let plainData = try plain.wait()
        let icyData = try icy.wait()
        let otherData = try other.wait()
        guard plainData.range(of: jpeg) != nil, otherData.range(of: jpeg) == nil,
              plainData.range(of: Data("DESCRIPTION=Independent radio".utf8)) != nil else {
            throw TimelineHarnessError.failed("Embedded logo or description did not match the station")
        }
        let otherTitles = ICYStreamSplitter(metadataInterval: 16_384).process(otherData).titles
        guard otherTitles.contains("Second Fixture"), !otherTitles.contains("Shared Fixture"),
              otherData.range(of: Data("TITLE=Second Station".utf8)) != nil else {
            throw TimelineHarnessError.failed("Stations shared metadata")
        }
        server.updateRoutes([first])
        var removed = URLRequest(url: alternateURL)
        removed.httpMethod = "HEAD"
        guard try request(removed).response.statusCode == 404,
              try request(head).response.statusCode == 200 else {
            throw TimelineHarnessError.failed("Removing one station affected another route")
        }
        try monitor.wait(timeout: 10) { $0.listeners == 0 }
        let splitter = ICYStreamSplitter(metadataInterval: 16_384)
        let stripped = splitter.process(icyData)
        guard stripped.titles.contains("Shared Fixture") else {
            throw TimelineHarnessError.failed("ICY title was not delivered")
        }
        let directory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("macOS/.derived")
        try plainData.write(to: directory.appendingPathComponent("share-plain.ogg"))
        try icyData.write(to: directory.appendingPathComponent("share-icy.ogg"))
        try stripped.audio.write(to: directory.appendingPathComponent("share-icy-stripped.ogg"))
        return [
            "plain_bytes": plainData.count,
            "icy_bytes": icyData.count,
            "stripped_ogg_bytes": stripped.audio.count,
            "simultaneous_listeners": 3, "stations": 2,
        ]
    }

    static func runLive() throws -> [String: Any] {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("macOS")
        let continuity = CommandLine.arguments.contains("--continuity")
        let fixture = continuity ? "continuity-fixture.mp3" : "sustained-fixture.mp3"
        let input = try Data(contentsOf: root.appendingPathComponent(".derived/\(fixture)"))
        PacedFixtureState.shared.configure(data: input)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PacedFixtureURLProtocol.self]
        let spec = CommandLine.arguments.contains("--mpascnet") ? ModelCatalog.mpascnet : ModelCatalog.apollo
        let executor = ModelExecutor(loader: { model in
            try model.makeEngine(ModelArchive.load(
                from: root.appendingPathComponent("Restoration/\(model.id).safetensors"),
                expectedSourceSHA256: model.sourceDigest, expectedArchiveSHA256: model.archiveDigest
            ))
        })
        let radioState = SustainedSnapshotMonitor()
        let radio = NativeRadioSession(modelExecutor: executor, model: spec,
                                       urlSessionConfiguration: configuration, onState: radioState.record)
        let station = StationRoute(id: UUID(), token: UUID(), name: "On Demand")
        let monitor = SharingSnapshotMonitor()
        let server = PrivateShareServer(queue: DispatchQueue(label: "ApolloLiveRadio.share.live-test"),
                                       loopbackOnly: true, port: continuity ? 0 : PrivateShareServer.defaultPort,
                                       timelineProvider: { _ in
            do {
                try radio.start(url: URL(string: "http://fixture.invalid/live.mp3")!, localMonitoring: false)
                return radio.sharingTimeline()
            } catch { return nil }
        }, onState: monitor.record)
        server.updateRoutes([station])
        server.enable()
        defer { server.disable(); radio.stop() }
        try monitor.wait(timeout: 5) { $0.address != nil || $0.error != nil }
        guard let base = monitor.snapshot.baseURL(.address), continuity || monitor.snapshot.port == PrivateShareServer.defaultPort,
              let url = URL(string: base + station.streamPath) else {
            throw TimelineHarnessError.failed(monitor.snapshot.error ?? "Unexpected port")
        }
        let target = continuity ? 6_700_000 : 1_500_000
        let capture = StreamingCapture(url: url, icy: continuity, targetBytes: target)
        let start = Date()
        capture.start()
        let response = try capture.wait(timeout: continuity ? 60 : 20)
        let data = continuity ? ICYStreamSplitter(metadataInterval: 16384).process(response).audio : response
        let state = radioState.snapshot
        guard !state.localMonitoring, state.playedFrames == 0, state.restoredFrames >= 441_000,
              state.bypassedFrames == 0, response.count >= target else {
            throw TimelineHarnessError.failed("On-demand restoration failed: \(state)")
        }
        let prefix = continuity ? "continuity" : "remote"
        try data.write(to: root.appendingPathComponent(".derived/\(prefix)-\(spec.id).ogg"))
        return ["model": spec.id, "bytes": data.count, "restored": state.restoredFrames,
                "longest_delivery_gap_s": capture.longestDeliveryGap,
                "local_playback": state.playedFrames, "bypass": state.bypassedFrames,
                "elapsed": Date().timeIntervalSince(start)]
    }

    private static func request(_ request: URLRequest) throws -> (data: Data, response: HTTPURLResponse) {
        let semaphore = DispatchSemaphore(value: 0)
        let result = HTTPResultBox()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        let session = URLSession(configuration: configuration)
        session.dataTask(with: request) { data, response, error in
            result.value = (data, response as? HTTPURLResponse, error)
            semaphore.signal()
            session.finishTasksAndInvalidate()
        }.resume()
        guard semaphore.wait(timeout: .now() + .seconds(10)) == .success, let value = result.value else {
            throw TimelineHarnessError.failed("HTTP fixture request timed out")
        }
        if let error = value.2 { throw error }
        guard let response = value.1 else { throw TimelineHarnessError.failed("Missing HTTP response") }
        return (value.0 ?? Data(), response)
    }
}

private final class SharingSnapshotMonitor: @unchecked Sendable {
    private let condition = NSCondition()
    private var latest = NativeSharingState()

    private var count = 0
    func countRequest() { condition.withLock { count += 1 } }
    var requests: Int { condition.withLock { count } }

    var snapshot: NativeSharingState {
        condition.lock()
        defer { condition.unlock() }
        return latest
    }

    func record(_ state: NativeSharingState) {
        condition.lock()
        latest = state
        condition.broadcast()
        condition.unlock()
    }

    func wait(timeout: Double, until predicate: (NativeSharingState) -> Bool) throws {
        let deadline = Date().addingTimeInterval(timeout)
        condition.lock()
        defer { condition.unlock() }
        while !predicate(latest) {
            if !condition.wait(until: deadline) {
                throw TimelineHarnessError.failed("Timed out waiting for sharing state: \(latest)")
            }
        }
    }
}

private final class StreamingCapture: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let url: URL
    private let icy: Bool
    private let targetBytes: Int
    private let semaphore = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var data = Data()
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var finished = false
    private var failure: Error?
    private var lastDelivery: UInt64?
    private var maxInterval: UInt64 = 0
    var longestDeliveryGap: Double { lock.withLock { Double(maxInterval) / 1e9 } }

    init(url: URL, icy: Bool, targetBytes: Int) {
        self.url = url
        self.icy = icy
        self.targetBytes = targetBytes
    }

    func start() {
        var request = URLRequest(url: url)
        if icy { request.setValue("1", forHTTPHeaderField: "Icy-MetaData") }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        self.session = session
        let task = session.dataTask(with: request)
        self.task = task
        task.resume()
    }

    func wait(timeout: Int = 20) throws -> Data {
        guard semaphore.wait(timeout: .now() + .seconds(timeout)) == .success else {
            finish(error: TimelineHarnessError.failed("Stream capture timed out"))
            throw TimelineHarnessError.failed("Stream capture timed out")
        }
        if let failure { throw failure }
        lock.lock()
        defer { lock.unlock() }
        return data
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        // Exclude the wait between the HTTP/Ogg headers and the first audio packet.
        if self.data.count >= 16_384 {
            let now = DispatchTime.now().uptimeNanoseconds
            if let lastDelivery { maxInterval = max(maxInterval, now - lastDelivery) }
            lastDelivery = now
        }
        self.data.append(data)
        let ready = self.data.count >= targetBytes
        lock.unlock()
        if ready { finish(error: nil) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error = error as? NSError, error.code != NSURLErrorCancelled {
            failure = error
        }
        finish(error: nil)
    }

    private func finish(error: Error?) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        lock.unlock()
        if let error { failure = error }
        task?.cancel()
        session?.invalidateAndCancel()
        semaphore.signal()
    }
}


private final class HTTPResultBox: @unchecked Sendable {
    var value: (Data?, HTTPURLResponse?, Error?)?
}
