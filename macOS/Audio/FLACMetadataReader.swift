import Foundation

struct NativeFLACMetadataReader {
    static func read(from url: URL) -> FLACMetadata {
        var metadata = FLACMetadata()
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            guard try readExact(handle, count: 4) == Data("fLaC".utf8) else { return metadata }
            var position = 4
            for _ in 0..<128 {
                let header = try readExact(handle, count: 4)
                let type = header[0] & 0x7f
                let last = header[0] & 0x80 != 0
                let length = Int(header[1]) << 16 | Int(header[2]) << 8 | Int(header[3])
                position += 4
                if type == 4 && length <= 1024 * 1024 {
                    try readComment(try readExact(handle, count: length), into: &metadata)
                } else if (type == 6 || type == 7) && length <= 16 * 1024 * 1024 + 64 * 1024 {
                    try readPicture(try readExact(handle, count: length), into: &metadata)
                } else {
                    try handle.seek(toOffset: UInt64(position + length))
                }
                position += length
                if last { break }
            }
        } catch {
            metadata.warning = "Some FLAC metadata could not be read and was skipped."
        }
        return metadata
    }

    private static func readExact(_ handle: FileHandle, count: Int) throws -> Data {
        guard let data = try handle.read(upToCount: count), data.count == count else {
            throw NativeFileError.conversionFailed
        }
        return data
    }

    private static func readComment(_ data: Data, into metadata: inout FLACMetadata) throws {
        guard let vendorLength = integer(data, at: 0, littleEndian: true) else { return }
        guard let fieldCount = integer(
            data, at: 4 + vendorLength, littleEndian: true
        ), fieldCount <= 4096 else { return }
        var offset = 8 + vendorLength
        for _ in 0..<fieldCount {
            guard let length = integer(data, at: offset, littleEndian: true) else { return }
            offset += 4
            guard offset <= data.count - length else { return }
            let field = data[offset..<(offset + length)]
            offset += length
            guard let separator = field.firstIndex(of: UInt8(ascii: "=")) else { continue }
            let name = String(decoding: field[..<separator], as: UTF8.self).uppercased()
            let value = String(decoding: field[field.index(after: separator)..<field.endIndex], as: UTF8.self)
            switch name {
            case "TITLE": metadata.title = metadata.title ?? value
            case "ARTIST": metadata.artist = metadata.artist ?? value
            case "ALBUM": metadata.album = metadata.album ?? value
            case "TRACKNUMBER": metadata.track = metadata.track ?? value
            default: break
            }
        }
    }

    private static func readPicture(_ data: Data, into metadata: inout FLACMetadata) throws {
        guard let pictureType = integer(data, at: 0),
              let mimeLength = integer(data, at: 4), mimeLength <= 64 else { return }
        var offset = 8 + mimeLength
        guard offset <= data.count else { return }
        guard let descriptionLength = integer(data, at: offset),
              descriptionLength <= 64 * 1024 else { return }
        offset += 4 + descriptionLength
        guard offset <= data.count - 20 else { return }
        offset += 20
        let imageLength = integer(data, at: offset - 4)
        guard let imageLength, imageLength > 0, imageLength <= 16 * 1024 * 1024,
              offset <= data.count - imageLength else { return }
        if pictureType == 3 || metadata.artwork == nil {
            let image = Data(data[offset..<(offset + imageLength)])
            guard let mime = mimeType(image) else { return }
            metadata.artwork = image
            metadata.artworkMIME = mime
        }
    }

    private static func integer(_ data: Data, at offset: Int, littleEndian: Bool = false) -> Int? {
        guard offset >= 0, offset <= data.count - 4 else { return nil }
        var value = UInt32(0)
        for index in 0..<4 {
            let byte = UInt32(data[data.startIndex + offset + index])
            value |= littleEndian ? byte << UInt32(index * 8) : byte << UInt32((3 - index) * 8)
        }
        return Int(value)
    }

    private static func mimeType(_ data: Data) -> String? {
        if data.starts(with: [0xff, 0xd8, 0xff]) { return "image/jpeg" }
        if data.starts(with: [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]) { return "image/png" }
        return nil
    }
}
