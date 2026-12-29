import Foundation

final class OggFLACStream {
    private let serial: UInt32
    // One 100 ms stereo packet per page. STREAMINFO, FLAC frame numbers,
    // and Ogg granules must all agree on the same fixed block size.
    static let framesPerPage = 4_410
    private let flac = FlacEncoder(blockSize: OggFLACStream.framesPerPage)
    private var sequence: UInt32 = 2
    private var sampleOffset = 0
    let headers: Data

    init(serial: UInt32 = .random(in: UInt32.min...UInt32.max), stationName: String? = nil, info: StationInfo = StationInfo()) {
        self.serial = serial
        let art = info.artwork.flatMap { $0.count <= 42_000 ? $0 : nil }
        let metadata = FLACMetadata(title: stationName.map { String($0.unicodeScalars.prefix(160)) },
                                    summary: info.descriptionText, artwork: art, artworkMIME: "image/jpeg")
        let blocks = flac.metadataBlocks(metadata, oggPictureComment: true)
        var first = Data([0x7f])
        first.append(Data("FLAC".utf8))
        first.append(contentsOf: [1, 0])
        first.appendBigEndian16(art == nil ? 1 : 2)
        first.append(Data("fLaC".utf8))
        var streamInfo = flac.streamInfo()
        streamInfo[0] &= 0x7f
        first.append(streamInfo)
        var headers = Self.makePage(
            packet: first, lacing: Self.lacing(for: first.count), flags: 2,
            granule: 0, serial: serial, sequence: 0
        )
        // Ogg FLAC stores the comment and optional picture as separate header packets.
        var index = 0
        var page: UInt32 = 1
        while index < blocks.count {
            let length = Int(blocks[index + 1]) << 16 | Int(blocks[index + 2]) << 8 | Int(blocks[index + 3])
            let end = index + 4 + length
            let packet = blocks.subdata(in: index..<end)
            headers.append(Self.makePage(packet: packet, lacing: Self.lacing(for: packet.count), flags: 0,
                                         granule: 0, serial: serial, sequence: page))
            page += 1
            index = end
        }
        sequence = page
        self.headers = headers
    }

    func append(pcm: Data, frameCount: Int) throws -> Data {
        // A short block is legal only at the end of a finite stream.
        guard frameCount <= flac.blockSize, sampleOffset.isMultiple(of: flac.blockSize) else {
            throw FlacEncoderError.invalidInput
        }
        let encoded = try flac.encode(pcm: pcm, frameCount: frameCount, sampleOffset: sampleOffset, fixedBlockSize: true)
        let packet = encoded.packetData
        sampleOffset += frameCount
        defer { sequence &+= 1 }
        return Self.makePage(packet: packet, lacing: Self.lacing(for: packet.count), flags: 0,
                             granule: UInt64(sampleOffset), serial: serial, sequence: sequence)
    }

    func finish() -> Data {
        defer { sequence &+= 1 }
        return Self.makePage(
            packet: Data(), lacing: [], flags: 4,
            granule: UInt64(sampleOffset), serial: serial, sequence: sequence
        )
    }

    static func lacing(for count: Int) -> [UInt8] {
        var result: [UInt8] = []
        var remaining = count
        while remaining >= 255 {
            result.append(255)
            remaining -= 255
        }
        result.append(UInt8(remaining))
        return result
    }

    private static func makePage(
        packet: Data, lacing: [UInt8], flags: UInt8,
        granule: UInt64, serial: UInt32, sequence: UInt32
    ) -> Data {
        var page = Data("OggS".utf8)
        page.append(0)
        page.append(flags)
        page.appendLittleEndian(granule)
        page.appendLittleEndian(serial)
        page.appendLittleEndian(sequence)
        page.appendLittleEndian(UInt32(0))
        page.append(UInt8(lacing.count))
        page.append(contentsOf: lacing)
        page.append(packet)
        let checksum = crc32(page)
        page.replaceSubrange(22..<26, with: [
            UInt8(checksum & 0xff), UInt8((checksum >> 8) & 0xff),
            UInt8((checksum >> 16) & 0xff), UInt8((checksum >> 24) & 0xff),
        ])
        return page
    }

    private static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0
        for byte in data {
            crc ^= UInt32(byte) << 24
            for _ in 0..<8 {
                crc = (crc & 0x80000000) != 0 ? (crc << 1) ^ 0x04c11db7 : crc << 1
            }
        }
        return crc
    }
}

private extension Data {
    mutating func appendBigEndian16(_ value: UInt16) {
        append(UInt8((value >> 8) & 0xff))
        append(UInt8(value & 0xff))
    }

    mutating func appendLittleEndian(_ value: UInt32) {
        append(UInt8(value & 0xff))
        append(UInt8((value >> 8) & 0xff))
        append(UInt8((value >> 16) & 0xff))
        append(UInt8((value >> 24) & 0xff))
    }

    mutating func appendLittleEndian(_ value: UInt64) {
        for shift in stride(from: 0, through: 56, by: 8) {
            append(UInt8((value >> UInt64(shift)) & 0xff))
        }
    }
}
