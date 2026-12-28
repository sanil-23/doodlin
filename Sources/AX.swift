import AppKit
import ApplicationServices

/// Thin helpers over the macOS Accessibility API.
enum AX {
    static func raw(_ e: AXUIElement, _ name: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
    }
    static func string(_ e: AXUIElement, _ name: String) -> String? {
        guard let s = raw(e, name) as? String, !s.isEmpty else { return nil }
        return s
    }
    static func element(_ e: AXUIElement, _ name: String) -> AXUIElement? {
        guard let v = raw(e, name), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }
    static func elements(_ e: AXUIElement, _ name: String) -> [AXUIElement] {
        raw(e, name) as? [AXUIElement] ?? []
    }
    static func role(_ e: AXUIElement) -> String? { string(e, kAXRoleAttribute) }
    static func children(_ e: AXUIElement) -> [AXUIElement] { elements(e, kAXChildrenAttribute) }

    static func frame(_ e: AXUIElement) -> CGRect? {
        guard let p = raw(e, kAXPositionAttribute), let s = raw(e, kAXSizeAttribute),
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &point),
              AXValueGetValue(s as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: point, size: size)
    }

    @discardableResult
    static func set(_ e: AXUIElement, _ name: String, _ value: Bool) -> Bool {
        AXUIElementSetAttributeValue(e, name as CFString, value as CFBoolean) == .success
    }

    static func app(_ pid: pid_t) -> AXUIElement {
        let e = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(e, 1.5)
        // Electron apps only publish their contents after being asked. Others ignore this.
        set(e, "AXManualAccessibility", true)
        return e
    }

    /// The element and its ancestors, nearest first, up to and including the window.
    static func chain(_ e: AXUIElement) -> [AXUIElement] {
        var out = [e], cur = e
        while out.count < 150, role(cur) != kAXWindowRole, let p = element(cur, kAXParentAttribute) {
            if role(p) == kAXApplicationRole { break }
            out.append(p); cur = p
        }
        return out
    }

    static func window(of e: AXUIElement) -> AXUIElement? {
        element(e, kAXWindowAttribute) ?? chain(e).last { role($0) == kAXWindowRole }
    }

    static func isSecure(_ e: AXUIElement) -> Bool {
        string(e, kAXSubroleAttribute) == kAXSecureTextFieldSubrole
    }

    static func isTextInput(_ e: AXUIElement) -> Bool {
        if let r = role(e), [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole].contains(r) { return true }
        // Plain containers in web-based apps claim to be editable too.
        if let r = role(e), [kAXGroupRole, kAXWindowRole, kAXButtonRole, "AXWebArea"].contains(r) { return false }
        var settable: DarwinBoolean = false
        return AXUIElementIsAttributeSettable(e, kAXSelectedTextRangeAttribute as CFString, &settable) == .success
            && settable.boolValue
    }

    static func context(of e: AXUIElement) -> BoxContext {
        let chain = chain(e)
        let web = chain.last { role($0) == "AXWebArea" }   // outermost page, not an embedded frame
        let url = web.flatMap { raw($0, kAXURLAttribute) as? URL }
        let title = web.flatMap { string($0, kAXTitleAttribute) }
            ?? window(of: e).flatMap { string($0, kAXTitleAttribute) } ?? ""
        let specific = url.map { u in
            ["http", "https"].contains(u.scheme ?? "") && (u.path.count > 1 || u.fragment != nil || u.query != nil)
                || (u.fragment?.count ?? 0) > 1
        } ?? false
        return BoxContext(urlHash: url.map { sha256($0.absoluteString) }, urlIsSpecific: specific,
                          title: cleanTitle(title))
    }

    /// Drops unread counters such as "(3) Inbox", which change on their own.
    static func cleanTitle(_ t: String) -> String {
        t.replacingOccurrences(of: #"^\(\d+\+?\)\s*"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func fingerprint(_ e: AXUIElement, path: [Int]? = nil, window w: AXUIElement? = nil) -> Fingerprint {
        var p = path ?? []
        if path == nil {
            let c = chain(e)
            for (child, parent) in zip(c, c.dropFirst()) {
                p.insert(children(parent).firstIndex { CFEqual($0, child) } ?? -1, at: 0)
            }
        }
        var x = 0.0, y = 0.0
        if let f = frame(e), let win = w ?? window(of: e), let wf = frame(win), wf.width > 0, wf.height > 0 {
            x = (f.midX - wf.minX) / wf.width
            y = (f.midY - wf.minY) / wf.height
        }
        return Fingerprint(role: role(e) ?? "", identifier: string(e, kAXIdentifierAttribute),
                           domId: string(e, "AXDOMIdentifier"),
                           placeholder: string(e, kAXPlaceholderValueAttribute),
                           label: string(e, kAXDescriptionAttribute) ?? string(e, kAXTitleAttribute),
                           path: p, relX: x, relY: y)
    }

    /// Breadth-first walk of a window. Return false from `visit` to stop.
    static func walk(_ root: AXUIElement, limit: Int = 12000, _ visit: (AXUIElement, String, [Int]) -> Bool) {
        var queue: [(AXUIElement, [Int])] = [(root, [])]
        var i = 0
        let deadline = Date().addingTimeInterval(6)
        while i < queue.count, i < limit, Date() < deadline {
            let (e, path) = queue[i]; i += 1
            if !visit(e, role(e) ?? "", path) { return }
            for (n, c) in children(e).enumerated() { queue.append((c, path + [n])) }
        }
    }
}
