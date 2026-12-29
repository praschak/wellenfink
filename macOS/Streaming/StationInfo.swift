import Foundation
import ImageIO
import UniformTypeIdentifiers

struct StationInfo: Codable, Hashable, Sendable {
    var summary: String?
    // Re-encoded JPEG without file metadata. A single FLAC picture fits on one Ogg page.
    var artwork: Data?

    var descriptionText: String? {
        guard let summary else { return nil }
        let text = summary.components(separatedBy: .controlCharacters).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : String(text.unicodeScalars.prefix(512))
    }

    static func jpeg(_ bytes: Data) -> Data? {
        guard bytes.count <= 8_388_608,
              let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              let type = CGImageSourceGetType(source) as String?,
              [UTType.png.identifier, UTType.jpeg.identifier].contains(type),
              let size = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = size[kCGImagePropertyPixelWidth] as? Int, let h = size[kCGImagePropertyPixelHeight] as? Int,
              (1...8192).contains(w), (1...8192).contains(h), w * h <= 32_000_000 else { return nil }
        for pixels in [384, 256, 160] {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: pixels
            ]
            let output = NSMutableData()
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
                  let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil)
            else { return nil }
            CGImageDestinationAddImage(destination, image,
                [kCGImageDestinationLossyCompressionQuality: 0.86] as CFDictionary)
            if CGImageDestinationFinalize(destination), output.length <= 42_000 { return output as Data }
        }
        return nil
    }
}
