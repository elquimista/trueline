@testable import TrueLineKit
import Foundation

/// A tiny UDP registrar + stateless proxy on 127.0.0.1, enough to exercise TrueLine end to end:
/// digest-challenged REGISTER, proxy-authenticated INVITE/MESSAGE, and forwarding between registered users.
final class TestSIPServer: @unchecked Sendable {
    let socket: UDPSocket
    let queue = DispatchQueue(label: "test.sip.server")
    let realm = "trueline.test"
    var passwords: [String: String]
    private var bindings: [String: SocketAddress] = [:]
    private var nonces = Set<String>()
    var challengeInvites = true
    var challengeMessages = true
    private(set) var log: [String] = []
    private var descriptions: [String] = []
    private var seen: [SIPMessage] = []
    private let lock = UnfairLock()

    var port: Int { Int(socket.localPort) }

    init(passwords: [String: String]) throws {
        self.passwords = passwords
        socket = try UDPSocket(port: 0)
        socket.startReceiving(on: queue) { [weak self] bytes, from in
            guard let self, let message = SIPMessage.parse(Data(bytes)) else { return }
            self.handle(message, from: from)
        }
    }

    func stop() { socket.close() }

    func requests(_ method: String) -> Int {
        lock.withLock { log.filter { $0 == method }.count }
    }

    /// Every session description that has passed through, oldest first.
    var sessionDescriptions: [String] { lock.withLock { descriptions } }

    /// Every message that has passed through, oldest first.
    var messages: [SIPMessage] { lock.withLock { seen } }

    func address(of user: String) -> SocketAddress? { queue.sync { bindings[user] } }

    func isRegistered(_ user: String) -> Bool { queue.sync { bindings[user] != nil } }

    private func handle(_ message: SIPMessage, from: SocketAddress) {
        lock.withLock { seen.append(message) }
        if message.hasSDP { lock.withLock { descriptions.append(message.bodyText) } }
        if message.isRequest {
            lock.withLock { log.append(message.method) }
            handleRequest(message, from: from)
        } else {
            forwardResponse(message)
        }
    }

    private func reply(_ request: SIPMessage, _ code: Int, to: SocketAddress, configure: ((inout SIPMessage) -> Void)? = nil) {
        var response = SIPMessage.response(to: request, code: code, toTag: code > 100 ? "srv" : nil)
        // RFC 3581: tell the client what we saw.
        if let first = response.headers.firstIndex(where: { $0.name == "Via" }), var via = Via(response.headers[first].value) {
            via.params.set("received", to.ip)
            via.params.set("rport", String(to.port))
            response.headers[first].value = via.description
        }
        configure?(&response)
        socket.send(response.serialized(), to: to)
    }

    private func challenge(_ request: SIPMessage, header: String, code: Int, to: SocketAddress) {
        let nonce = Random.token(16)
        nonces.insert(nonce)
        reply(request, code, to: to) { r in
            r.add(header, #"Digest realm="\#(self.realm)", nonce="\#(nonce)", qop="auth", algorithm=MD5"#)
        }
    }

    /// Verifies a digest response for `request` using the user's password.
    private func authorized(_ request: SIPMessage, header: String) -> Bool {
        guard let value = request.header(header) else { return false }
        var fields: [String: String] = [:]
        for part in value.dropFirst("Digest ".count).components(separatedBy: ", ") {
            let kv = part.split(separator: "=", maxSplits: 1).map(String.init)
            guard kv.count == 2 else { continue }
            fields[kv[0]] = kv[1].trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        }
        guard let user = fields["username"], let password = passwords[user], let nonce = fields["nonce"],
              nonces.contains(nonce), let uri = fields["uri"], let cnonce = fields["cnonce"], let nc = fields["nc"] else { return false }
        let ha1 = DigestChallenge.md5(Data("\(user):\(realm):\(password)".utf8))
        let ha2 = DigestChallenge.md5(Data("\(request.method):\(uri)".utf8))
        let expected = DigestChallenge.md5(Data("\(ha1):\(nonce):\(nc):\(cnonce):auth:\(ha2)".utf8))
        return fields["response"] == expected
    }

    private func handleRequest(_ request: SIPMessage, from: SocketAddress) {
        switch request.method {
        case "REGISTER":
            guard authorized(request, header: "Authorization") else {
                challenge(request, header: "WWW-Authenticate", code: 401, to: from)
                return
            }
            if let user = request.to?.uri.user, let contact = request.contact?.uri,
               let port = contact.port, let address = SocketAddress(ip: contact.host, port: UInt16(port)) {
                let expires = Int(request.header("Expires") ?? "300") ?? 300
                bindings[user] = expires > 0 ? address : nil
            }
            reply(request, 200, to: from) { r in
                if let c = request.headerValues("Contact").first { r.add("Contact", c + ";expires=300") }
            }
        case "ACK":
            forwardRequest(request, from: from)
        default:
            let needsAuth = request.to?.tag == nil
                && ((request.method == "INVITE" && challengeInvites) || (request.method == "MESSAGE" && challengeMessages))
            if needsAuth && !authorized(request, header: "Proxy-Authorization") {
                challenge(request, header: "Proxy-Authenticate", code: 407, to: from)
                return
            }
            forwardRequest(request, from: from)
        }
    }

    private func forwardRequest(_ request: SIPMessage, from: SocketAddress) {
        guard let uri = request.requestURI.flatMap(SIPURI.init), let user = uri.user, let target = bindings[user] else {
            if request.method != "ACK" { reply(request, 404, to: from) }
            return
        }
        var forwarded = request
        // Stamp received/rport on the sender's Via, then add ours with a branch derived from theirs
        // (so a CANCEL follows its INVITE).
        if let first = forwarded.headers.firstIndex(where: { SIPMessage.key($0.name) == "via" }),
           var via = Via(forwarded.headerValues("Via")[0]) {
            via.params.set("received", from.ip)
            via.params.set("rport", String(from.port))
            let rest = Array(forwarded.headerValues("Via").dropFirst())
            forwarded.headers[first].value = ([via.description] + rest).joined(separator: ", ")
            let branch = "z9hG4bKpx" + (via.branch ?? "x")
            forwarded.headers.insert(SIPHeader(name: "Via", value: "SIP/2.0/UDP 127.0.0.1:\(port);branch=\(branch)"), at: first)
        }
        forwarded.remove("Proxy-Authorization")
        forwarded.remove("Route")
        socket.send(forwarded.serialized(), to: target)
    }

    private func forwardResponse(_ response: SIPMessage) {
        var vias = response.headerValues("Via")
        guard vias.count >= 2, let next = Via(vias[1]) else { return }
        vias.removeFirst()
        var forwarded = response
        forwarded.remove("Via")
        for v in vias.reversed() { forwarded.headers.insert(SIPHeader(name: "Via", value: v), at: 0) }
        let host = next.received ?? next.host
        let port = next.rport ?? next.port ?? 5060
        if let address = SocketAddress(ip: host, port: UInt16(port)) {
            socket.send(forwarded.serialized(), to: address)
        }
    }
}
