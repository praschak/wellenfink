import Foundation

final class ICYWriter {
    private let interval: Int
    private var remaining: Int
    private var lastTitle: String?

    init(interval: Int = 16_384) {
        precondition(interval > 0)
        self.interval = interval
        remaining = interval
    }

    func write(_ input: Data, title: String?) -> Data {
        var output = Data()
        var offset = input.startIndex
        while offset < input.endIndex {
            let count = min(remaining, input.endIndex - offset)
            output.append(input[offset..<(offset + count)])
            offset += count
            remaining -= count
            if remaining == 0 {
                if lastTitle == title {
                    output.append(0)
                } else {
                    output.append(metadata(title: title))
                }
                lastTitle = title
                remaining = interval
            }
        }
        return output
    }

    private func metadata(title: String?) -> Data {
        var payload = Data("StreamTitle='".utf8)
        if let title {
            let sanitized = title.components(separatedBy: .controlCharacters).joined()
                .replacingOccurrences(of: "'", with: " ")
            payload.append(Data(String(sanitized.prefix(256)).utf8))
        }
        payload.append(Data("';".utf8))
        payload.append(Data(repeating: 0, count: (16 - payload.count % 16) % 16))
        var output = Data([UInt8(payload.count / 16)])
        output.append(payload)
        return output
    }
}
