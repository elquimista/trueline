// trueline-demo: a local SIP server for trying TrueLine without a phone provider.
//
//   swift run trueline-demo [--port 5080] [--call-after SECONDS]
//
// In TrueLine, add an account:  username "me", any password, server "127.0.0.1:5080".
//   • Call 600 (or "echo")  → echo test: you hear yourself, proving audio works both ways.
//   • Call or text "bob"     → a bot that answers after a couple of rings and replies to texts.
//   • Type "call" here       → Bob calls you.  "text <words>" → Bob texts you.  "hangup" → Bob hangs up.
import Foundation
import TrueLineKit

setvbuf(stdout, nil, _IOLBF, 0)

var port: UInt16 = 5080
var callAfter: Double?
var arguments = CommandLine.arguments.dropFirst().makeIterator()
while let arg = arguments.next() {
    switch arg {
    case "--port": port = UInt16(arguments.next() ?? "") ?? port
    case "--call-after": callAfter = Double(arguments.next() ?? "")
    default:
        print("Usage: trueline-demo [--port 5080] [--call-after SECONDS]")
        exit(arg == "--help" ? 0 : 1)
    }
}

func log(_ text: String) {
    let time = Date().formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute().second())
    print("[\(time)] \(text)")
}

// MARK: - Registrar, proxy and echo service

final class DemoServer: @unchecked Sendable {
    let socket: UDPSocket
    let queue = DispatchQueue(label: "demo.sip")
    let port: UInt16
    private var bindings: [String: SocketAddress] = [:]
    private var echoMedia: [String: UDPSocket] = [:]
    private var pendingEcho: [String: (SIPMessage, SocketAddress)] = [:]

    init(port: UInt16) throws {
        self.port = port
        socket = try UDPSocket(port: port)
        socket.startReceiving(on: queue) { [weak self] bytes, from in
            guard let self, bytes.contains(where: { $0 > 32 }), let message = SIPMessage.parse(Data(bytes)) else { return }
            message.isRequest ? self.handleRequest(message, from: from) : self.forwardResponse(message)
        }
    }

    private func reply(_ request: SIPMessage, _ code: Int, to: SocketAddress, tag: String = "demo",
                       configure: ((inout SIPMessage) -> Void)? = nil) {
        var response = SIPMessage.response(to: request, code: code, toTag: code > 100 ? tag : nil)
        if let index = response.headers.firstIndex(where: { $0.name.lowercased() == "via" || $0.name == "v" }),
           var via = Via(response.headerValues("Via")[0]) {
            via.params.set("received", to.ip)
            via.params.set("rport", String(to.port))
            response.headers[index].value = via.description
        }
        response.add("Server", "TrueLine Demo")
        configure?(&response)
        socket.send(response.serialized(), to: to)
    }

    private func isEcho(_ uri: String?) -> Bool {
        guard let user = uri.flatMap(SIPURI.init)?.user?.lowercased() else { return false }
        return user == "600" || user == "echo"
    }

    private func handleRequest(_ request: SIPMessage, from: SocketAddress) {
        let callID = request.callID ?? ""
        switch request.method {
        case "REGISTER":
            if let user = request.to?.uri.user, let contact = request.contact?.uri, let p = contact.port,
               let address = SocketAddress(ip: contact.host, port: UInt16(p)) {
                let expires = Int(request.header("Expires") ?? "300") ?? 300
                if expires > 0 {
                    if bindings[user] != address { log("✓ \(user) registered from \(address)") }
                    bindings[user] = address
                } else {
                    bindings[user] = nil
                    log("✗ \(user) signed out")
                }
            }
            reply(request, 200, to: from) { r in
                if let c = request.headerValues("Contact").first { r.add("Contact", c.components(separatedBy: ";expires").first! + ";expires=300") }
            }
        case "INVITE" where isEcho(request.requestURI) || echoMedia[callID] != nil:
            handleEchoInvite(request, from: from)
        case "ACK" where echoMedia[callID] != nil || isEcho(request.requestURI):
            break
        case "BYE" where echoMedia[callID] != nil:
            reply(request, 200, to: from, tag: "echo")
            echoMedia.removeValue(forKey: callID)?.close()
            log("☎︎ Echo test ended")
        case "CANCEL" where pendingEcho[callID] != nil:
            reply(request, 200, to: from)
            if let (invite, source) = pendingEcho.removeValue(forKey: callID) {
                reply(invite, 487, to: source, tag: "echo")
            }
            echoMedia.removeValue(forKey: callID)?.close()
        case "OPTIONS" where request.requestURI.flatMap(SIPURI.init)?.user == nil:
            reply(request, 200, to: from)
        default:
            forward(request, from: from)
        }
    }

