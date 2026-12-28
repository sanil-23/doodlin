import AppKit
import ImageIO
import UniformTypeIdentifiers

/// Images on their way from this Mac to the page. Kept in memory only: each browser saves its own copy
/// when it collects one. Thread-safe.
final class Inbox {
    struct Item { let id: String, type: String, data: Data, added: Date }
    private let lock = NSLock()
    private var items: [Item] = []
    private var lastLook = Date.distantPast

    func add(_ image: (type: String, data: Data)) {
        lock.lock(); defer { lock.unlock() }
        items.append(Item(id: UUID().uuidString, type: image.type, data: image.data, added: Date()))
        items = items.suffix(10)
    }

    /// Called whenever a page checks in, so it also tells us that one is open.
    func waiting() -> [String] {
        lock.lock(); defer { lock.unlock() }
        lastLook = Date()
        items.removeAll { $0.added < Date().addingTimeInterval(-86_400) }
        return items.map(\.id)
    }

    func item(_ id: String) -> Item? { lock.lock(); defer { lock.unlock() }; return items.first { $0.id == id } }
    var pageIsOpen: Bool { lock.lock(); defer { lock.unlock() }; return lastLook > Date().addingTimeInterval(-10) }

    // MARK: Reading images

    private static let longest = 4000

    static func read(_ url: URL) -> (type: String, data: Data)? { (try? Data(contentsOf: url)).flatMap(read) }

    /// Redrawn upright at a sensible size, in a format every browser opens, without details such as where a photo was taken.
    static func read(_ data: Data) -> (type: String, data: Data)? {
        guard let image = bitmap(data) else { return nil }
        guard let png = encode(image, .png) else { return nil }
        let solid = [.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
        if png.count > 3_000_000, solid, let jpeg = encode(image, .jpeg), jpeg.count < png.count { return ("image/jpeg", jpeg) }
        return ("image/png", png)
    }

    private static func bitmap(_ data: Data) -> CGImage? {
        if let s = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(s) > 0,
           let i = CGImageSourceCreateThumbnailAtIndex(s, 0, [
               kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
               kCGImageSourceThumbnailMaxPixelSize: longest] as CFDictionary) { return i }
        // SVG and the like: no fixed size in dots, so draw at double size.
        guard let n = NSImage(data: data), n.size.width > 0, n.size.height > 0 else { return nil }
        let k = min(2, CGFloat(longest) / max(n.size.width, n.size.height))
        let w = max(1, Int(n.size.width * k)), h = max(1, Int(n.size.height * k))
        guard let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: false)
        n.draw(in: NSRect(x: 0, y: 0, width: w, height: h))
        NSGraphicsContext.restoreGraphicsState()
        return c.makeImage()
    }

    private static func encode(_ image: CGImage, _ type: UTType) -> Data? {
        let out = NSMutableData()
        guard let d = CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(d, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        return CGImageDestinationFinalize(d) ? out as Data : nil
    }

    /// Copied image files come first: Finder also puts their icons on the clipboard.
    static func copied(_ board: NSPasteboard = .general) -> [(type: String, data: Data)] {
        if let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            return urls.compactMap(read)
        }
        let types = (board.types ?? []).filter { UTType($0.rawValue)?.conforms(to: .image) == true }
        for t in types { if let i = board.data(forType: t).flatMap(read) { return [i] } }
        return []
    }
}
