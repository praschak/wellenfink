import AudioToolbox
import AVFoundation
import Foundation

@main
struct MetadataProbe {
    static func main() async throws {
        guard CommandLine.arguments.count > 1 else { exit(2) }
        let items = try await AVURLAsset(
            url: URL(fileURLWithPath: CommandLine.arguments[1])
        ).load(.metadata)
        for item in items {
            let value = try? await item.load(.value)
            let description = value as? Data
            print("identifier=\(String(describing: item.identifier)) key=\(String(describing: item.key)) common=\(String(describing: item.commonKey)) value=\(description.map { "Data(\($0.count))" } ?? String(describing: value))")
        }
        let url = URL(fileURLWithPath: CommandLine.arguments[1])
        var file: AudioFileID?
        guard AudioFileOpenURL(url as CFURL, .readPermission, 0, &file) == noErr, let file else { return }
        defer { AudioFileClose(file) }
        var info: Unmanaged<CFDictionary>?
        var size = UInt32(MemoryLayout<Unmanaged<CFDictionary>>.size)
        if AudioFileGetProperty(file, kAudioFilePropertyInfoDictionary, &size, &info) == noErr, let info {
            print("AudioFile info: \(info.takeRetainedValue())")
        }
        var artwork: Unmanaged<CFData>?
        size = UInt32(MemoryLayout<Unmanaged<CFData>>.size)
        if AudioFileGetProperty(file, kAudioFilePropertyAlbumArtwork, &size, &artwork) == noErr, let artwork {
            print("AudioFile artwork: \(CFDataGetLength(artwork.takeRetainedValue())) bytes")
        }
    }
}
