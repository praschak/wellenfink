import AudioToolbox
import AVFoundation
import Foundation

final class NativeFileReader {
    private let decoder: NativeAudioFileDecoder

    var totalSourceFrames: Int64 { decoder.totalSourceFrames }
    var totalOutputFrames: Int64 { decoder.totalOutputFrames }
    var sourceSampleRate: Double { decoder.sourceSampleRate }

    init(url: URL) throws {
        decoder = try NativeAudioFileDecoder(url: url)
    }

    func read(maximumFrames: Int = 8192) throws -> [Float]? {
        try decoder.read(maximumFrames: maximumFrames)
    }

    static func metadata(for url: URL) -> FLACMetadata {
        let semaphore = DispatchSemaphore(value: 0)
        let box = MetadataBox()
        Task.detached(priority: .userInitiated) {
            var metadata = audioFileMetadata(for: url)
            do {
                let items = try await AVURLAsset(url: url).load(.metadata)
                for item in items {
                    let value = try? await item.load(.value)
                    if let key = item.commonKey {
                        switch key {
                        case .commonKeyTitle: metadata.title = text(value) ?? metadata.title
                        case .commonKeyArtist: metadata.artist = text(value) ?? metadata.artist
                        case .commonKeyAlbumName: metadata.album = text(value) ?? metadata.album
                        case .commonKeyArtwork:
                            if let artwork = value as? Data {
                                metadata.artwork = artwork
                                metadata.artworkMIME = artworkMIME(artwork)
                            }
                            if metadata.artwork != nil && metadata.artworkMIME == nil {
                                metadata.warning = "Unsupported artwork was skipped."
                            }
                        default: break
                        }
                    }
                    switch item.identifier {
                    case .iTunesMetadataTrackNumber, .id3MetadataTrackNumber, .quickTimeUserDataTrack:
                        metadata.track = text(value) ?? trackNumber(value) ?? metadata.track
                    default: break
                    }
                }
            } catch {
                metadata.warning = "Some metadata could not be read and was skipped."
            }
            if let artwork = metadata.artwork, artwork.count > 0xffffff - 64 {
                metadata.artwork = nil
                metadata.artworkMIME = nil
                metadata.warning = "The artwork is too large for a FLAC picture block and was skipped."
            }
            box.metadata = metadata
            semaphore.signal()
        }
        guard semaphore.wait(timeout: .now() + 10) == .success else {
            return FLACMetadata(warning: "Metadata reading timed out. Only audio was converted.")
        }
        return box.metadata
    }

    private static func audioFileMetadata(for url: URL) -> FLACMetadata {
        var result = FLACMetadata()
        var file: AudioFileID?
        guard AudioFileOpenURL(url as CFURL, .readPermission, 0, &file) == noErr, let file else {
            return result
        }
        defer { AudioFileClose(file) }
        var info: Unmanaged<CFDictionary>?
        var size = UInt32(MemoryLayout<Unmanaged<CFDictionary>>.size)
        if AudioFileGetProperty(file, kAudioFilePropertyInfoDictionary, &size, &info) == noErr, let info {
            let dictionary = info.takeRetainedValue() as NSDictionary
            result.title = text(dictionary["title"])
            result.artist = text(dictionary["artist"])
            result.album = text(dictionary["album"])
            result.track = text(dictionary["track number"])
        }
        var artwork: Unmanaged<CFData>?
        size = UInt32(MemoryLayout<Unmanaged<CFData>>.size)
        if AudioFileGetProperty(file, kAudioFilePropertyAlbumArtwork, &size, &artwork) == noErr, let artwork {
            result.artwork = artwork.takeRetainedValue() as Data
            result.artworkMIME = artworkMIME(result.artwork)
            if result.artworkMIME == nil { result.warning = "Unsupported artwork was skipped." }
        }
        let flac = NativeFLACMetadataReader.read(from: url)
        result.title = result.title ?? flac.title
        result.artist = result.artist ?? flac.artist
        result.album = result.album ?? flac.album
        result.track = result.track ?? flac.track
        result.artwork = result.artwork ?? flac.artwork
        result.artworkMIME = result.artworkMIME ?? flac.artworkMIME
        result.warning = result.warning ?? flac.warning
        return result
    }

    private static func text(_ value: Any?) -> String? {
        if let value = value as? String { return value }
        if let value = value as? NSNumber { return value.stringValue }
        return nil
    }

    private static func trackNumber(_ value: Any?) -> String? {
        guard let data = value as? Data, data.count >= 4 else { return nil }
        let start = data.startIndex
        let track = (UInt16(data[start + 2]) << 8) | UInt16(data[start + 3])
        return track > 0 ? String(track) : nil
    }

    private static func artworkMIME(_ data: Data?) -> String? {
        guard let data else { return nil }
        if data.starts(with: [0xff, 0xd8, 0xff]) { return "image/jpeg" }
        if data.starts(with: [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]) { return "image/png" }
        return nil
    }
}

enum NativeFileError: LocalizedError {
    case unsupportedFormat
    case conversionFailed
    case openFailed(OSStatus)
    case readFailed(OSStatus)
    case converterFailed(OSStatus)

    var errorDescription: String? {
        switch self {
        case .unsupportedFormat: return "The selected audio format is not supported natively."
        case .conversionFailed: return "The native audio conversion failed."
        case .openFailed(let status): return "The audio file could not be opened natively (status \(status))."
        case .readFailed(let status): return "The audio file could not be decoded natively (status \(status))."
        case .converterFailed(let status): return "The native audio converter failed (status \(status))."
        }
    }
}


private final class MetadataBox: @unchecked Sendable {
    var metadata = FLACMetadata()
}
