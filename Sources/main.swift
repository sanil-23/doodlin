import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreImage.CIFilterBuiltins

func argument(_ name: String) -> String? {
    let a = CommandLine.arguments
    guard let i = a.firstIndex(of: name), i + 1 < a.count else { return nil }
    return a[i + 1]
}

/// Shortcuts offered for taking a screenshot. "off" is saved when none is wanted.
struct ShotKey {
    let id: String, name: String, letter: String, code: Int, carbon: Int, flags: NSEvent.ModifierFlags
    static let all = [
        ShotKey(id: "opt-d", name: "Option + D", letter: "d", code: kVK_ANSI_D, carbon: optionKey, flags: .option),
        ShotKey(id: "opt-s", name: "Option + S", letter: "s", code: kVK_ANSI_S, carbon: optionKey, flags: .option),
        ShotKey(id: "ctrl-opt-d", name: "Control + Option + D", letter: "d", code: kVK_ANSI_D, carbon: controlKey | optionKey,
                flags: [.control, .option]),
    ]
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let port = UInt16(argument("--port") ?? "") ?? 4747
    private var store: Store!
    private var engine: Engine!
    private var server: Server?
    private let pairing = Pairing()
    private var status: NSStatusItem!
    private var pairWindow: NSWindow?
    private var hotKeys: [EventHotKeyRef?] = []
    private var shotHotKey: EventHotKeyRef?
    private var capturing: Process?
    private let inbox = Inbox()
    private var openedEarly: [URL] = []   // files that arrived before we finished starting

    func applicationDidFinishLaunching(_ n: Notification) {
        let dir = argument("--data").map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Inputter")
        do {
            store = try Store(directory: dir)
            engine = Engine(store: store, diagnostics: dir.appendingPathComponent("last-failed-register.txt"))
            server = try Server(port: port, isPaired: { [store] in store!.isPaired(token: $0) }, onFailure: { e in
                DispatchQueue.main.async { self.fatal("Doodlin couldn't use port \(self.port).", e) }
            }, handler: { [weak self] in self?.handle($0, $1) })
        } catch { return fatal("Doodlin couldn't start.", "\(error)") }
        if let code = argument("--pair-code") { _ = pairing.start(fixed: code) }

        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let icon = Bundle.main.url(forResource: "menubar", withExtension: "svg").flatMap { NSImage(contentsOf: $0) }
            ?? NSImage(systemSymbolName: "square.and.pencil", accessibilityDescription: nil)
        icon?.size = NSSize(width: 18, height: 18)
        icon?.isTemplate = true   // black or white to suit the menu bar
        icon?.accessibilityDescription = "Doodlin"
        status.button?.image = icon
        let menu = NSMenu()
        menu.delegate = self
        status.menu = menu
        installHotKeys()
        if !openedEarly.isEmpty { application(NSApp, open: openedEarly) }

        if !Engine.trusted { askForPermission() }
    }

    private func fatal(_ title: String, _ detail: String) {
        alert(title, detail)
        NSApp.terminate(nil)
    }

    private func alert(_ title: String, _ detail: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = detail
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
    }

    @objc private func askForPermission() {
        AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
    }

