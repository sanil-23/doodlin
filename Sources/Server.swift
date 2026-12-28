import Foundation
import Network

struct HTTPRequest {
    var method = "", path = ""
    var headers: [String: String] = [:]
    var body = Data()
    var json: [String: Any] { (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:] }
    var token: String? {
        guard let a = headers["authorization"], a.hasPrefix("Bearer ") else { return nil }
        return String(a.dropFirst(7))
    }
}

struct HTTPResponse {
    var status = 200
    var type = "application/json"
    var body = Data()
    static func json(_ object: [String: Any], status: Int = 200) -> HTTPResponse {
        HTTPResponse(status: status, body: (try? JSONSerialization.data(withJSONObject: object)) ?? Data())
    }
}

/// Small HTTP/1.1 server: one request per connection, private networks only.
final class Server {
    typealias Handler = (HTTPRequest, @escaping (HTTPResponse) -> Void) -> Void
    private let queue = DispatchQueue(label: "inputter.server")
    private let listener: NWListener
    private let handler: Handler
    private let isPaired: (String) -> Bool
    private let maxBody = 80_000_000

    init(port: UInt16, isPaired: @escaping (String) -> Bool, onFailure: @escaping (String) -> Void,
         handler: @escaping Handler) throws {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        listener = try NWListener(using: params, on: NWEndpoint.Port(rawValue: port)!)
        self.handler = handler
        self.isPaired = isPaired
        listener.stateUpdateHandler = { if case .failed(let e) = $0 { onFailure("\(e)") } }
        listener.newConnectionHandler = { [weak self] c in self?.accept(c) }
        listener.start(queue: queue)
    }

    private static func isPrivate(_ endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        func v4(_ b: [UInt8]) -> Bool {
            b[0] == 127 || b[0] == 10 || (b[0] == 172 && (16...31).contains(b[1])) || (b[0] == 192 && b[1] == 168)
                || (b[0] == 169 && b[1] == 254) || (b[0] == 100 && (64...127).contains(b[1]))
        }
        switch host {
        case .ipv4(let a): return v4([UInt8](a.rawValue))
        case .ipv6(let a):
            let b = [UInt8](a.rawValue)
            if b[0..<10].allSatisfy({ $0 == 0 }) && b[10] == 0xff && b[11] == 0xff { return v4([UInt8](b[12...])) }
            return a.isLoopback || (b[0] == 0xfe && b[1] & 0xc0 == 0x80) || b[0] & 0xfe == 0xfc
        default: return false
        }
    }

    /// Only addresses and .local names: stops other websites reaching us through a DNS trick.
    private static func isAllowedHost(_ value: String?) -> Bool {
        guard var h = value?.lowercased() else { return false }
        if h.hasPrefix("[") { return true }
        if let c = h.firstIndex(of: ":") { h = String(h[..<c]) }
        return h == "localhost" || h.hasSuffix(".local") || IPv4Address(h) != nil
    }

    private func accept(_ c: NWConnection) {
        guard Self.isPrivate(c.endpoint) else { c.cancel(); return }
        c.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 180) { c.cancel() }
        read(c, Buffer(), nil)
    }

    private final class Buffer { var data = Data() }

    private func read(_ c: NWConnection, _ buffer: Buffer, _ parsed: (HTTPRequest, Int, Int)?) {
        var parsed = parsed
        let data = buffer.data
        if parsed == nil {
            if let end = data.range(of: Data("\r\n\r\n".utf8)) {
                var r = HTTPRequest()
                let lines = String(decoding: data[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
                let first = lines[0].split(separator: " ")
                guard first.count == 3 else { return reply(c, .json(["error": "bad_request"], status: 400)) }
                r.method = String(first[0])
                r.path = String(first[1].split(separator: "?", omittingEmptySubsequences: false)[0])
                for l in lines.dropFirst() {
                    guard let i = l.firstIndex(of: ":") else { continue }
                    r.headers[l[..<i].lowercased()] = l[l.index(after: i)...].trimmingCharacters(in: .whitespaces)
                }
                guard Self.isAllowedHost(r.headers["host"]) else {
                    return reply(c, .json(["error": "bad_host"], status: 403))
                }
                let length = Int(r.headers["content-length"] ?? "0") ?? -1
                let paired = r.token.map(isPaired) ?? false
                if r.path.hasPrefix("/api/"), r.path != "/api/pair", !paired {
                    return reply(c, .json(["error": "not_paired", "message": "This device isn't paired."], status: 401))
                }
                guard length >= 0, length <= (paired ? maxBody : 2000) else {
                    return reply(c, .json(["error": "too_large", "message": "That is too large to send."], status: 413))
                }
                parsed = (r, end.upperBound, length)
            } else if data.count > 16_000 {
                return reply(c, .json(["error": "bad_request"], status: 400))
            }
        }
        if let (request, start, length) = parsed, data.count >= start + length {
            var r = request
            r.body = data.subdata(in: start..<(start + length))
            handler(r) { [weak self] response in self?.queue.async { self?.reply(c, response) } }
            return
        }
        receive(c, buffer, parsed)
    }

    private func receive(_ c: NWConnection, _ buffer: Buffer, _ parsed: (HTTPRequest, Int, Int)?) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 18) { [weak self] chunk, _, done, error in
            guard let self, let chunk, !chunk.isEmpty, error == nil else { c.cancel(); return }
            _ = done
            buffer.data.append(chunk)
            // While a large body is still arriving there is nothing to parse yet.
            if let (_, start, length) = parsed, buffer.data.count < start + length { self.receive(c, buffer, parsed) }
            else { self.read(c, buffer, parsed) }
        }
    }

    private func reply(_ c: NWConnection, _ r: HTTPResponse) {
        let head = """
        HTTP/1.1 \(r.status) \(HTTPURLResponse.localizedString(forStatusCode: r.status))\r
        Content-Type: \(r.type)\r
        Content-Length: \(r.body.count)\r
        Cache-Control: no-store\r
        X-Content-Type-Options: nosniff\r
        X-Frame-Options: DENY\r
        Referrer-Policy: no-referrer\r
        Connection: close\r
        \r

        """
        c.send(content: Data(head.utf8) + r.body, isComplete: true, completion: .contentProcessed { _ in
            self.queue.asyncAfter(deadline: .now() + 0.5) { c.cancel() }
        })
    }
}

/// This Mac's Wi-Fi or Ethernet address.
func localAddress() -> String? {
    var list: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&list) == 0 else { return nil }
    defer { freeifaddrs(list) }
    var found: [(String, String)] = []
    var p = list
    while let i = p {
        p = i.pointee.ifa_next
        guard let a = i.pointee.ifa_addr, a.pointee.sa_family == UInt8(AF_INET) else { continue }
        let name = String(cString: i.pointee.ifa_name)
        guard name.hasPrefix("en") else { continue }
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        if getnameinfo(a, socklen_t(a.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
            found.append((name, String(cString: host)))
        }
    }
    return found.sorted { $0.0 < $1.0 }.first?.1
}
