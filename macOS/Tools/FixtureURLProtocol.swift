import Foundation

final class FixtureURLProtocolState: @unchecked Sendable {
    static let shared = FixtureURLProtocolState()
    private let lock = NSLock()
    private var data = Data()
    private var metadataInterval = "16"
    private var requestedICYHeader = false
    private var holdOpen = false
    private var holdAfterFirst = false
    private var requestCount = 0

    func configure(data: Data, metadataInterval: String, holdOpen: Bool = false, holdAfterFirst: Bool = false) {
        lock.lock()
        self.data = data
        self.metadataInterval = metadataInterval
        self.holdOpen = holdOpen
        self.holdAfterFirst = holdAfterFirst
        requestCount = 0
        requestedICYHeader = false
        lock.unlock()
    }

    func snapshot() -> (Data, String, Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (data, metadataInterval, holdOpen)
    }

    func record(request: URLRequest) {
        lock.lock()
        requestedICYHeader = request.value(forHTTPHeaderField: "Icy-MetaData") == "1"
        requestCount += 1
        if holdAfterFirst && requestCount > 1 { holdOpen = true }
        lock.unlock()
    }

    func requestedICY() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return requestedICYHeader
    }

    var requests: Int {
        lock.lock()
        defer { lock.unlock() }
        return requestCount
    }
}

final class FixtureURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "fixture.invalid"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        FixtureURLProtocolState.shared.record(request: request)
        let (data, interval, holdOpen) = FixtureURLProtocolState.shared.snapshot()
        DispatchQueue.global().async {
            let response = HTTPURLResponse(
                url: self.request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: [
                    "Content-Type": "audio/mpeg",
                    "icy-metaint": interval,
                    "icy-name": "Fixture",
                ]
            )!
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            for offset in stride(from: 0, to: data.count, by: 7) {
                self.client?.urlProtocol(
                    self, didLoad: data.subdata(in: offset..<min(offset + 7, data.count))
                )
            }
            if !holdOpen { self.client?.urlProtocolDidFinishLoading(self) }
        }
    }

    override func stopLoading() {}
}