    // MARK: Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func add(_ title: String, _ action: Selector?, _ key: String = "") -> NSMenuItem {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
            i.target = self
            menu.addItem(i)
            return i
        }
        if !Engine.trusted {
            _ = add("Allow Accessibility access…", #selector(askForPermission))
            menu.addItem(.separator())
        }
        let r = add("Register selected box", #selector(registerFromMenu), "i")
        r.keyEquivalentModifierMask = [.control, .option, .command]
        let s = add("Screenshot to tablet", #selector(takeScreenshot), shotKey?.letter ?? "")
        s.keyEquivalentModifierMask = shotKey?.flags ?? []
        let p = add("Send copied image to tablet", #selector(sendCopiedImage), "d")
        p.keyEquivalentModifierMask = [.control, .option, .command]
        let keys = NSMenu()
        for (id, name) in ShotKey.all.map({ ($0.id, $0.name) }) + [("off", "None")] {
            let i = NSMenuItem(title: name, action: #selector(chooseShotKey(_:)), keyEquivalent: "")
            i.target = self
            i.representedObject = id
            i.state = id == shotKey?.id ?? "off" ? .on : .off
            keys.addItem(i)
        }
        add("Screenshot shortcut", nil).submenu = keys
        let boxes = store.boxes
        if !boxes.isEmpty {
            let sub = NSMenu()
            for b in boxes {
                let i = NSMenuItem(title: "Remove “\(b.name)”", action: #selector(removeBox(_:)), keyEquivalent: "")
                i.target = self
                i.representedObject = b.id
                sub.addItem(i)
            }
            add("Saved boxes (\(boxes.count))", nil).submenu = sub
        }
        menu.addItem(.separator())
        _ = add("Pair a tablet or phone…", #selector(pair))
        _ = add("Open board on this Mac", #selector(openHere))
        if !store.devices.isEmpty {
            _ = add("Forget all devices (\(store.devices.count))", #selector(forgetDevices))
        }
        menu.addItem(.separator())
        _ = add("Quit Doodlin", #selector(quit), "q")
    }

    @objc private func quit() { NSApp.terminate(nil) }
    @objc private func forgetDevices() { store.forgetDevices() }
    @objc private func removeBox(_ i: NSMenuItem) {
        guard let id = i.representedObject as? String else { return }
        engine.queue.async { self.engine.forget(id) }
    }

    private func installHotKeys() {
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var key = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &key)
            let id = key.id
            DispatchQueue.main.async {
                switch id {
                case 2: delegate.sendCopiedImage()
                case 3: delegate.takeScreenshot()
                default: delegate.registerFromMenu()
                }
            }
            return noErr
        }, 1, &type, nil, nil)
        for (id, key) in [(1, kVK_ANSI_I), (2, kVK_ANSI_D)] {
            var ref: EventHotKeyRef?
            RegisterEventHotKey(UInt32(key), UInt32(controlKey | optionKey | cmdKey),
                                EventHotKeyID(signature: 0x494E5054, id: UInt32(id)), GetApplicationEventTarget(), 0, &ref)
            hotKeys.append(ref)
        }
        _ = installShotKey()
    }

    private var shotKey: ShotKey? { let id = store.shotKey ?? "opt-d"; return ShotKey.all.first { $0.id == id } }

    private func installShotKey() -> Bool {
        if let old = shotHotKey { UnregisterEventHotKey(old); shotHotKey = nil }
        guard let k = shotKey else { return true }
        return RegisterEventHotKey(UInt32(k.code), UInt32(k.carbon), EventHotKeyID(signature: 0x494E5054, id: 3),
                                   GetApplicationEventTarget(), 0, &shotHotKey) == noErr
    }

    @objc private func chooseShotKey(_ i: NSMenuItem) {
        store.shotKey = i.representedObject as? String
        if !installShotKey() { alert("That shortcut is taken", "Another app is using it. Choose a different one in the Doodlin menu.") }
    }

    // MARK: Images for the tablet

    /// The Mac's own capture: drag over an area, Space for a window, Esc to cancel. The clipboard is left alone.
    @objc func takeScreenshot() {
        guard capturing == nil else { return }
        guard !store.devices.isEmpty else {
            return alert("Nothing is paired yet", "Choose “Pair a tablet or phone…” in the Doodlin menu, then take the screenshot again.")
        }
        guard CGPreflightScreenCaptureAccess() else { return askToSeeScreen() }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("doodlin-\(UUID().uuidString).png")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        p.arguments = ["-i", "-o", "-t", "png", file.path]
        p.terminationHandler = { [weak self] _ in
            let taken = FileManager.default.fileExists(atPath: file.path)   // no file: cancelled
            let image = Inbox.read(file)
            try? FileManager.default.removeItem(at: file)
            DispatchQueue.main.async {
                self?.capturing = nil
                if let image { self?.put([image]) }
                else if taken { self?.alert("Couldn't read the screenshot", "Try taking it again.") }
            }
        }
        do { try p.run(); capturing = p } catch { alert("Couldn't take a screenshot", error.localizedDescription) }
    }

    /// macOS shows its own question only once, so after that we point to the setting ourselves.
    private func askToSeeScreen() {
        if !store.askedToSeeScreen {
            store.askedToSeeScreen = true
            if CGRequestScreenCaptureAccess() { takeScreenshot() }
            return
        }
        let a = NSAlert()
        a.messageText = "Allow Doodlin to take screenshots"
        a.informativeText = "Turn on Doodlin in System Settings > Privacy & Security > Screen & System Audio Recording. If it is already on, quit Doodlin and open it again."
        a.addButton(withTitle: "Open Settings")
        a.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        if a.runModal() == .alertFirstButtonReturn {
            _ = CGRequestScreenCaptureAccess()   // makes sure Doodlin is in the list
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
        }
    }

    @objc func sendCopiedImage() {
        let images = Inbox.copied()
        guard !images.isEmpty else {
            return alert("No image copied", "Copy an image first. To send part of the screen, choose “Screenshot to tablet” in the Doodlin menu.")
        }
        put(images)
    }

    /// "Open With > Doodlin", or `open -g -a Doodlin picture.png` from any tool on this Mac.
    func application(_ application: NSApplication, open urls: [URL]) {
        guard store != nil else { openedEarly += urls; return }
        openedEarly = []
        let files = urls.filter(\.isFileURL), images = files.compactMap(Inbox.read)
        if images.count < files.count { alert("Couldn't open \(files.count == 1 ? "that file" : "some files")", "Doodlin can only send images to your tablet.") }
        if !images.isEmpty { put(images) }
    }

    private func put(_ images: [(type: String, data: Data)]) {
        guard !store.devices.isEmpty else {
            return alert("Nothing is paired yet", "Choose “Pair a tablet or phone…” in the Doodlin menu, then send the image again.")
        }
        images.forEach(inbox.add)
        // A short note beside the icon, since nothing else on the Mac shows that it worked.
        status.length = NSStatusItem.variableLength
        status.button?.imagePosition = .imageLeading
        status.button?.title = inbox.pageIsOpen ? " Sent to tablet" : " Open Doodlin on your tablet"
        noteEnds?.cancel()
        let end = DispatchWorkItem { [status] in
            status?.button?.title = ""
            status?.button?.imagePosition = .imageOnly
            status?.length = NSStatusItem.squareLength
        }
        noteEnds = end
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: end)
    }
    private var noteEnds: DispatchWorkItem?

    @objc func registerFromMenu() {
        guard Engine.trusted else { return askForPermission() }
        let previous = NSWorkspace.shared.frontmostApplication
        engine.queue.async {
            do {
                var (box, element) = try self.engine.capture()
                DispatchQueue.main.async {
                    let a = NSAlert()
                    a.messageText = "Save this input box"
                    a.informativeText = "It will appear on your tablet under this name."
                    let field = NSTextField(string: box.name)
                    field.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
                    a.accessoryView = field
                    a.addButton(withTitle: "Save")
                    a.addButton(withTitle: "Cancel")
                    a.window.initialFirstResponder = field
                    NSApp.activate(ignoringOtherApps: true)
                    if a.runModal() == .alertFirstButtonReturn {
                        let name = field.stringValue.trimmingCharacters(in: .whitespaces)
                        if !name.isEmpty { box.name = name }
                        let final = box
                        self.engine.queue.async { self.engine.save(final, element) }
                    }
                    previous?.activate()
                }
            } catch {
                let m = (error as? InputError)?.message ?? "\(error)"
                DispatchQueue.main.async { self.alert("Couldn't save this box", m); previous?.activate() }
            }
        }
    }

    // MARK: Pairing

    @objc private func openHere() {
        NSWorkspace.shared.open(URL(string: "http://localhost:\(port)/#pair=\(pairing.start())")!)
    }

    @objc private func pair() {
        guard let ip = localAddress() else {
            return alert("No Wi-Fi address", "Connect this Mac to the same Wi-Fi as your tablet, then try again.")
        }
        let code = pairing.start(), base = "http://\(ip):\(port)"
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data("\(base)/#pair=\(code)".utf8)
        let image = NSImage(size: NSSize(width: 220, height: 220))
        if let ci = filter.outputImage?.transformed(by: .init(scaleX: 8, y: 8)) { image.addRepresentation(NSCIImageRep(ciImage: ci)) }
        let qr = NSImageView(image: image)
        qr.imageScaling = .scaleProportionallyUpOrDown
        qr.widthAnchor.constraint(equalToConstant: 220).isActive = true
        qr.heightAnchor.constraint(equalToConstant: 220).isActive = true
        func label(_ s: String, _ font: NSFont) -> NSTextField {
            let l = NSTextField(wrappingLabelWithString: s)
            l.font = font
            l.alignment = .center
            l.widthAnchor.constraint(lessThanOrEqualToConstant: 280).isActive = true
            return l
        }
        let stack = NSStackView(views: [
            label("Scan with your tablet or phone", .boldSystemFont(ofSize: 15)), qr,
            label("Or open \(base) and enter", .systemFont(ofSize: 13)),
            label(code, .monospacedDigitSystemFont(ofSize: 30, weight: .semibold)),
            label("Works once, for 5 minutes. Use Wi-Fi you trust: the connection is not encrypted.", .systemFont(ofSize: 11)),
        ])
        stack.orientation = .vertical
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 24, bottom: 20, right: 24)
        let w = pairWindow ?? NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.title = "Pair a device"
        w.contentView = stack
        w.setContentSize(stack.fittingSize)
        w.center()
        pairWindow = w
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }

    // MARK: API

    /// Changes whenever the page does, so open tablets know to reload.
    private lazy var pageVersion: String = Bundle.main.url(forResource: "index", withExtension: "html")
        .flatMap { try? String(contentsOf: $0, encoding: .utf8) }.map { sha256($0) } ?? ""

    private func describe(_ b: Box) -> [String: Any] {
        ["id": b.id, "name": b.name, "app": b.appName, "weak": b.contextIsWeak,
         "used": b.lastUsed != nil]
    }

    private func handle(_ r: HTTPRequest, _ done: @escaping (HTTPResponse) -> Void) {
        func fail(_ e: Error) {
            let i = e as? InputError ?? InputError("failed", "\(e)")
            done(.json(["error": i.code, "message": i.message], status: 409))
        }
        let j = r.json
        switch (r.method, r.path) {
        case ("GET", "/"):
            guard let u = Bundle.main.url(forResource: "index", withExtension: "html"), let d = try? Data(contentsOf: u)
            else { return done(.json(["error": "missing_page"], status: 500)) }
            done(HTTPResponse(type: "text/html; charset=utf-8", body: d))

        case ("GET", "/icon.png"), ("GET", "/manifest.webmanifest"):
            guard let u = Bundle.main.resourceURL?.appendingPathComponent(String(r.path.dropFirst())), let d = try? Data(contentsOf: u)
            else { return done(.json(["error": "not_found"], status: 404)) }
            done(HTTPResponse(type: r.path == "/icon.png" ? "image/png" : "application/manifest+json", body: d))

        case ("POST", "/api/pair"):
            guard let code = j["code"] as? String, pairing.redeem(code) else {
                return done(.json(["error": "bad_code", "message": "That code is wrong or has expired."], status: 403))
            }
            let token = randomToken()
            store.add(Device(name: String((j["name"] as? String ?? "Device").prefix(40)), tokenHash: sha256(token)))
            DispatchQueue.main.async { self.pairWindow?.close() }
            done(.json(["token": token]))

        case ("GET", "/api/state"):
            done(.json(["boxes": store.recentBoxes.map(describe), "trusted": Engine.trusted, "locked": Engine.locked, "page": pageVersion,
                        "inbox": inbox.waiting()]))

        case ("GET", let path) where path.hasPrefix("/api/inbox/"):
            guard let i = inbox.item(String(path.dropFirst(11))) else { return done(.json(["error": "not_found"], status: 404)) }
            done(HTTPResponse(type: i.type, body: i.data))

        case ("POST", "/api/register"):
            engine.queue.async {
                do {
                    let (box, e) = try self.engine.capture()
                    self.engine.save(box, e)
                    done(.json(["box": self.describe(box)]))
                } catch { fail(error) }
            }

        case ("POST", "/api/box"):
            engine.queue.async {
                guard let id = j["id"] as? String, var b = self.store.box(id) else {
                    return fail(InputError("gone", "That box is no longer saved."))
                }
                if j["remove"] as? Bool == true { self.engine.forget(id); return done(.json(["ok": true])) }
                if let n = (j["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !n.isEmpty {
                    b.name = String(n.prefix(80))
                }
                self.store.update(b)
                done(.json(["box": self.describe(b)]))
            }

        case ("POST", "/api/send"):
            var image: Data?
            if let s = j["image"] as? String {
                guard let d = Data(base64Encoded: s), d.starts(with: [0x89, 0x50, 0x4E, 0x47]) else {
                    return fail(InputError("bad_image", "The drawing couldn't be read."))
                }
                image = d
            }
            var pages: [Data] = []
            if let list = j["pages"] as? [String] {
                pages = list.compactMap { Data(base64Encoded: $0) }
                guard pages.count == list.count, pages.count <= 100 else {
                    return fail(InputError("bad_image", "The drawing couldn't be read."))
                }
            }
            let request = Engine.Request(id: j["id"] as? String ?? "", text: j["text"] as? String ?? "", image: image,
                                         pdfPages: pages,
                                         enter: j["enter"] as? Bool ?? false,
                                         allowOtherContext: j["force"] as? Bool ?? false,
                                         remember: j["remember"] as? Bool ?? false,
                                         checkOnly: j["check"] as? Bool ?? false)
            engine.queue.async {
                do {
                    let o = try self.engine.send(request)
                    var reply: [String: Any] = ["ok": true, "seen": o.textSeen]
                    if let f = o.fileSeen { reply["attached"] = f }
                    if let e = o.entered { reply["entered"] = e }
                    done(.json(reply))
                } catch { fail(error) }
            }

        default: done(.json(["error": "not_found"], status: 404))
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
