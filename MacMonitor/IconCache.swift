import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Resolves a process to the icon of the .app bundle its executable lives in
/// (helpers inside Foo.app get Foo's icon). Bare binaries and daemons get the
/// generic unix-executable icon. Icons are cached per bundle/executable path.
///
/// What is cached is a plain bitmap at the size a row draws it. Handing
/// SwiftUI the `NSImage` from `NSWorkspace` instead made it go back to
/// IconServices for every icon on every frame it rendered, which was most of
/// the cost of having the popover open.
@MainActor
final class IconCache {
    static let shared = IconCache()

    static let pointSize: CGFloat = 16

    private struct Key: Hashable {
        let path: String
        let scale: CGFloat
    }

    private var cache: [Key: CGImage] = [:]

    /// - Parameter scale: pixels per point of the display being drawn to.
    func icon(forPath path: String, scale: CGFloat) -> CGImage? {
        // "/Applications/Foo.app/Contents/MacOS/helper" → "/Applications/Foo.app";
        // "" stands for everything that gets the generic icon.
        var bundle = ""
        if let range = path.range(of: ".app/") {
            bundle = String(path[..<range.upperBound].dropLast())
        }
        let key = Key(path: bundle, scale: scale)
        if let cached = cache[key] { return cached }

        let source = bundle.isEmpty
            ? NSWorkspace.shared.icon(for: .unixExecutable)
            : NSWorkspace.shared.icon(forFile: bundle)
        let image = Self.bitmap(of: source, scale: scale)
        cache[key] = image
        return image
    }

    private static func bitmap(of image: NSImage, scale: CGFloat) -> CGImage? {
        let pixels = Int((pointSize * scale).rounded())
        guard pixels > 0,
              let context = CGContext(
                data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        // Drawn as 16 points at the display's scale, not as that many
        // pixels: icons carry separate artwork for "16 pt @2x" and "32 pt",
        // and the first is the one meant for this size.
        context.scaleBy(x: scale, y: scale)
        image.draw(in: NSRect(x: 0, y: 0, width: pointSize, height: pointSize),
                   from: .zero, operation: .copy, fraction: 1)
        return context.makeImage()
    }
}

/// A process's (or its app's) icon at list-row size.
struct ProcessIcon: View {
    let path: String

    @Environment(\.displayScale) private var displayScale

    var body: some View {
        if let icon = IconCache.shared.icon(forPath: path, scale: displayScale) {
            Image(decorative: icon, scale: displayScale)
        } else {
            Color.clear.frame(width: IconCache.pointSize, height: IconCache.pointSize)
        }
    }
}
