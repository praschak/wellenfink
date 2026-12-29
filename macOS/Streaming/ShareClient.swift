import Foundation
import Network

final class ShareClient: @unchecked Sendable {
    let id: UUID
    let route: StationRoute
    private let connection: NWConnection
    private let timeline: PlaybackTimeline
    private let onClose: (UUID, Bool, Int64) -> Void
    private let queue = DispatchQueue(label: "ApolloLiveRadio.share.client")
    private var encoder: OggFLACStream?
    private let onTitle: @Sendable (String?) -> Void
    private var lastTitle: String?
    private let icy: ICYWriter?
    private var cursor: Int64 = 0
    private var burstRemaining = 0
    private var priming = StreamPriming()
    private var pendingBytes = 0
    private var clippedSamples: Int64 = 0
    private var active = true
    private var nextSend = DispatchTime.now()

    init(
        id: UUID, route: StationRoute, connection: NWConnection, timeline: PlaybackTimeline,
        icyRequested: Bool, onTitle: @escaping @Sendable (String?) -> Void,
        onClose: @escaping (UUID, Bool, Int64) -> Void
    ) {
        self.id = id
        self.route = route
        self.onTitle = onTitle
        self.connection = connection
        self.timeline = timeline
        self.onClose = onClose
        icy = icyRequested ? ICYWriter() : nil
    }

    func start(metadata: StationRoute, base: String) {
        queue.async {
            guard self.active else { return }
            let encoder = OggFLACStream(stationName: metadata.displayName, info: metadata.info)
            self.encoder = encoder
            self.cursor = max(0, self.timeline.publishedFrames - 15 * 44_100)
            // Detect a listener leaving while the first model window is buffering.
            self.connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak client = self] _, _, _, _ in
                client?.stop()
            }
            let response = metadata.headers(icy: self.icy != nil, base: base)
            self.send(Data(response.utf8))
            let headers = self.icy?.write(encoder.headers, title: nil) ?? encoder.headers
            self.send(headers)
            self.tick()
        }
    }

    func stop(dropped: Bool = false) {
        queue.async {
            self.close(dropped: dropped)
        }
    }

    private func tick() {
        guard active else { return }
        do {
            if !priming.started {
                let available = try timeline.availableSharedFrames(from: cursor)
                burstRemaining = priming.begin(available: available, now: .now())
            }
            if burstRemaining > 0 {
                while burstRemaining > 0 && active {
                    let before = cursor
                    try writeNext()
                    if cursor == before { break }
                }
            } else if priming.started {
                try writeNext()
            }
        } catch {
            close(dropped: true)
            return
        }
        // Pace against a monotonic clock so encoding time cannot accumulate as drift.
        let now = DispatchTime.now()
        nextSend = nextSend + .milliseconds(100)
        if nextSend < now || cursor >= timeline.publishedFrames { nextSend = now + .milliseconds(100) }
        queue.asyncAfter(deadline: nextSend) { self.tick() }
    }

    private func writeNext() throws {
        let count = OggFLACStream.framesPerPage
        guard let encoder, let read = try timeline.readShared(start: cursor, maximumFrames: count),
              read.samples.count == count * 2 else { return }
        if read.title != lastTitle {
            lastTitle = read.title
            onTitle(read.title)
        }
        let pcm = PCM24Encoder.encode(interleaved: read.samples)
        clippedSamples += Int64(pcm.clippedSamples)
        var data = try encoder.append(pcm: pcm.data, frameCount: pcm.frameCount)
        if let icy { data = icy.write(data, title: read.title) }
        send(data)
        cursor += Int64(pcm.frameCount)
        burstRemaining = max(0, burstRemaining - pcm.frameCount)
    }

    private func send(_ data: Data) {
        guard active, !data.isEmpty else { return }
        guard pendingBytes + data.count <= 2 * 1024 * 1024 else {
            close(dropped: true)
            return
        }
        let byteCount = data.count
        pendingBytes += byteCount
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            self.queue.async {
                self.pendingBytes = max(0, self.pendingBytes - byteCount)
                if error != nil { self.close(dropped: true) }
            }
        })
    }

    private func close(dropped: Bool) {
        guard active else { return }
        active = false
        connection.cancel()
        onClose(id, dropped, clippedSamples)
    }
}

/// Inference produces five seconds at a time. Allow the second window to
/// arrive before a cold burst, with a bounded wait for slow sources.
struct StreamPriming {
    private var deadline: DispatchTime?
    private(set) var started = false

    mutating func begin(available: Int64, now: DispatchTime) -> Int {
        guard !started, available >= OggFLACStream.framesPerPage else { return 0 }
        let limit = deadline ?? now + .seconds(4)
        deadline = limit
        guard available >= 10 * 44_100 || now >= limit else { return 0 }
        started = true
        return available >= 15 * 44_100 ? 5 * 44_100 : 2 * 44_100
    }
}
