import Foundation
import ImageIO

struct FLACMetadata {
    var title: String?
    var summary: String?
    var artist: String?
    var album: String?
    var track: String?
    var artwork: Data?
    var artworkMIME: String?
    var warning: String?
}

struct FlacEncodedStream {
    let magicCookie: Data
    let packetData: Data
    let packets: [Data]
    let pcmFrameCount: Int

    var nativeFLACData: Data {
        fileData(metadata: nil)
    }

    func fileData(metadata: FLACMetadata?) -> Data {
        var cookie = magicCookie
        let blocks = FlacEncoder().metadataBlocks(metadata)
        if !blocks.isEmpty { cookie[0] &= 0x7f }
        return Data("fLaC".utf8) + cookie + blocks + packetData
    }
}

enum FlacEncoderError: LocalizedError {
    case invalidInput

    var errorDescription: String? {
        "Expected interleaved signed 24-bit stereo PCM with at least one complete frame."
    }
}

final class FlacEncoder {
    let blockSize: Int

    init(blockSize: Int = 4096) {
        precondition((16...65535).contains(blockSize))
        self.blockSize = blockSize
    }

    func encode(pcm: Data, frameCount: Int, sampleOffset: Int = 0, fixedBlockSize: Bool = false) throws -> FlacEncodedStream {
        guard frameCount > 0, pcm.count == frameCount * 6,
              sampleOffset >= 0, sampleOffset <= Int.max - frameCount else {
            throw FlacEncoderError.invalidInput
        }
        var packets: [Data] = []
        var packetData = Data()
        var firstSample = 0
        while firstSample < frameCount {
            let endSample = min(firstSample + blockSize, frameCount)
            let frame = makeFrame(
                pcm: pcm, start: firstSample, end: endSample,
                sampleOffset: sampleOffset, fixedBlockSize: fixedBlockSize
            )
            packets.append(frame)
            packetData.append(frame)
            firstSample = endSample
        }
        return FlacEncodedStream(
            magicCookie: makeStreamInfo(totalSamples: frameCount),
            packetData: packetData,
            packets: packets,
            pcmFrameCount: frameCount
        )
    }

    func metadataData(_ metadata: FLACMetadata?) -> Data {
        metadataBlocks(metadata)
    }

    func metadataBlocks(_ metadata: FLACMetadata?, oggPictureComment: Bool = false) -> Data {
        guard let metadata else { return Data() }
        let artwork = metadata.artwork
        let hasArtwork = artwork != nil && metadata.artworkMIME != nil && artwork!.count <= 0xffffff - 64
        var comment = Data()
        let vendor = Data("Wellenfink".utf8)
        comment.appendLittleEndian(UInt32(vendor.count))
        comment.append(vendor)
        var fields: [Data] = []
        for (name, value) in [
            ("TITLE", metadata.title), ("DESCRIPTION", metadata.summary), ("ARTIST", metadata.artist),
            ("ALBUM", metadata.album), ("TRACKNUMBER", metadata.track),
        ] {
            guard let value, !value.isEmpty, value.utf8.count <= 1_048_576 else { continue }
            fields.append(Data("\(name)=\(value)".utf8))
        }
        if oggPictureComment, let summary = metadata.summary, !summary.isEmpty {
            // Some Ogg readers expose only COMMENT in the description field.
            fields.append(Data("COMMENT=\(summary)".utf8))
        }
        var picture = Data()
        if hasArtwork, let artwork, let mime = metadata.artworkMIME {
            picture.appendBigEndian(UInt32(3))
            let mimeData = Data(mime.utf8)
            picture.appendBigEndian(UInt32(mimeData.count))
            picture.append(mimeData)
            picture.appendBigEndian(UInt32(0))
            let properties = artworkProperties(artwork)
            picture.appendBigEndian(properties.width)
            picture.appendBigEndian(properties.height)
            picture.appendBigEndian(properties.depth)
            picture.appendBigEndian(UInt32(0))
            picture.appendBigEndian(UInt32(artwork.count))
            picture.append(artwork)
            if oggPictureComment {
                // Some Ogg players only inspect the Vorbis comment packet for covers.
                fields.append(Data("METADATA_BLOCK_PICTURE=\(picture.base64EncodedString())".utf8))
            }
        }
        comment.appendLittleEndian(UInt32(fields.count))
        for field in fields {
            comment.appendLittleEndian(UInt32(field.count))
            comment.append(field)
        }
        var output = metadataBlock(type: 4, payload: comment, last: !hasArtwork)
        if hasArtwork { output.append(metadataBlock(type: 6, payload: picture, last: true)) }
        return output
    }