    // MARK: Echo test

    private func handleEchoInvite(_ request: SIPMessage, from: SocketAddress) {
        let callID = request.callID ?? UUID().uuidString
        guard let offer = SessionDescription(parsing: request.bodyText),
              let audio = offer.media.first(where: { $0.type == "audio" && $0.port > 0 }) else {
            reply(request, 488, to: from, tag: "echo")
            return
        }
        let isReinvite = request.to?.tag != nil
        let media: UDPSocket
        if let existing = echoMedia[callID] {
            media = existing
        } else {
            guard let socket = try? UDPSocket(port: 0) else { reply(request, 500, to: from); return }
            socket.startReceiving(on: queue) { [weak socket] bytes, source in
                socket?.send(bytes, to: source) // reflect every RTP packet straight back
            }
            echoMedia[callID] = socket
            media = socket
        }

        // Answer with the caller's first codec we know, plus telephone-event.
        let rtpmaps = audio.attributes.filter { $0.name == "rtpmap" }.compactMap(\.value)
        func encoding(_ pt: String) -> String? {
            if pt == "0" { return "PCMU/8000" }
            if pt == "8" { return "PCMA/8000" }
            return rtpmaps.first { $0.hasPrefix(pt + " ") }.map { String($0.dropFirst(pt.count + 1)) }
        }
        guard let pt = audio.formats.first(where: { ["PCMU", "PCMA", "opus"].contains(encoding($0)?.split(separator: "/").first.map(String.init) ?? "") }) else {
            reply(request, 488, to: from, tag: "echo")
            return
        }
        let codec = encoding(pt)!
        let rate = codec.split(separator: "/")[1]
        let dtmf = audio.formats.first { encoding($0) == "telephone-event/\(rate)" }
        var direction = "sendrecv"
        for a in audio.attributes {
            if a.name == "sendonly" { direction = "recvonly" }
            if a.name == "inactive" { direction = "inactive" }
        }
        var lines = ["v=0", "o=echo 1 \(Int(Date().timeIntervalSince1970)) IN IP4 127.0.0.1", "s=TrueLine Demo Echo",
                     "c=IN IP4 127.0.0.1", "t=0 0",
                     "m=audio \(media.localPort) RTP/AVP \(pt)\(dtmf.map { " \($0)" } ?? "")",
                     "a=rtpmap:\(pt) \(codec)"]
        if let dtmf { lines += ["a=rtpmap:\(dtmf) telephone-event/\(rate)", "a=fmtp:\(dtmf) 0-16"] }
        lines += ["a=ptime:20", "a=\(direction)"]
        let sdp = lines.joined(separator: "\r\n") + "\r\n"

        let contact = "<sip:echo@127.0.0.1:\(port)>"
        let answer = { [self] in
            reply(request, 200, to: from, tag: "echo") { r in
                r.add("Contact", contact)
                r.add("Content-Type", "application/sdp")
                r.body = Data(sdp.utf8)
            }
        }
        if isReinvite {
            answer()
            return
        }
        log("☎︎ Echo test call (\(codec.split(separator: "/")[0])) — speak and you'll hear yourself")
        reply(request, 100, to: from)
        reply(request, 180, to: from, tag: "echo") { $0.add("Contact", contact) }
        pendingEcho[callID] = (request, from)
        queue.asyncAfter(deadline: .now() + 1.2) { [self] in
            guard pendingEcho.removeValue(forKey: callID) != nil else { return }
            answer()
        }
    }

    // MARK: Stateless proxying between registered users

