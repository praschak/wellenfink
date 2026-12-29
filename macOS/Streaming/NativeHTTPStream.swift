import AudioToolbox
import Foundation

final class BoundedDataChannel: @unchecked Sendable {
    private let capacity: Int
    private let condition = NSCondition()
    private var chunks: [Data] = []
    private var index = 0
    private var bytes = 0
    private var closed = false
    private var failure: Error?

    init(capacity: Int = 2 * 1024 * 1024) {
        precondition(capacity > 0)
        self.capacity = capacity
    }

    func push(_ data: Data) -> Bool {
        guard !data.isEmpty else { return true }
        condition.lock()
        defer { condition.unlock() }
        var offset = 0
        while offset < data.count {
            while bytes == capacity && !closed {
                condition.wait()
            }
            guard !closed else { return false }
            let count = min(capacity - bytes, data.count - offset)
            chunks.append(data.subdata(in: offset..<(offset + count)))
            bytes += count
            offset += count
            condition.signal()
        }
        return true
    }

    func pop() throws -> Data? {
        condition.lock()
        defer { condition.unlock() }
        while index == chunks.count && !closed {
            condition.wait()
        }
        if index < chunks.count {
            let result = chunks[index]
            bytes -= result.count
            index += 1
            if index > 64 {
                chunks.removeFirst(index)
                index = 0
            }
            condition.signal()
            return result
        }
        if let failure { throw failure }
        return nil
    }

    func close(error: Error? = nil) {
        condition.lock()
        if !closed {
            closed = true
            failure = error
        }
        condition.broadcast()
        condition.unlock()
    }
}

struct NativeStreamResponse {
    let contentType: String?
    let metadataInterval: Int?
    let stationName: String?
    let stationDescription: String?
    let fileTypeHint: AudioFileTypeID
}

final class NativeHTTPConnection: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let channel = BoundedDataChannel()
    private let responseLock = NSLock()
    private let closeLock = NSLock()
    private var storedResponse: NativeStreamResponse?
    private var didClose = false
    private var session: URLSession!
    private var task: URLSessionDataTask!

    var response: NativeStreamResponse? {
        responseLock.lock()
        defer { responseLock.unlock() }
        return storedResponse
    }

    init(url: URL, configuration: URLSessionConfiguration = .ephemeral) {
        super.init()
        let request = NSMutableURLRequest(url: url)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue("1", forHTTPHeaderField: "Icy-MetaData")
        request.setValue("audio/mpeg,audio/aac,audio/aacp,*/*;q=0.1", forHTTPHeaderField: "Accept")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 20
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        task = session.dataTask(with: request as URLRequest)
    }

    func start() {
        task.resume()
    }

    func read() throws -> Data? {
        try channel.pop()
    }

    func close() {
        closeLock.lock()
        guard !didClose else {
            closeLock.unlock()
            return
        }
        didClose = true
        closeLock.unlock()
        channel.close()
        task.cancel()
        session.invalidateAndCancel()
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        do {
            guard let response = response as? HTTPURLResponse else {
                throw NativeHTTPError.notHTTP
            }
            guard (200..<300).contains(response.statusCode) else {
                throw NativeHTTPError.badStatus(response.statusCode)
            }
            let interval = try Self.metadataInterval(response)
            let contentType = Self.header("Content-Type", response)?
                .split(separator: ";").first?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            let hint: AudioFileTypeID
            switch contentType {
            case "audio/mpeg", "audio/mp3", "audio/x-mp3":
                hint = kAudioFileMP3Type
            case "audio/aac", "audio/aacp", "audio/x-aac":
                hint = kAudioFileAAC_ADTSType
            default:
                hint = 0
            }
            let value = NativeStreamResponse(
                contentType: contentType,
                metadataInterval: interval,
                stationName: Self.header("icy-name", response),
                stationDescription: Self.header("icy-description", response),
                fileTypeHint: hint
            )
            responseLock.lock()
            storedResponse = value
            responseLock.unlock()
            completionHandler(.allow)
        } catch {
            channel.close(error: error)
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        _ = channel.push(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error = error as? NSError, error.code == NSURLErrorCancelled {
            channel.close()
        } else {
            channel.close(error: error)
        }
    }

    private static func header(_ name: String, _ response: HTTPURLResponse) -> String? {
        for (key, value) in response.allHeaderFields {
            if String(describing: key).caseInsensitiveCompare(name) == .orderedSame {
                return String(describing: value)
            }
        }
        return nil
    }

    private static func metadataInterval(_ response: HTTPURLResponse) throws -> Int? {
        guard let value = header("icy-metaint", response) else { return nil }
        guard let interval = Int(value), interval >= 0, interval <= 1_048_576 else {
            throw NativeHTTPError.invalidMetadataInterval
        }
        return interval == 0 ? nil : interval
    }
}

enum NativeHTTPError: LocalizedError {
    case notHTTP
    case badStatus(Int)
    case invalidMetadataInterval

    var errorDescription: String? {
        switch self {
        case .notHTTP: return "The station did not return an HTTP response."
        case .badStatus(let status): return "The station returned HTTP status \(status)."
        case .invalidMetadataInterval: return "The station supplied an invalid ICY metadata interval."
        }
    }
}
