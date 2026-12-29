import Foundation

enum ICYEvent {
    case audio(Data)
    case title(String)
}

struct ICYChunk {
    let audio: Data
    let titles: [String]
    let events: [ICYEvent]
}

final class ICYStreamSplitter {
    private let interval: Int
    private var audioRemaining: Int
    private var metadata: Data?
    private var metadataRemaining = 0

    init(metadataInterval: Int?) {
        interval = metadataInterval ?? 0
        audioRemaining = interval
    }

    func reset() {
        audioRemaining = interval
        metadata = nil
        metadataRemaining = 0
    }

    func process(_ input: Data) -> ICYChunk {
        guard interval > 0, !input.isEmpty else {
            return ICYChunk(audio: input, titles: [], events: input.isEmpty ? [] : [.audio(input)])
        }
        var audio = Data()
        var titles: [String] = []
        var events: [ICYEvent] = []
        var offset = input.startIndex
        while offset < input.endIndex {
            if audioRemaining > 0 {
                let count = min(audioRemaining, input.endIndex - offset)
                let segment = Data(input[offset..<(offset + count)])
                audio.append(segment)
                events.append(.audio(segment))
                audioRemaining -= count
                offset += count
                continue
            }

            if metadata == nil {
                let length = Int(input[offset]) * 16
                offset += 1
                guard length > 0 else {
                    audioRemaining = interval
                    continue
                }
                metadata = Data()
                metadataRemaining = length
            }

            let count = min(metadataRemaining, input.endIndex - offset)
            metadata!.append(input[offset..<(offset + count)])
            metadataRemaining -= count
            offset += count
            if metadataRemaining == 0 {
                if let data = metadata, let title = Self.parseTitle(data) {
                    titles.append(title)
                    events.append(.title(title))
                }
                metadata = nil
                audioRemaining = interval
            }
        }
        return ICYChunk(audio: audio, titles: titles, events: events)
    }

    private static func parseTitle(_ data: Data) -> String? {
        guard let range = data.range(of: Data("StreamTitle=".utf8)) else {
            return nil
        }
        var valueData = data.suffix(from: range.upperBound)
        while valueData.first?.isWhitespace == true {
            valueData = valueData.dropFirst()
        }
        guard let first = valueData.first else { return nil }
        if first == 0x27 || first == 0x22 {
            valueData = valueData.dropFirst()
            valueData = valueData.prefix { $0 != first }
        } else {
            valueData = valueData.prefix { $0 != 0x3b }
        }
        let value: String
        if let utf8 = String(data: valueData, encoding: .utf8) {
            value = utf8
        } else if let latin = String(data: valueData, encoding: .isoLatin1) {
            value = latin
        } else {
            value = String(decoding: valueData, as: UTF8.self)
        }
        let sanitized = value.components(separatedBy: .controlCharacters).joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return sanitized.isEmpty ? nil : sanitized
    }
}

private extension UInt8 {
    var isWhitespace: Bool { self == 0x20 || self == 0x09 }
}