    private func forward(_ request: SIPMessage, from: SocketAddress) {
        guard let uri = request.requestURI.flatMap(SIPURI.init), let user = uri.user else { return }
        guard let target = bindings[user] else {
            if request.method != "ACK" {
                reply(request, 404, to: from)
                if request.method == "INVITE" { log("✗ No one is registered as “\(user)”. Try 600 (echo) or bob.") }
            }
            return
        }
        var forwarded = request
        var vias = forwarded.headerValues("Via")
        if var top = vias.first.flatMap(Via.init) {
            top.params.set("received", from.ip)
            top.params.set("rport", String(from.port))
            vias[0] = top.description
            let branch = "z9hG4bKdemo" + (top.branch ?? UUID().uuidString)
            vias.insert("SIP/2.0/UDP 127.0.0.1:\(port);branch=\(branch)", at: 0)
        }
        forwarded.remove("Via")
        forwarded.headers.insert(contentsOf: vias.map { SIPHeader(name: "Via", value: $0) }, at: 0)
        forwarded.remove("Route")
        socket.send(forwarded.serialized(), to: target)
    }

    private func forwardResponse(_ response: SIPMessage) {
        var vias = response.headerValues("Via")
        guard vias.count >= 2, let next = Via(vias[1]) else { return }
        vias.removeFirst()
        var forwarded = response
        forwarded.remove("Via")
        forwarded.headers.insert(contentsOf: vias.map { SIPHeader(name: "Via", value: $0) }, at: 0)
        if let address = SocketAddress(ip: next.received ?? next.host, port: UInt16(next.rport ?? next.port ?? 5060)) {
            socket.send(forwarded.serialized(), to: address)
        }
    }
}

// MARK: - Bob, the demo bot

let server: DemoServer
do {
    server = try DemoServer(port: port)
} catch {
    print("Couldn't listen on UDP port \(port): \(error.localizedDescription)")
    exit(1)
}

let engine = PhoneEngine(headless: true)
var bobAccount = AccountConfiguration()
bobAccount.username = "bob"
bobAccount.displayName = "Bob (Demo Bot)"
bobAccount.domain = "127.0.0.1:\(port)"

final class BotState: @unchecked Sendable {
    var agent: SIPAgent?
    var calls: [UUID: CallInfo] = [:]
}
let bot = BotState()

let bob = engine.makeAgent(account: bobAccount, password: "demo") { event in
    switch event {
    case .registration(let state):
        if state == .registered { log("🤖 Bob is online") }
    case .incomingCall(let info):
        bot.calls[info.id] = info
        log("🤖 Bob: incoming call from \(info.remoteUser); answering in 3 seconds")
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { bot.agent?.answer(info.id) }
    case .callUpdated(let info):
        bot.calls[info.id] = info
        switch info.phase {
        case .active: log("🤖 Bob: connected with \(info.remoteUser) (\(info.codec?.shortName ?? "?"))")
        case .ended(let reason): log("🤖 Bob: call ended — \(reason.displayText)")
        default: break
        }
    case .message(let message):
        log("💬 \(message.fromUser) → bob: \(message.text)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            bot.agent?.sendMessage(to: message.fromUser, text: "Hi, I'm Bob, TrueLine's demo bot 🤖 You said: “\(message.text)”")
        }
    case .messageStatus(_, let status):
        if case .failed(let reason) = status { log("💬 Bob's message failed: \(reason)") }
    case .voicemail:
        break
    }
}
bot.agent = bob
bob.start()

print("""

  TrueLine demo server listening on udp://127.0.0.1:\(port)

  Add this account in TrueLine:   username  me
                                  password  (anything)
                                  server    127.0.0.1:\(port)

  Then call 600 for an echo test, or call / text "bob".
  Commands here: call · text <message> · hangup · quit

""")

if let callAfter {
    DispatchQueue.main.asyncAfter(deadline: .now() + callAfter) {
        log("🤖 Bob is calling you…")
        bob.call("me")
    }
}

FileHandle.standardInput.readabilityHandler = { handle in
    let data = handle.availableData
    if data.isEmpty {
        handle.readabilityHandler = nil // stdin closed
        return
    }
    guard let line = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
          !line.isEmpty else { return }
    DispatchQueue.main.async {
        let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
        switch parts[0].lowercased() {
        case "call":
            log("🤖 Bob is calling you…")
            bob.call("me")
        case "text":
            bob.sendMessage(to: "me", text: parts.count > 1 ? parts[1] : "Hello from Bob 👋")
        case "hangup":
            for call in bot.calls.values where !call.phase.isEnded { bob.hangup(call.id) }
        case "quit", "exit":
            bob.stop { exit(0) }
        default:
            print("Commands: call · text <message> · hangup · quit")
        }
    }
}

signal(SIGINT, SIG_IGN)
let sigint = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
sigint.setEventHandler { bob.stop { exit(0) } }
sigint.resume()

dispatchMain()
