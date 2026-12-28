import AppKit
import ApplicationServices
import Carbon.HIToolbox

struct InputError: Error {
    var code: String
    var message: String
    init(_ code: String, _ message: String) { self.code = code; self.message = message }
}

/// Registers boxes, finds them again and pastes into them. Call only on `queue`.
final class Engine {
    let queue = DispatchQueue(label: "inputter.engine")
    private let store: Store
    private var live: [String: AXUIElement] = [:]
    private let terminals: Set<String> = ["com.apple.Terminal", "com.googlecode.iterm2",
                                          "com.mitchellh.ghostty", "dev.warp.Warp-Stable", "net.kovidgoyal.kitty"]

    private let diagnostics: URL

    init(store: Store, diagnostics: URL) { self.store = store; self.diagnostics = diagnostics }

    static var trusted: Bool { AXIsProcessTrusted() }
    static var locked: Bool {
        (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
    }

    private func requireReady() throws {
        guard Self.trusted else {
            throw InputError("no_permission", "Doodlin needs Accessibility permission on the Mac.")
        }
        guard !Self.locked else { throw InputError("locked", "The Mac is locked.") }
    }

    private func poll(_ seconds: Double, every: Double = 0.05, _ test: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        repeat { if test() { return true }; Thread.sleep(forTimeInterval: every) } while Date() < end
        return test()
    }

    /// NSWorkspace can be out of date off the main thread, so ask macOS directly first.
    private static func frontmost() -> NSRunningApplication? {
        var pid: pid_t = 0
        if let e = AX.element(AXUIElementCreateSystemWide(), kAXFocusedApplicationAttribute),
           AXUIElementGetPid(e, &pid) == .success, let a = NSRunningApplication(processIdentifier: pid) { return a }
        return DispatchQueue.main.sync { NSWorkspace.shared.frontmostApplication }
    }

    // MARK: Register

    /// Captures the input box that has focus right now. Nothing is saved until `save`.
    func capture() throws -> (Box, AXUIElement) {
        try requireReady()
        guard let app = Self.frontmost(), let bundle = app.bundleIdentifier,
              app.processIdentifier != getpid() else {
            throw InputError("no_box", "Click into an input box on the Mac first.")
        }
        let axApp = AX.app(app.processIdentifier)
        var found: AXUIElement?
        let look = { () -> Bool in
            guard let e = AX.element(axApp, kAXFocusedUIElementAttribute),
                  AX.isSecure(e) || AX.isTextInput(e) else { return false }
            found = e
            return true
        }
        let appName = app.localizedName ?? bundle
        if !poll(1.0, every: 0.1, look) {
            // Chromium-based apps listen for this one, and wait about two seconds before acting on it.
            // Left on: turning it off restarts that wait.
            AX.set(axApp, "AXEnhancedUserInterface", true)
            if !poll(5, every: 0.2, look) { found = inputInFrontWindow(axApp, appName) }
        }
        guard let e = found else {
            throw InputError("no_box", "No input box is selected in \(appName), or \(appName) does not reveal it.")
        }
        guard !AX.isSecure(e) else { throw InputError("secure", "Password boxes can't be saved.") }
        let context = AX.context(of: e)
        let detail = String(context.title.prefix(40))
        let name = detail.isEmpty || detail == appName ? appName : "\(appName) – \(detail)"
        return (Box(id: UUID().uuidString, name: name, bundleId: bundle, appName: appName,
                    context: context, fingerprint: AX.fingerprint(e)), e)
    }

    /// The focused text input in the front window, or the only one there. Notes what it saw, never any contents.
    private func inputInFrontWindow(_ axApp: AXUIElement, _ appName: String) -> AXUIElement? {
        let focusedRole = AX.element(axApp, kAXFocusedUIElementAttribute).flatMap(AX.role) ?? "none"
        var inputs: [AXUIElement] = [], nodes = 0, roles: [String: Int] = [:]
        let window = AX.element(axApp, kAXFocusedWindowAttribute) ?? AX.elements(axApp, kAXWindowsAttribute).first
        if let window {
            AX.walk(window) { e, role, _ in
                nodes += 1; roles[role, default: 0] += 1
                if [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole].contains(role), !AX.isSecure(e),
                   (AX.frame(e)?.width ?? 0) > 40 { inputs.append(e) }
                return true
            }
        }
        let focused = inputs.filter { AX.raw($0, kAXFocusedAttribute) as? Bool == true }
        let note = "\(Date()) \(appName): window \(window != nil), focused role \(focusedRole), \(nodes) nodes, "
            + "\(inputs.count) inputs, \(focused.count) focused, roles \(roles)\n"
        try? note.write(to: diagnostics, atomically: true, encoding: .utf8)
        return focused.first ?? (inputs.count == 1 ? inputs[0] : nil)
    }

    func save(_ box: Box, _ element: AXUIElement) {
        live[box.id] = element
        store.add(box)
    }

    func forget(_ id: String) { live[id] = nil; store.remove(id) }

    // MARK: Find

    private func contextMatches(_ box: Box, _ e: AXUIElement, isLive: Bool) -> Bool {
        let now = AX.context(of: e), was = box.context
        if was.urlIsSpecific { return now.urlHash == was.urlHash }
        if now.urlIsSpecific { return false }
        // Terminal titles change with every command, so a live reference is the better evidence.
        if isLive && terminals.contains(box.bundleId) { return true }
        return now.title == was.title
    }

    private func liveElement(_ box: Box, pid: pid_t) -> AXUIElement? {
        guard let e = live[box.id] else { return nil }
        var owner: pid_t = 0
        guard AXUIElementGetPid(e, &owner) == .success, owner == pid,
              AX.role(e) == box.fingerprint.role, AX.window(of: e) != nil else {
            live[box.id] = nil
            return nil
        }
        return e
    }

    private func score(_ f: Fingerprint, _ s: Fingerprint) -> Int {
        func same(_ a: String?, _ b: String?) -> Bool { a != nil && a == b }
        var n = 0
        if same(f.identifier, s.identifier) { n += 5 }
        if same(f.domId, s.domId) { n += 5 }
        if same(f.placeholder, s.placeholder) { n += 4 }
        if same(f.label, s.label) { n += 4 }
        if f.path == s.path { n += 3 }
        if abs(f.relX - s.relX) < 0.08 && abs(f.relY - s.relY) < 0.08 { n += 2 }
        return n
    }

    private func search(_ box: Box, _ axApp: AXUIElement) throws -> AXUIElement {
        var hits: [(score: Int, element: AXUIElement)] = []
        for w in AX.elements(axApp, kAXWindowsAttribute) {
            AX.walk(w) { e, role, path in
                if role == box.fingerprint.role, !AX.isSecure(e), AX.isTextInput(e) {
                    var n = self.score(AX.fingerprint(e, path: path, window: w), box.fingerprint)
                    if n > 0, self.contextMatches(box, e, isLive: false) { n += 4 }
                    hits.append((n, e))
                }
                return true
            }
        }
        hits.sort { $0.score > $1.score }
        guard let best = hits.first, best.score >= 5 else {
            throw InputError("not_found", "Couldn't find “\(box.name)” in \(box.appName). Open it, or register it again.")
        }
        if hits.count > 1, hits[1].score == best.score {
            throw InputError("ambiguous", "Two boxes in \(box.appName) look like “\(box.name)”. Register it again.")
        }
        return best.element
    }

    /// In browsers, brings back the saved tab by its title.
    private func openSavedTab(_ box: Box, _ axApp: AXUIElement) -> Bool {
        guard box.context.urlIsSpecific, !box.context.title.isEmpty else { return false }
        var tabs: [AXUIElement] = []
        for w in AX.elements(axApp, kAXWindowsAttribute) {
            AX.walk(w, limit: 3000) { e, role, _ in
                if role == kAXRadioButtonRole, AX.string(e, kAXSubroleAttribute) == "AXTabButton",
                   let t = AX.string(e, kAXTitleAttribute) ?? AX.string(e, kAXDescriptionAttribute),
                   AX.cleanTitle(t).hasPrefix(box.context.title) { tabs.append(e) }
                return true
            }
        }
        guard tabs.count == 1 else { return false }
        guard AXUIElementPerformAction(tabs[0], kAXPressAction as CFString) == .success else { return false }
        Thread.sleep(forTimeInterval: 0.5)
        return true
    }

    private func find(_ box: Box, pid: pid_t, _ axApp: AXUIElement) throws -> (AXUIElement, Bool) {
        if let e = liveElement(box, pid: pid) {
            if isOpen(e, axApp) { return (e, true) }
            live[box.id] = nil
        }
        // A freshly started Electron app needs a moment to publish its contents.
        do { return (try search(box, axApp), false) } catch let first as InputError where first.code == "not_found" {
            AX.set(axApp, "AXEnhancedUserInterface", true)
            for _ in 0..<5 {
                Thread.sleep(forTimeInterval: 1)
                if let e = try? search(box, axApp) { return (e, false) }
            }
            return (try search(box, axApp), false)
        }
    }

    // MARK: Send

    struct Request {
        var id: String
        var text: String
        var image: Data?
        var pdfPages: [Data]   // used instead of `image` when the drawing is too big for one
        var enter: Bool
        var allowOtherContext: Bool
        var remember: Bool
        var checkOnly: Bool   // find and select the box, but paste nothing
    }

    /// macOS keeps answering for boxes in closed windows, so check the window is really there.
    private func isOpen(_ e: AXUIElement, _ axApp: AXUIElement) -> Bool {
        guard let w = AX.window(of: e) else { return false }
        return AX.elements(axApp, kAXWindowsAttribute).contains { CFEqual($0, w) }
    }

    private func isFocused(_ e: AXUIElement, _ axApp: AXUIElement) -> Bool {
        guard AX.raw(axApp, kAXFrontmostAttribute) as? Bool == true,
              let f = AX.element(axApp, kAXFocusedUIElementAttribute) else { return false }
        return CFEqual(f, e) && isOpen(e, axApp)
    }

    private func focus(_ e: AXUIElement, _ axApp: AXUIElement, _ box: Box) throws {
        AX.set(axApp, kAXFrontmostAttribute, true)
        if let w = AX.window(of: e) {
            if AX.raw(w, kAXMinimizedAttribute) as? Bool == true { AX.set(w, kAXMinimizedAttribute, false) }
            AXUIElementPerformAction(w, kAXRaiseAction as CFString)
            AX.set(w, kAXMainAttribute, true)
        }
        _ = poll(1.5) { AX.raw(axApp, kAXFrontmostAttribute) as? Bool == true }
        AX.set(e, kAXFocusedAttribute, true)
        if poll(0.8, { isFocused(e, axApp) }) { return }

        // Some apps ignore the focus request. Click the box, but only if it is really what's under the pointer.
        if AX.raw(axApp, kAXFrontmostAttribute) as? Bool == true, let f = AX.frame(e), f.width > 4, f.height > 4 {
            let p = CGPoint(x: f.midX, y: f.midY)
            var hit: AXUIElement?
            if AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(p.x), Float(p.y), &hit) == .success,
               let h = hit, AX.chain(h).contains(where: { CFEqual($0, e) }) {
                let old = CGEvent(source: nil)?.location
                for type in [CGEventType.leftMouseDown, .leftMouseUp] {
                    CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: .left)?
                        .post(tap: .cghidEventTap)
                }
                let ok = poll(0.8) { isFocused(e, axApp) }
                if let old { CGWarpMouseCursorPosition(old) }
                if ok { return }
            }
        }
        throw InputError("no_focus", "Found “\(box.name)” but couldn't select it. Nothing was pasted.")
    }

    private func press(_ key: Int, _ flags: CGEventFlags = []) {
        let source = CGEventSource(stateID: .privateState)
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(key), keyDown: down)
            e?.flags = flags
            e?.post(tap: .cghidEventTap)
            Thread.sleep(forTimeInterval: 0.02)
        }
    }

    private func paste(_ fill: (NSPasteboardItem) -> Void) -> Int {
        let board = NSPasteboard.general, item = NSPasteboardItem()
        fill(item)
        // Asks clipboard managers not to keep this.
        item.setData(Data(), forType: .init("org.nspasteboard.TransientType"))
        board.clearContents()
        board.writeObjects([item])
        press(kVK_ANSI_V, .maskCommand)
        return board.changeCount
    }

    struct Outcome {
        var textSeen = false
        var fileSeen: Bool?   // nil when no PDF was sent
        var entered: Bool?    // nil when Enter was not pressed, or there was no way to tell
    }

    /// How many times the window mentions one of our PDFs. Names are often shortened, so only the start is matched.
    private func mentions(_ name: String, in window: AXUIElement?) -> Int {
        guard let window else { return 0 }
        let start = String(name.prefix(12))
        var n = 0
        AX.walk(window) { e, _, _ in
            if [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute]
                .contains(where: { AX.string(e, $0)?.contains(start) ?? false }) { n += 1 }
            return true
        }
        return n
    }

    /// What is in one part of a window, apart from plain text: "role, title, description" and how many. Nil if it's too big to be a message box.
    private func parts(of root: AXUIElement) -> [String: Int]? {
        var out: [String: Int] = [:], n = 0
        AX.walk(root, limit: 401) { e, role, _ in
            n += 1
            let name = (AX.string(e, kAXTitleAttribute) ?? "") + "|" + (AX.string(e, kAXDescriptionAttribute) ?? "")
            if role == kAXImageRole || role == kAXButtonRole || (role != kAXStaticTextRole && name != "|") { out[role + "|" + name, default: 0] += 1 }
            return true
        }
        return n > 400 ? nil : out
    }

    /// Follows a pasted drawing or PDF: the closest part around the box where something new appeared.
    private struct Attachment {
        var area: AXUIElement
        var before: [String: Int]
        var added: Set<String>
    }

    func send(_ r: Request) throws -> Outcome {
        try requireReady()
        guard var box = store.box(r.id) else { throw InputError("gone", "That box is no longer saved.") }
        guard !r.text.isEmpty || r.image != nil || !r.pdfPages.isEmpty || r.checkOnly else { throw InputError("empty", "There is nothing to paste.") }
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: box.bundleId).first else {
            throw InputError("not_running", "\(box.appName) isn't open on the Mac.")
        }
        let pdf = r.pdfPages.isEmpty ? nil : try SketchPDF.write(r.pdfPages)

        // Don't cut into someone typing on the Mac.
        guard poll(10, every: 0.2, {
            CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .keyDown) > 1.5
        }) else { throw InputError("busy", "Someone is typing on the Mac. Try again in a moment.") }

        let axApp = AX.app(app.processIdentifier)
        let previous = Self.frontmost()
        defer {
            if let p = previous, p.processIdentifier != app.processIdentifier {
                AX.set(AX.app(p.processIdentifier), kAXFrontmostAttribute, true)
            }
        }

        // Come forward first: windows on another desktop are only listed once they are showing.
        AX.set(axApp, kAXFrontmostAttribute, true)
        _ = poll(1.5) { AX.raw(axApp, kAXFrontmostAttribute) as? Bool == true }

        var (element, isLive) = (axApp, false)
        do { (element, isLive) = try find(box, pid: app.processIdentifier, axApp) } catch {
            guard openSavedTab(box, axApp) else { throw error }
            (element, isLive) = try find(box, pid: app.processIdentifier, axApp)
        }
        if !contextMatches(box, element, isLive: isLive), !r.allowOtherContext {
            if openSavedTab(box, axApp) {
                live[box.id] = nil
                (element, isLive) = try find(box, pid: app.processIdentifier, axApp)
            }
            guard contextMatches(box, element, isLive: isLive) else {
                let now = AX.context(of: element).title
                throw InputError("other_context", now.isEmpty || now == box.context.title
                    ? "\(box.appName) is showing a different chat or page than the one you saved."
                    : "\(box.appName) is showing “\(now)”, not “\(box.context.title)”.")
            }
        }
        guard !AX.isSecure(element) else { throw InputError("secure", "That is a password box.") }

        try focus(element, axApp, box)
        let ready = { self.isFocused(element, axApp)
            && (r.allowOtherContext || self.contextMatches(box, element, isLive: isLive)) }
        guard ready() else { throw InputError("no_focus", "The box changed before pasting. Nothing was pasted.") }

        if r.checkOnly { live[box.id] = element; return Outcome() }

        // Pasting can itself change a title, so from here on only a different page address counts as a change.
        let start = AX.context(of: element)
        let stillReady = { self.isFocused(element, axApp)
            && (!start.urlIsSpecific || AX.context(of: element).urlHash == start.urlHash) }

        let board = NSPasteboard.general
        let saved: [NSPasteboardItem] = (board.pasteboardItems ?? []).map { old in
            let copy = NSPasteboardItem()
            for t in old.types { if let d = old.data(forType: t) { copy.setData(d, forType: t) } }
            return copy
        }
        var lastCount = board.changeCount
        defer {
            // Leave the clipboard alone if someone copied something meanwhile.
            if board.changeCount == lastCount {
                board.clearContents()
                if !saved.isEmpty { board.writeObjects(saved) }
            }
        }

        // Getting ready takes a moment, and someone may have switched apps meanwhile: Command + V goes to whatever is in front.
        let stillInFront = {
            guard stillReady() else { throw InputError("no_focus", "Someone switched to another app on the Mac, so nothing was pasted. Try again.") }
        }
        var outcome = Outcome()
        let areas: [(AXUIElement, [String: Int])] = r.enter && (pdf != nil || r.image != nil)
            ? AX.chain(element).prefix(8).compactMap { e in parts(of: e).map { (e, $0) } } : []
        if let pdf {
            let window = AX.window(of: element), before = mentions(pdf.lastPathComponent, in: window)
            try stillInFront()
            lastCount = paste { $0.setString(pdf.absoluteString, forType: .fileURL) }
            Thread.sleep(forTimeInterval: 1.5)
            outcome.fileSeen = poll(3, every: 0.5) { mentions(pdf.lastPathComponent, in: window) > before }
        } else if let png = r.image {
            try stillInFront()
            lastCount = paste { $0.setData(png, forType: .png) }
            Thread.sleep(forTimeInterval: 1.5)   // attaching an image takes a moment
        }
        if !r.text.isEmpty {
            guard stillReady() else {
                throw InputError("no_focus", r.image == nil && pdf == nil ? "The box lost focus. Nothing was pasted."
                    : "The drawing was pasted, but the box lost focus before the text.")
            }
            lastCount = paste { $0.setString(r.text, forType: .string) }
            let probe = String(r.text.split(whereSeparator: \.isNewline).first?.prefix(30) ?? "")
            outcome.textSeen = poll(4) { !probe.isEmpty && (AX.string(element, kAXValueAttribute)?.contains(probe) ?? false) }
            Thread.sleep(forTimeInterval: 0.3)
        }
        if r.enter {
            guard outcome.fileSeen != false else {
                throw InputError("no_enter", "\(box.appName) doesn't seem to have attached the PDF, so Enter was not pressed. Check it on the Mac.")
            }
            guard stillReady() else {
                throw InputError("no_enter", "Pasted, but the box lost focus, so Enter was not pressed.")
            }
            // Never send half a message.
            guard r.text.isEmpty || outcome.textSeen else {
                throw InputError("no_enter", "Pasted, but the text didn't show up in \(box.appName), so Enter was not pressed. Check it on the Mac.")
            }
            var attachment: Attachment?
            for (area, before) in areas {
                let added = (parts(of: area) ?? [:]).filter { $0.value > before[$0.key, default: 0] }
                if !added.isEmpty { attachment = Attachment(area: area, before: before, added: Set(added.keys)); break }
            }
            // How many of the attachment's parts are still in the box. Nil when there was nothing to follow.
            let left = { () -> Int? in
                guard let a = attachment else { return nil }
                let now = self.parts(of: a.area) ?? [:]
                return a.added.filter { now[$0, default: 0] > a.before[$0, default: 0] }.count
            }
            // Chat apps ignore Enter while a file is still uploading. If the box hasn't changed at all, try again.
            // Without any text, an unchanged value says nothing: only the attachment leaving shows it was sent.
            let value = { AX.string(element, kAXValueAttribute) ?? "" }
            let full = value()
            for attempt in 0..<6 where outcome.entered != true {
                if attempt > 0 { guard stillReady(), value() == full else { break } }
                press(kVK_Return)
                let canTell = r.text.isEmpty ? attachment != nil : !full.isEmpty
                let sent = poll(2.5, every: 0.1) { (!full.isEmpty && value() != full) || (r.text.isEmpty && left() == 0) }
                if sent { outcome.entered = true } else if canTell { outcome.entered = false } else { break }   // can't tell, so don't risk pressing it twice
            }
        }

        live[box.id] = element
        if r.remember {
            box.context = AX.context(of: element)
            box.fingerprint = AX.fingerprint(element)
        }
        box.lastUsed = Date()
        store.update(box)
        return outcome
    }
}
