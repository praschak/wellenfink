import Foundation

final class PacedFixtureState: @unchecked Sendable {
    static let shared = PacedFixtureState()
    private let lock = NSLock()
    private var data = Data()

    func configure(data: Data) {
        lock.lock()
        self.data = data
        lock.unlock()
    }

    func snapshot() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return data
    }
}

final class PacedFixtureURLProtocol: URLProtocol, @unchecked Sendable {
    private let queue = DispatchQueue(label: "ApolloLiveRadio.pacedFixture")
    private let lock = NSLock()
    private var stopped = false
    private var workItem: DispatchWorkItem?
    private var tick = 0
    private var started = DispatchTime.now()
    private var data = Data()

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "fixture.invalid"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        data = PacedFixtureState.shared.snapshot()
        started = DispatchTime.now()
        let response = HTTPURLResponse(
            url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "audio/mpeg", "icy-metaint": "0"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        schedule()
    }

    override func stopLoading() {
        lock.lock()
        stopped = true
        workItem?.cancel()
        lock.unlock()
    }

    private func schedule() {
        let item = DispatchWorkItem { [self] in sendNext() }
        lock.lock()
        workItem = item
        lock.unlock()
        queue.asyncAfter(deadline: started + .milliseconds(tick * 100), execute: item)
    }

    private func sendNext() {
        lock.lock()
        let stopped = stopped
        lock.unlock()
        guard !stopped else { return }
        let offset = tick * 1600
        if offset < data.count {
            let end = min(offset + 1600, data.count)
            client?.urlProtocol(self, didLoad: data.subdata(in: offset..<end))
        }
        if offset + 1600 < data.count {
            tick += 1
            schedule()
        }
    }
}
