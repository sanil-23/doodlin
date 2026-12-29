import Foundation
import CryptoKit

/// What was open around the box when it was registered. URLs are hashed: they are only ever compared.
struct BoxContext: Codable, Equatable {
    var urlHash: String?
    var urlIsSpecific: Bool
    var title: String
}

/// Clues used to find a box again once the live reference is gone. Never holds the box's contents.
struct Fingerprint: Codable {
    var role: String
    var identifier: String?
    var domId: String?
    var placeholder: String?
    var label: String?
    var path: [Int]
    var relX: Double
    var relY: Double
}

struct Box: Codable {
    var id: String
    var name: String
    var bundleId: String
    var appName: String
    var context: BoxContext
    var fingerprint: Fingerprint
    var lastUsed: Date?

    /// True when nothing visible to us changes between chats, so we cannot tell them apart.
    var contextIsWeak: Bool {
        !context.urlIsSpecific && (context.title.isEmpty || context.title == appName)
    }
}

struct Device: Codable {
    var name: String
    var tokenHash: String
}

func sha256(_ s: String) -> String {
    SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
}

func randomToken() -> String {
    SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).map { String(format: "%02x", $0) }.joined() }
}

/// Saved boxes and paired devices. Thread-safe.
final class Store {
    private struct File: Codable {
        var boxes: [Box] = []; var devices: [Device] = []
        var shotKey: String?, askedToSeeScreen: Bool?   // optional, so files from older versions still open
    }
    private var file = File()
    private let lock = NSLock()
    private let url: URL

    init(directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        url = directory.appendingPathComponent("inputter.json")
        if FileManager.default.fileExists(atPath: url.path) {
            file = try JSONDecoder().decode(File.self, from: Data(contentsOf: url))
        }
    }

    private func change(_ body: (inout File) -> Void) {
        lock.lock(); defer { lock.unlock() }
        body(&file)
        do {
            try JSONEncoder().encode(file).write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch { NSLog("Doodlin: could not save: \(error)") }
    }

    var boxes: [Box] { lock.lock(); defer { lock.unlock() }; return file.boxes }
    var devices: [Device] { lock.lock(); defer { lock.unlock() }; return file.devices }
    var shotKey: String? {
        get { lock.lock(); defer { lock.unlock() }; return file.shotKey }
        set { change { $0.shotKey = newValue } }
    }
    var askedToSeeScreen: Bool {
        get { lock.lock(); defer { lock.unlock() }; return file.askedToSeeScreen ?? false }
        set { change { $0.askedToSeeScreen = newValue } }
    }
    /// Most recently used first; never-used boxes keep the order they were saved in.
    var recentBoxes: [Box] {
        boxes.enumerated().sorted {
            let a = $0.element.lastUsed ?? .distantPast, b = $1.element.lastUsed ?? .distantPast
            return a == b ? $0.offset < $1.offset : a > b
        }.map(\.element)
    }
    func box(_ id: String) -> Box? { boxes.first { $0.id == id } }
    func add(_ box: Box) { change { $0.boxes.append(box) } }
    func update(_ box: Box) {
        change { f in if let i = f.boxes.firstIndex(where: { $0.id == box.id }) { f.boxes[i] = box } }
    }
    func remove(_ id: String) { change { $0.boxes.removeAll { $0.id == id } } }
    func add(_ device: Device) { change { $0.devices.append(device) } }
    func forgetDevices() { change { $0.devices = [] } }
    func isPaired(token: String) -> Bool {
        let hash = sha256(token)
        return devices.contains { $0.tokenHash == hash }
    }
}

/// One short-lived, single-use code at a time; five wrong tries cancel it.
final class Pairing {
    private let lock = NSLock()
    private var code: String?
    private var expires = Date.distantPast
    private var tries = 0

    func start(fixed: String? = nil) -> String {
        lock.lock(); defer { lock.unlock() }
        let c = fixed ?? String(format: "%06d", Int.random(in: 0..<1_000_000))
        code = c; expires = Date().addingTimeInterval(300); tries = 0
        return c
    }

    func redeem(_ attempt: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let c = code, Date() < expires else { code = nil; return false }
        if attempt == c { code = nil; return true }
        tries += 1
        if tries >= 5 { code = nil }
        return false
    }
}
