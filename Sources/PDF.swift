import Foundation
import CoreGraphics
import ImageIO

/// Drawings too big for one image become a PDF file, which is then pasted like a file copied in Finder.
enum SketchPDF {
    static let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Inputter")

    static func write(_ pages: [Data]) throws -> URL {
        let bad = InputError("bad_image", "The drawing couldn't be turned into a PDF.")
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        clean()
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let url = folder.appendingPathComponent("Sketch \(f.string(from: Date())).pdf")
        guard let pdf = CGContext(url as CFURL, mediaBox: nil, nil) else { throw bad }
        for data in pages {
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw bad }
            var box = CGRect(x: 0, y: 0, width: 595, height: 595 * CGFloat(image.height) / CGFloat(image.width))
            pdf.beginPage(mediaBox: &box)
            pdf.draw(image, in: box)
            pdf.endPage()
        }
        pdf.closePDF()
        guard fm.fileExists(atPath: url.path) else { throw bad }
        return url
    }

    /// The app may still be reading a file just after it is pasted, so they are kept for a day.
    static func clean() {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.creationDateKey])) ?? []
        for u in files where u.pathExtension == "pdf" {
            if let d = try? u.resourceValues(forKeys: [.creationDateKey]).creationDate, d < Date().addingTimeInterval(-86400) {
                try? fm.removeItem(at: u)
            }
        }
    }
}
