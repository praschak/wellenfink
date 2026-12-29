import SwiftUI
import ImageIO

// StationInfo stores metadata-free JPEGs up to 384 px. Use one decoded image
// at every display size, including the very first frame after a view is rebuilt.
// NSCache synchronizes access from the launch prefetch and the main actor.
final class SleeveCache: @unchecked Sendable {
    static let shared = SleeveCache()
    private let cache = NSCache<NSData, CGImage>()

    init() {
        cache.totalCostLimit = 16 * 1024 * 1024
        cache.countLimit = 128
    }

    func artwork(_ bytes: Data) -> CGImage? {
        let key = bytes as NSData
        if let image = cache.object(forKey: key) { return image }
        guard bytes.count <= 42_000,
              let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: 384
              ] as CFDictionary) else { return nil }
        cache.setObject(image, forKey: key, cost: image.bytesPerRow * image.height + bytes.count)
        return image
    }
}

struct StationPrint: View, Equatable {
    let seed: String
    let artwork: Data?
    let size: CGFloat
    @Environment(\.displayScale) private var scale
    private static let prints = NSCache<NSString, NSImage>()

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.seed == rhs.seed && lhs.artwork == rhs.artwork && lhs.size == rhs.size
    }

    var body: some View {
        Group {
            if let cover = artwork.flatMap(SleeveCache.shared.artwork) {
                Image(decorative: cover, scale: scale).resizable().scaledToFill()
            } else {
                Image(nsImage: Self.printImage(seed, size: size, scale: scale)).resizable()
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.105, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: size * 0.105, style: .continuous)
            .strokeBorder(.primary.opacity(0.09), lineWidth: 0.5))
        .shadow(color: .black.opacity(size > 100 ? 0.13 : 0.08), radius: size * 0.045, y: size * 0.024)
        .accessibilityHidden(true)
    }

    private static func printImage(_ seed: String, size: CGFloat, scale: CGFloat) -> NSImage {
        let palette = seed.utf8.reduce(UInt32(0)) { ($0 &* 31) &+ UInt32($1) } % 3
        let key = "\(palette)-\(size)-\(scale)" as NSString
        if let image = prints.object(forKey: key) { return image }
        let colors: [(UInt32, UInt32)] = [(0x172337, 0xffb580), (0x093b41, 0x98e3c9), (0x35233f, 0xdec1fc)]
        func color(_ code: UInt32) -> Color {
            Color(.sRGB, red: Double(code >> 16) / 255, green: Double((code >> 8) & 255) / 255,
                  blue: Double(code & 255) / 255, opacity: 1)
        }
        let pair = colors[Int(palette)]
        let ink = color(pair.0), paper = color(pair.1)
        let cuts = size <= 64 ? 3 : 10
        let graphic = Canvas { context, bounds in
            let w = bounds.width
            context.fill(Path(CGRect(origin: .zero, size: bounds)), with: .color(ink))
            context.fill(Path(ellipseIn: CGRect(x: 0.17*w, y: 0.105*w, width: 0.66*w, height: 0.66*w)), with: .color(paper))
            for i in 0..<cuts {
                let t = CGFloat(i) / CGFloat(cuts - 1)
                let y = (0.47 + t * 0.265) * w
                let h = (size <= 64 ? 0.043 : 0.006 + 0.016*t) * w
                context.fill(Path(CGRect(x: 0, y: y, width: w, height: h)), with: .color(ink))
            }
            for y in [0.795, 0.835] as [CGFloat] {
                context.fill(Path(CGRect(x: 0, y: y*w, width: w, height: max(1/scale, w*0.007))), with: .color(paper))
            }
        }.frame(width: size, height: size)
        let renderer = ImageRenderer(content: graphic)
        renderer.scale = scale
        let image = renderer.nsImage ?? NSImage()
        prints.countLimit = 48
        prints.setObject(image, forKey: key)
        return image
    }
}

enum RadioGlyph: CaseIterable {
    case idle, active, warning

    @MainActor static let images: [Self: NSImage] = Dictionary(uniqueKeysWithValues: allCases.map { state in
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
            guard let c = NSGraphicsContext.current?.cgContext else { return false }
            c.setFillColor(NSColor.black.cgColor)
            c.setStrokeColor(NSColor.black.cgColor)
            c.setLineWidth(1.45)
            let disc = CGRect(x: 2.5, y: 3, width: 13, height: 13)
            if state == .idle { c.strokeEllipse(in: disc) } else { c.fillEllipse(in: disc) }
            if state == .warning {
                c.clear(CGRect(x: 8, y: 8, width: 2, height: 6))
                c.clear(CGRect(x: 8, y: 5, width: 2, height: 1.8))
            } else {
                for y in [3, 5.8, 8.6] as [CGFloat] { c.clear(CGRect(x: 0, y: y, width: 18, height: 1.3)) }
                c.fill(CGRect(x: 1, y: 1.5, width: 16, height: 1.3))
            }
            return true
        }
        image.isTemplate = true
        return (state, image)
    })
}