    private func artworkProperties(_ data: Data) -> (width: UInt32, height: UInt32, depth: UInt32) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            return (0, 0, 0)
        }
        func integer(_ key: CFString) -> UInt32 {
            guard let number = properties[key] as? NSNumber,
                  number.int64Value > 0, number.int64Value <= Int64(UInt32.max) else { return 0 }
            return number.uint32Value
        }
        return (
            integer(kCGImagePropertyPixelWidth), integer(kCGImagePropertyPixelHeight),
            integer(kCGImagePropertyDepth)
        )
    }

    private func metadataBlock(type: UInt8, payload: Data, last: Bool) -> Data {
        var output = Data([type | (last ? 0x80 : 0)])
        output.append(UInt8((payload.count >> 16) & 0xff))
        output.append(UInt8((payload.count >> 8) & 0xff))
        output.append(UInt8(payload.count & 0xff))
        output.append(payload)
        return output
    }

    func streamInfo(totalSamples: Int = 0) -> Data {
        precondition(totalSamples >= 0)
        return makeStreamInfo(totalSamples: totalSamples)
    }

    private func makeStreamInfo(totalSamples: Int) -> Data {
        var data = Data([0x80, 0x00, 0x00, 0x22])
        data.appendBigEndian(UInt16(blockSize))
        data.appendBigEndian(UInt16(blockSize))
        data.append(contentsOf: [0, 0, 0])
        data.append(contentsOf: [0, 0, 0])
        let sampleRate: UInt64 = 44100
        let channelsMinusOne: UInt64 = 1
        let bitsPerSampleMinusOne: UInt64 = 23
        let packed = (sampleRate << 44)
            | (channelsMinusOne << 41)
            | (bitsPerSampleMinusOne << 36)
            | UInt64(totalSamples)
        data.appendBigEndian(packed)
        data.append(contentsOf: repeatElement(0, count: 16))
        return data
    }

    private func makeFrame(pcm: Data, start: Int, end: Int, sampleOffset: Int, fixedBlockSize: Bool) -> Data {
        let count = end - start
        var frame = Data([0xff, fixedBlockSize ? 0xf8 : 0xf9, 0x79, 0x1c])
        let codedNumber = fixedBlockSize ? (sampleOffset + start) / blockSize : sampleOffset + start
        frame.appendUTF8(UInt64(codedNumber))
        frame.appendBigEndian(UInt16(count - 1))
        frame.append(crc8(frame))
        let headerSize = frame.count
        frame.count += count * 6 + 2
        pcm.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
            frame.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
                for channel in 0..<2 {
                    var position = headerSize + channel * (1 + count * 3)
                    dst[position] = 2
                    position += 1
                    for sample in start..<end {
                        let offset = sample * 6 + channel * 3
                        dst[position] = src[offset + 2]
                        dst[position + 1] = src[offset + 1]
                        dst[position + 2] = src[offset]
                        position += 3
                    }
                }
            }
        }
        frame.appendBigEndian(crc16(frame))
        return frame
    }

    private func crc8(_ data: Data) -> UInt8 {
        var crc: UInt8 = 0
        for byte in data {
            crc ^= byte
            for _ in 0..<8 {
                crc = (crc & 0x80) != 0 ? (crc << 1) ^ 0x07 : crc << 1
            }
        }
        return crc
    }

    private static let crcTable: [UInt16] = (0..<256).map { index in
        var crc = UInt16(index) << 8
        for _ in 0..<8 {
            crc = (crc & 0x8000) != 0 ? (crc << 1) ^ 0x8005 : crc << 1
        }
        return crc
    }

    private func crc16(_ data: Data) -> UInt16 {
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var crc: UInt16 = 0
            for byte in bytes {
                crc = (crc << 8) ^ Self.crcTable[Int(crc >> 8) ^ Int(byte)]
            }
            return crc
        }
    }
}

private extension Data {
    mutating func appendBigEndian(_ value: UInt16) {
        append(UInt8((value >> 8) & 0xff))
        append(UInt8(value & 0xff))
    }

    mutating func appendBigEndian(_ value: UInt32) {
        append(UInt8((value >> 24) & 0xff))
        append(UInt8((value >> 16) & 0xff))
        append(UInt8((value >> 8) & 0xff))
        append(UInt8(value & 0xff))
    }

    mutating func appendBigEndian(_ value: UInt64) {
        append(UInt8((value >> 56) & 0xff))
        append(UInt8((value >> 48) & 0xff))
        append(UInt8((value >> 40) & 0xff))
        append(UInt8((value >> 32) & 0xff))
        append(UInt8((value >> 24) & 0xff))
        append(UInt8((value >> 16) & 0xff))
        append(UInt8((value >> 8) & 0xff))
        append(UInt8(value & 0xff))
    }

    mutating func appendLittleEndian(_ value: UInt32) {
        append(UInt8(value & 0xff))
        append(UInt8((value >> 8) & 0xff))
        append(UInt8((value >> 16) & 0xff))
        append(UInt8((value >> 24) & 0xff))
    }

    mutating func appendUTF8(_ value: UInt64) {
        if value < 0x80 {
            append(UInt8(value))
            return
        }
        let significantBits = 64 - value.leadingZeroBitCount
        let count = (significantBits + 3) / 5
        let firstBits = 7 - count
        let firstMask = (1 << firstBits) - 1
        let prefix = UInt8((0xff << (8 - count)) & 0xff)
        let firstPayload = (value >> ((count - 1) * 6)) & UInt64(firstMask)
        append(UInt8(prefix | UInt8(firstPayload)))
        for index in stride(from: count - 2, through: 0, by: -1) {
            let payload = (value >> (index * 6)) & 0x3f
            append(UInt8(0x80 | payload))
        }
    }
}
