import AppKit
import UniformTypeIdentifiers

/// Resolves a process to the icon of the .app bundle its executable lives in
/// (helpers inside Foo.app get Foo's icon). Bare binaries and daemons get the
/// generic unix-executable icon. Icons are cached per bundle/executable path.
@MainActor
final class IconCache {
    static let shared = IconCache()

    private var cache: [String: NSImage] = [:]
    private let iconSize = NSSize(width: 16, height: 16)
    private lazy var generic: NSImage = {
        let img = NSWorkspace.shared.icon(for: .unixExecutable)
        img.size = iconSize
        return img
    }()

    func icon(forPath path: String) -> NSImage {
        guard !path.isEmpty else { return generic }

        // "/Applications/Foo.app/Contents/MacOS/helper" → "/Applications/Foo.app"
        let key: String
        if let range = path.range(of: ".app/") {
            key = String(path[..<range.upperBound].dropLast())
        } else {
            key = path
        }

        if let cached = cache[key] { return cached }
        let img = key.hasSuffix(".app") ? NSWorkspace.shared.icon(forFile: key) : generic
        img.size = iconSize
        cache[key] = img
        return img
    }
}
