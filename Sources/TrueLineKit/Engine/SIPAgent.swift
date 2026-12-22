import Foundation

// RFC 3261 timer values.
private let T1: Double = 0.5
private let T2: Double = 4.0
private let timer64T1: Double = 32.0
/// How long `stop` waits for the server; long enough to resend a lost packet once.
private let signOutTimeout: Double = 1.0

// MARK: - Transactions

enum ClientEvent {
    case provisional(SIPMessage)
    case final(SIPMessage)
    case timeout
}

final class ClientTransaction {
    enum State { case trying, proceeding, completed, terminated }

    let key: String
    let request: SIPMessage
    let isInvite: Bool
    let handler: (ClientEvent) -> Void
    var state: State = .trying
    var interval = T1
    var retransmit: DispatchWorkItem?
    var timeout: DispatchWorkItem?
    var ack: SIPMessage?

    init(key: String, request: SIPMessage, handler: @escaping (ClientEvent) -> Void) {
        self.key = key
        self.request = request
        self.isInvite = request.method == "INVITE"
        self.handler = handler
    }
}

final class ServerTransaction {
    let key: String
    let request: SIPMessage
    let source: SocketAddress?
    var lastResponse: SIPMessage?
    var finalSent = false
    var interval = T1
    var retransmit: DispatchWorkItem?
    var cleanup: DispatchWorkItem?

    init(key: String, request: SIPMessage, source: SocketAddress?) {
        self.key = key
        self.request = request
        self.source = source
    }
}

// MARK: - Call (dialog) state

final class SIPCall {
    let id: UUID
    var info: CallInfo

    // Dialog
    var callID: String
    var localTag: String
    var remoteTag: String?
    var localAddress: NameAddr
    var remoteAddress: NameAddr
    var remoteTarget: SIPURI
    var routeSet: [String] = []
    var localCSeq = 0

    // Outgoing INVITE
    var invite: SIPMessage?
    var inviteAuthAttempts = 0
    var redirects = 0
    var gotProvisional = false
    var cancelRequested = false
    var cancelSent = false
    var ack: SIPMessage?

    // Incoming INVITE
    var inviteTx: ServerTransaction?
    var remoteOffer: SessionDescription?
    var answerPending = false
    var lastOK: SIPMessage?
    var okDestination: SocketAddress?
    var okInterval = T1
    var okStarted = Date()
    var okRetransmit: DispatchWorkItem?
    var awaitingAckSDP = false

    // Mid-call
    var reinviteInFlight = false
    var queuedHold: Bool?
    var localHold = false
    var transferTimer: DispatchWorkItem?
    /// The call whose far end this one's is being connected to.
    var transferPartner: SIPCall?
    /// The call that asked us (via REFER) to place this one.
    var referrer: SIPCall?
    /// We put this call on hold to follow a transfer, so take it off again if that fails.
    var heldForTransfer = false
    /// What our INVITE asks the far end to replace.
    var replaces: Replaces?
    /// The call this incoming one takes the place of. Set until it has, and until then the app doesn't hear of it.
    var replacing: SIPCall?
    var removal: DispatchWorkItem?

    // Media
    var media: MediaSession?
    var negotiated: NegotiatedAudio?
    /// The encryption in our latest offer.
    var cryptoOffer: SDPNegotiator.CryptoOffer?
    /// The far end turned down an encrypted offer, so this call goes on without.
    var encryptionRefused = false
    let sdpSessionID = UInt64.random(in: 1_000_000...UInt64(Int32.max))
    var sdpVersion: UInt64 = 1

    init(info: CallInfo, callID: String, localAddress: NameAddr, remoteAddress: NameAddr, remoteTarget: SIPURI) {
        self.id = info.id
        self.info = info
        self.callID = callID
        self.localTag = Random.tag()
        self.localAddress = localAddress
        self.remoteAddress = remoteAddress
        self.remoteTarget = remoteTarget
    }

    var isEnded: Bool { info.phase.isEnded }

    /// The key we send with. It lasts as long as the audio stays encrypted the same way, and is never
    /// used again after that: a second pass over the same packet numbers would give the audio away.
    func localKey(for suite: SRTPSuite) -> SRTPKey {
        if let current = negotiated?.encryption?.keys.local, current.suite == suite { return current }
        return .random(suite)
    }
}

// MARK: - Agent

/// One SIP account: transport, registration, calls and messages.
/// All state is confined to the engine's SIP queue; public methods are safe to call from any thread.
public final class SIPAgent: @unchecked Sendable {
    public let accountID: UUID
    private(set) var account: AccountConfiguration
    private let password: String
    private unowned let engine: PhoneEngine
    private let events: (AgentEvent) -> Void
    private var queue: DispatchQueue { engine.queue }
    private var media: MediaEngine { engine.media }

    // Transport
    private var running = false
    private var generation = 0
    private var transportReady = false
    private var udp: UDPSocket?
    private var stream: StreamConnection?
    private var serverAddress: SocketAddress?
    private var serverCandidates: [(host: String, port: Int)] = []
    private var candidateIndex = 0
    private var trustedIPs = Set<String>()
    private var localHost = "0.0.0.0"
    private var localPort = 0
    private var contactHost = "0.0.0.0"
    private var contactPort = 0
    private var publicAddress: String?
    private var keepAlive: DispatchWorkItem?
    private var reconnect: DispatchWorkItem?
    private var reconnectDelay: Double = 2
    private var refreshCallsWhenReady = false

    // Transactions
    private var clientTransactions: [String: ClientTransaction] = [:]
    private var serverTransactions: [String: ServerTransaction] = [:]

    // Registration
    private var registration: RegistrationState = .unregistered
    private let registrationCallID = Random.callID()
    private let registrationTag = Random.tag()
    private var registrationCSeq = 0
    private var registrationTimer: DispatchWorkItem?
    private var registrationRetryDelay: Double = 5
    private var staleContact: String?
    private var natRewrites = 0

    // Calls
    private var calls: [UUID: SIPCall] = [:]

    // Messages
    /// Texts written while offline, oldest first. They go out once we're signed in again.
    private var waitingMessages: [(id: UUID, target: String, text: String)] = []

    private let allowHeader = "INVITE, ACK, CANCEL, BYE, OPTIONS, MESSAGE, NOTIFY, REFER, INFO, UPDATE"
    private let supportedHeader = "replaces"

    init(account: AccountConfiguration, password: String, engine: PhoneEngine, events: @escaping (AgentEvent) -> Void) {
        self.accountID = account.id
        self.account = account
        self.password = password
        self.engine = engine
        self.events = events
    }

    // MARK: - Public API

    public func start() {
        queue.async { [self] in
            guard !running else { return }
            running = true
            setRegistration(.connecting)
            connectTransport()
        }
    }

    /// Ends calls, signs out and closes the transport, then calls `completion`. That takes one
    /// or two round trips, or `signOutTimeout` if the server doesn't answer. The agent keeps
    /// itself alive until then, so callers can let go of it right away, and it reports no
    /// registration changes once stopped: a replacement for the same account may be running.
    public func stop(completion: (() -> Void)? = nil) {
        queue.async { [self] in
            guard running else {
                if let completion { DispatchQueue.main.async(execute: completion) }
                return
            }
            running = false
            for call in calls.values where !call.isEnded { hangupInternal(call) }
            registrationTimer?.cancel()
            reconnect?.cancel()
            var finished = false
            // Holds self strongly: the server's answers arrive on this agent's own transport.
            let finish = { [self] in
                guard !finished else { return }
                finished = true
                tearDownTransport()
                clientTransactions.removeAll() // Their handlers hold `finish`, and so this agent.
                setRegistration(.unregistered)
                if let completion { DispatchQueue.main.async(execute: completion) }
            }
            if transportReady && account.registers && registration == .registered {
                sendRegister(expires: 0, completion: finish)
                after(signOutTimeout) { finish() }
            } else {
                finish()
            }
        }
    }

    /// Rebuilds the transport and re-registers (network change, wake from sleep).
    public func networkChanged() {
        queue.async { [self] in
            guard running else { return }
            sipLog.info("Network changed; reconnecting \(self.account.title, privacy: .public)")
            udp?.close()
            udp = nil
            natRewrites = 0
            publicAddress = nil
            staleContact = nil
            refreshCallsWhenReady = calls.values.contains { $0.info.phase == .active }
            connectTransport()
        }
    }

    /// The Mac has no network at all. Without this we'd look online until the next sign-in is due.
    func networkLost() {
        queue.async { [self] in
            guard running else { return }
            setRegistration(.failed("No network connection"))
        }
    }

    /// The server runs on this Mac, so it can be reached without a network.
    var isServerLocal: Bool { trustedIPs.contains("127.0.0.1") || trustedIPs.contains("::1") }

    public func refreshRegistration() {
        queue.async { [self] in
            guard running else { return }
            if transportReady { sendRegister() } else { connectTransport() }
        }
    }

    /// Places a call; progress arrives as `.callUpdated` events with the returned id.
    @discardableResult
    public func call(_ target: String) -> UUID {
        let id = UUID()
        queue.async { self.startCall(id: id, target: target, referrer: nil) }
        return id
    }

    public func answer(_ id: UUID) {
        queue.async { if let call = self.calls[id] { self.answerInternal(call) } }
    }

    /// Ends, cancels or declines the call depending on its state.
    public func hangup(_ id: UUID) {
        queue.async { if let call = self.calls[id] { self.hangupInternal(call) } }
    }

    public func decline(_ id: UUID) {
        queue.async { if let call = self.calls[id] { self.declineInternal(call) } }
    }

    public func setMuted(_ id: UUID, _ muted: Bool) {
        queue.async {
            guard let call = self.calls[id], !call.isEnded else { return }
            call.info.isMuted = muted
            call.media?.setMuted(muted)
            self.emit(call)
        }
    }

    public func setHold(_ id: UUID, _ hold: Bool) {
        queue.async { if let call = self.calls[id] { self.setHoldInternal(call, hold) } }
    }

    public func sendDTMF(_ id: UUID, _ digit: Character) {
        queue.async { if let call = self.calls[id] { self.sendDTMFInternal(call, digit) } }
    }

    /// Blind transfer: sends the far end to someone else without talking to them first.
    public func transfer(_ id: UUID, to target: String) {
        queue.async { if let call = self.calls[id] { self.transferInternal(call, to: target) } }
    }

    /// Attended transfer: connects the far ends of two calls to each other, which ends both for us.
    public func transfer(_ id: UUID, toCall other: UUID) {
        queue.async {
            if let call = self.calls[id], let other = self.calls[other] { self.transferInternal(call, toCall: other) }
        }
    }

    /// Sends a text message, once we're online; delivery status arrives as `.messageStatus` events
    /// with the returned id.
    @discardableResult
    public func sendMessage(to target: String, text: String) -> UUID {
        let id = UUID()
        queue.async { self.sendMessageInternal(id: id, target: target, text: text) }
        return id
    }

    /// Takes back messages that are still waiting to be sent, and returns which ones were.
    public func withdrawMessages(_ ids: Set<UUID>) -> Set<UUID> {
        queue.sync {
            let withdrawn = ids.intersection(waitingMessages.map(\.id))
            waitingMessages.removeAll { withdrawn.contains($0.id) }
            return withdrawn
        }
    }

    public func quality(for id: UUID) -> CallQuality? {
        queue.sync { calls[id]?.media?.quality }
    }

    /// The SIP URI a typed number or address would be dialed as.
    public func resolvedAddress(for target: String) -> String? {
        targetURI(for: target)?.description
    }

    // MARK: - Transport

    private var isUDP: Bool { account.transport == .udp }

    private func connectTransport() {
        tearDownTransport(keepUDPSocket: true)
        generation += 1
        let gen = generation
        let spec = account.outboundProxy.trimmed.isEmpty ? account.domain : account.outboundProxy
        guard let hp = parseHostPort(spec) else {
            setRegistration(.failed("Invalid server address"))
            return
        }
        let transport = account.transport
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let candidates = Resolver.locateServer(host: hp.host, port: hp.port, transport: transport)
            var resolved: [(host: String, port: Int)] = []
            var ips: [String] = []
            for candidate in candidates {
                let addresses = Resolver.ipv4Addresses(for: candidate.host)
                ips += addresses
                if transport == .udp {
                    resolved += addresses.map { ($0, candidate.port) }
                } else if !addresses.isEmpty || isIPAddress(candidate.host) {
                    resolved.append(candidate)
                }
            }
            guard let self else { return }
            self.queue.async {
                guard gen == self.generation, self.running else { return }
                guard !resolved.isEmpty else {
                    self.transportFailed("Can't find server “\(hp.host)”")
                    return
                }
                self.serverCandidates = resolved
                self.trustedIPs = Set(ips)
                self.openTransport(generation: gen)
            }
        }
    }

    private func openTransport(generation gen: Int) {
        let target = serverCandidates[candidateIndex % serverCandidates.count]
        let label = "\(target.host):\(target.port)"
        switch account.transport {
        case .udp:
            do {
                if udp == nil {
                    let socket = try UDPSocket(port: 0, trafficClass: 0x60) // DSCP CS3 for signalling
                    socket.startReceiving(on: queue) { [weak self] bytes, from in
                        self?.receiveDatagram(bytes, from: from)
                    }
                    udp = socket
                    natRewrites = 0
                    publicAddress = nil
                }
                serverAddress = SocketAddress(ip: target.host, port: UInt16(clamping: target.port))
                localHost = Resolver.localIPv4(towards: target.host) ?? "127.0.0.1"
                localPort = Int(udp!.localPort)
                if natRewrites == 0 {
                    contactHost = localHost
                    contactPort = localPort
                }
                transportBecameReady()
            } catch {
                transportFailed(error.localizedDescription)
            }
        case .tcp, .tls:
            let connection = StreamConnection(host: target.host, port: target.port, tls: account.transport == .tls,
                                              allowInsecure: account.allowInsecureTLS, queue: queue)
            connection.onReady = { [weak self] host, port in
                guard let self, gen == self.generation else { return }
                self.localHost = host
                self.localPort = port
                self.contactHost = host
                self.contactPort = port
                self.transportBecameReady()
            }
            connection.onMessage = { [weak self] message in
                guard let self, gen == self.generation else { return }
                SIPTrace.shared.record(outgoing: false, remote: label, account: self.account.title, message: message)
                self.handle(message, from: nil)
            }
            connection.onClosed = { [weak self] reason in
                guard let self, gen == self.generation else { return }
                self.transportFailed(reason)
            }
            stream = connection
            connection.start()
        }
    }

    private func transportBecameReady() {
        transportReady = true
        reconnectDelay = 2
        scheduleKeepAlive()
        if account.registers {
            sendRegister()
        } else {
            setRegistration(.registered)
            sendWaitingMessages()
        }
        if refreshCallsWhenReady {
            refreshCallsWhenReady = false
            for call in calls.values where call.info.phase == .active { sendReinvite(call) }
        }
    }

    private func transportFailed(_ reason: String) {
        transportReady = false
        keepAlive?.cancel()
        stream?.close()
        stream = nil
        guard running else { return }
        candidateIndex += 1
        sipLog.error("Transport failed for \(self.account.title, privacy: .public): \(reason, privacy: .public)")
        setRegistration(.failed(reason))
        registrationTimer?.cancel()
        reconnect?.cancel()
        let delay = reconnectDelay
        reconnectDelay = min(reconnectDelay * 2, 60)
        reconnect = after(delay) { [weak self] in
            guard let self, self.running else { return }
            self.connectTransport()
        }
    }

    private func tearDownTransport(keepUDPSocket: Bool = false) {
        generation += 1
        transportReady = false
        keepAlive?.cancel()
        stream?.close()
        stream = nil
        if !keepUDPSocket {
            udp?.close()
            udp = nil
        }
        for tx in clientTransactions.values {
            tx.retransmit?.cancel()
        }
    }

    private func scheduleKeepAlive() {
        keepAlive?.cancel()
        let interval: Double = isUDP ? 20 : 45
        keepAlive = after(interval) { [weak self] in
            guard let self, self.transportReady else { return }
            let ping = Data("\r\n\r\n".utf8)
            if self.isUDP, let udp = self.udp, let server = self.serverAddress {
                udp.send(ping, to: server)
            } else {
                self.stream?.send(ping)
            }
            self.scheduleKeepAlive()
        }
    }

    private func send(_ message: SIPMessage, to destination: SocketAddress? = nil) {
        let data = message.serialized()
        if isUDP {
            guard let udp, let target = destination ?? serverAddress else { return }
            SIPTrace.shared.record(outgoing: true, remote: target.description, account: account.title, message: message)
            udp.send(data, to: target)
        } else {
            guard let stream else { return }
            SIPTrace.shared.record(outgoing: true, remote: account.domain, account: account.title, message: message)
            stream.send(data)
        }
    }

    private func receiveDatagram(_ bytes: UnsafeRawBufferPointer, from: SocketAddress) {
        guard bytes.contains(where: { $0 != 13 && $0 != 10 && $0 != 0 }),
              let message = SIPMessage.parse(Data(bytes)) else { return }
        SIPTrace.shared.record(outgoing: false, remote: from.description, account: account.title, message: message)
        handle(message, from: from)
    }

    private func handle(_ message: SIPMessage, from: SocketAddress?) {
        if message.isRequest {
            handleRequest(message, from: from)
        } else {
            handleResponse(message)
        }
    }

    private func isTrusted(_ source: SocketAddress?) -> Bool {
        guard isUDP, let source else { return true }
        return account.acceptCallsFromAnyAddress || trustedIPs.contains(source.ip)
    }

    @discardableResult
    private func after(_ seconds: Double, _ block: @escaping () -> Void) -> DispatchWorkItem {
        let item = DispatchWorkItem(block: block)
        queue.asyncAfter(deadline: .now() + seconds, execute: item)
        return item
    }

    // MARK: - Message building

    private func via(branch: String) -> String {
        "SIP/2.0/\(account.transport.viaToken) \(formatHostPort(localHost, localPort));branch=\(branch);rport"
    }

    private var contactURI: SIPURI {
        var uri = SIPURI(user: account.username, host: contactHost, port: contactPort)
        if !isUDP { uri.params.set("transport", account.transport.uriParam) }
        return uri
    }

    private var contactHeader: String { "<\(contactURI)>" }

    private var accountURI: SIPURI { SIPURI(user: account.username, host: account.domainHost) }

    private var registrarURI: SIPURI {
        SIPURI(user: nil, host: account.domainHost, port: parseHostPort(account.domain)?.port)
    }

    private var localIdentity: NameAddr {
        let name = account.displayName.trimmed
        return NameAddr(displayName: name.isEmpty ? nil : name, uri: accountURI)
    }

    private var preloadedRoutes: [String] {
        let proxy = account.outboundProxy.trimmed
        guard !proxy.isEmpty, let hp = parseHostPort(proxy) else { return [] }
        var uri = SIPURI(user: nil, host: hp.host, port: hp.port)
        if !isUDP { uri.params.set("transport", account.transport.uriParam) }
        uri.params.set("lr", nil)
        return ["<\(uri)>"]
    }

    private func newRequest(_ method: String, uri: SIPURI, from: NameAddr, to: NameAddr, callID: String,
                            cseq: Int, routes: [String]) -> SIPMessage {
        var m = SIPMessage(method: method, uri: uri.description)
        m.add("Via", via(branch: Random.branch()))
        m.add("Max-Forwards", "70")
        for route in routes { m.add("Route", route) }
        m.add("From", from.description)
        m.add("To", to.description)
        m.add("Call-ID", callID)
        m.add("CSeq", "\(cseq) \(method)")
        m.add("User-Agent", PhoneEngine.userAgent)
        return m
    }

    private func inDialogRequest(_ call: SIPCall, _ method: String, cseq: Int? = nil) -> SIPMessage {
        var from = call.localAddress
        from.tag = call.localTag
        var to = call.remoteAddress
        to.tag = call.remoteTag
        let number: Int
        if let cseq {
            number = cseq
        } else {
            call.localCSeq += 1
            number = call.localCSeq
        }
        return newRequest(method, uri: call.remoteTarget, from: from, to: to, callID: call.callID, cseq: number,
                          routes: call.routeSet)
    }

    func targetURI(for input: String) -> SIPURI? {
        let t = input.trimmed
        guard !t.isEmpty else { return nil }
        let lower = t.lowercased()
        if lower.hasPrefix("sip:") || lower.hasPrefix("sips:") { return SIPURI(t) }
        if lower.hasPrefix("tel:") {
            let number = PhoneNumber.dialString(String(t.dropFirst(4).split(separator: ";").first ?? ""))
            return number.isEmpty ? nil : SIPURI(user: number, host: account.domainHost)
        }
        if t.contains("@") { return SIPURI("sip:" + t) }
        let user = PhoneNumber.dialString(t)
        guard !user.isEmpty, !user.contains(where: \.isWhitespace) else { return nil }
        return SIPURI(user: user, host: account.domainHost)
    }

    /// The address to advertise for media: STUN-mapped, then NAT-detected public IP, then local IP.
    private func mediaAddress(for session: MediaSession) -> String {
        if let mapped = session.mappedAddress { return mapped.ip }
        if let publicAddress, publicAddress != localHost { return publicAddress }
        return localHost
    }

    private func authorization(for request: SIPMessage, challenge response: SIPMessage) -> (name: String, value: String)? {
        let proxy = response.statusCode == 407
        let challenges = response.allHeaders(proxy ? "Proxy-Authenticate" : "WWW-Authenticate")
            .compactMap { DigestChallenge(header: $0) }
            .filter(\.isSupported)
        guard let challenge = challenges.first(where: \.prefersSHA256) ?? challenges.first,
              let uri = request.requestURI else { return nil }
        let value = challenge.authorization(method: request.method, uri: uri, username: account.effectiveAuthUsername,
                                            password: password, cnonce: Random.token(16), body: request.body)
        return (proxy ? "Proxy-Authorization" : "Authorization", value)
    }

    // MARK: - Client transactions

    private func sendRequest(_ request: SIPMessage, handler: @escaping (ClientEvent) -> Void) {
        guard let branch = request.topVia?.branch else { return }
        let tx = ClientTransaction(key: branch + "|" + request.method, request: request, handler: handler)
        clientTransactions[tx.key] = tx
        send(request)
        if isUDP { scheduleRetransmit(tx) }
        armTimeout(tx, seconds: timer64T1)
    }

    private func armTimeout(_ tx: ClientTransaction, seconds: Double) {
        tx.timeout?.cancel()
        tx.timeout = after(seconds) { [weak self, weak tx] in
            guard let self, let tx else { return }
            tx.retransmit?.cancel()
            self.clientTransactions[tx.key] = nil
            if tx.state == .trying || tx.state == .proceeding {
                tx.state = .terminated
                tx.handler(.timeout)
            }
        }
    }

    private func scheduleRetransmit(_ tx: ClientTransaction) {
        tx.retransmit = after(tx.interval) { [weak self, weak tx] in
            guard let self, let tx else { return }
            guard tx.state == .trying || (tx.state == .proceeding && !tx.isInvite) else { return }
            self.send(tx.request)
            tx.interval = tx.isInvite ? tx.interval * 2 : min(tx.interval * 2, T2)
            self.scheduleRetransmit(tx)
        }
    }

    /// Sends a request, transparently answering one digest challenge.
    private func sendWithAuth(_ request: SIPMessage, call: SIPCall? = nil, attempt: Int = 0,
                              completion: @escaping (SIPMessage?) -> Void) {
        sendRequest(request) { [weak self] event in
            guard let self else { return }
            switch event {
            case .provisional:
                break
            case .timeout:
                completion(nil)
            case .final(let response):
                if response.statusCode == 401 || response.statusCode == 407, attempt < 2,
                   let auth = self.authorization(for: request, challenge: response) {
                    var next = request
                    next.set(auth.name, auth.value)
                    next.set("Via", self.via(branch: Random.branch()))
                    let number: Int
                    if let call {
                        call.localCSeq += 1
                        number = call.localCSeq
                    } else {
                        number = (request.cseq?.number ?? 1) + 1
                    }
                    next.set("CSeq", "\(number) \(request.method)")
                    self.sendWithAuth(next, call: call, attempt: attempt + 1, completion: completion)
                } else {
                    completion(response)
                }
            }
        }
    }

    private func handleResponse(_ response: SIPMessage) {
        guard let branch = response.topVia?.branch, let cseq = response.cseq else { return }
        let code = response.statusCode
        guard let tx = clientTransactions[branch + "|" + cseq.method] else {
            // A retransmitted 2xx after our ACK: send the ACK again.
            if cseq.method == "INVITE", (200..<300).contains(code), let callID = response.callID,
               let call = calls.values.first(where: { $0.callID == callID }), let ack = call.ack {
                send(ack)
            }
            return
        }
        switch tx.state {
        case .terminated:
            return
        case .completed:
            if tx.isInvite, code >= 300, let ack = tx.ack { send(ack) }
            return
        case .trying, .proceeding:
            if code < 200 {
                tx.state = .proceeding
                if tx.isInvite {
                    tx.retransmit?.cancel()
                    // Once ringing, wait for the far end (or the server's own timeout) for up to 3 minutes.
                    armTimeout(tx, seconds: 180)
                } else if isUDP {
                    tx.interval = T2
                }
                tx.handler(.provisional(response))
                return
            }
            tx.retransmit?.cancel()
            tx.timeout?.cancel()
            if tx.isInvite && code >= 300 {
                let ack = ackForFailure(tx.request, response: response)
                tx.ack = ack
                send(ack)
                tx.state = .completed
                after(isUDP ? timer64T1 : 0.1) { [weak self, weak tx] in
                    guard let self, let tx else { return }
                    self.clientTransactions[tx.key] = nil
                }
            } else {
                tx.state = .terminated
                clientTransactions[tx.key] = nil
            }
            tx.handler(.final(response))
        }
    }

    private func ackForFailure(_ invite: SIPMessage, response: SIPMessage) -> SIPMessage {
        var ack = SIPMessage(method: "ACK", uri: invite.requestURI ?? "")
        if let via = invite.allHeaders("Via").first { ack.add("Via", via) }
        ack.add("Max-Forwards", "70")
        for route in invite.allHeaders("Route") { ack.add("Route", route) }
        if let from = invite.header("From") { ack.add("From", from) }
        if let to = response.header("To") { ack.add("To", to) }
        if let callID = invite.header("Call-ID") { ack.add("Call-ID", callID) }
        ack.add("CSeq", "\(invite.cseq?.number ?? 1) ACK")
        ack.add("User-Agent", PhoneEngine.userAgent)
        return ack
    }

    // MARK: - Server transactions

    private func respond(_ tx: ServerTransaction, _ response: SIPMessage) {
        var response = response
        if response.header("User-Agent") == nil { response.add("User-Agent", PhoneEngine.userAgent) }
        tx.lastResponse = response
        send(response, to: tx.source)
        guard response.statusCode >= 200, !tx.finalSent else { return }
        tx.finalSent = true
        if tx.request.method == "INVITE" && response.statusCode >= 300 && isUDP {
            retransmitFinal(tx)
        }
        tx.cleanup = after(timer64T1) { [weak self, weak tx] in
            guard let self, let tx else { return }
            tx.retransmit?.cancel()
            self.serverTransactions[tx.key] = nil
        }
    }

    private func respond(_ tx: ServerTransaction, code: Int, reason: String? = nil, toTag: String? = nil,
                         configure: ((inout SIPMessage) -> Void)? = nil) {
        var response = SIPMessage.response(to: tx.request, code: code, reason: reason, toTag: toTag)
        configure?(&response)
        respond(tx, response)
    }

    private func retransmitFinal(_ tx: ServerTransaction) {
        tx.retransmit = after(tx.interval) { [weak self, weak tx] in
            guard let self, let tx, let response = tx.lastResponse else { return }
            self.send(response, to: tx.source)
            tx.interval = min(tx.interval * 2, T2)
            self.retransmitFinal(tx)
        }
    }

    private func handleRequest(_ request: SIPMessage, from source: SocketAddress?) {
        guard let via = request.topVia, let cseq = request.cseq, let callID = request.callID else { return }
        let method = request.method
        let branch = via.branch ?? "\(callID)-\(cseq.number)-\(via.host)"

        if method == "ACK" {
            if let tx = serverTransactions[branch + "|INVITE"], let last = tx.lastResponse, last.statusCode >= 300 {
                tx.retransmit?.cancel()
                return
            }
            handleAck(request)
            return
        }

        let key = branch + "|" + method
        if let existing = serverTransactions[key] {
            if let last = existing.lastResponse { send(last, to: existing.source) }
            return
        }

        // Out-of-dialog requests from unknown hosts are SIP scanners or "ghost calls": ignore them.
        if request.to?.tag == nil, method != "CANCEL", !isTrusted(source) {
            SIPTrace.shared.note("Ignored \(method) from untrusted address \(source?.description ?? "?")", account: account.title)
            return
        }

        let tx = ServerTransaction(key: key, request: request, source: source)
        serverTransactions[key] = tx

        switch method {
        case "INVITE":
            if request.to?.tag != nil {
                if let call = dialog(for: request) { handleReinvite(request, tx, call) } else { respond(tx, code: 481) }
            } else {
                handleNewInvite(request, tx)
            }
        case "CANCEL": handleCancel(request, tx, branch: branch)
        case "BYE": handleBye(request, tx)
        case "MESSAGE": handleMessage(request, tx)
        case "NOTIFY": handleNotify(request, tx)
        case "REFER": handleRefer(request, tx)
        case "UPDATE": handleUpdate(request, tx)
        case "INFO":
            respond(tx, code: dialog(for: request) == nil ? 481 : 200)
        case "OPTIONS":
            respond(tx, code: 200) { [allowHeader, supportedHeader, contactHeader] r in
                r.add("Allow", allowHeader)
                r.add("Supported", supportedHeader)
                r.add("Accept", "application/sdp, text/plain, message/cpim")
                r.add("Contact", contactHeader)
            }
        case "SUBSCRIBE":
            respond(tx, code: 489)
        default:
            respond(tx, code: 405) { [allowHeader] r in r.add("Allow", allowHeader) }
        }
    }

    private func dialog(for request: SIPMessage) -> SIPCall? {
        guard let callID = request.callID else { return nil }
        let toTag = request.to?.tag
        let fromTag = request.from?.tag
        return calls.values.first { call in
            call.callID == callID
                && (toTag == nil || toTag == call.localTag)
                && (call.remoteTag == nil || fromTag == call.remoteTag)
        }
    }

    // MARK: - Registration

    private func sendRegister(expires requested: Int? = nil, authorization: (name: String, value: String)? = nil,
                              attempt: Int = 0, completion: (() -> Void)? = nil) {
        guard transportReady else { return }
        let expires = requested ?? max(60, account.registrationInterval)
        registrationCSeq += 1
        var from = localIdentity
        from.tag = registrationTag
        var request = newRequest("REGISTER", uri: registrarURI, from: from, to: localIdentity,
                                 callID: registrationCallID, cseq: registrationCSeq, routes: preloadedRoutes)
        var contacts = [contactHeader]
        if let staleContact, expires > 0, staleContact != contactHeader { contacts.append("\(staleContact);expires=0") }
        request.add("Contact", contacts.joined(separator: ", "))
        request.add("Expires", "\(expires)")
        request.add("Allow", allowHeader)
        if let authorization { request.add(authorization.name, authorization.value) }
        registrationTimer?.cancel()
        if expires > 0 && registration != .registered { setRegistration(.connecting) }

        sendRequest(request) { [weak self] event in
            guard let self else { return }
            switch event {
            case .provisional:
                break
            case .timeout:
                if let completion { completion(); return }
                self.registrationFailed("No response from server", reconnectTransport: true)
            case .final(let response):
                if expires == 0 && !(response.statusCode == 401 || response.statusCode == 407) {
                    completion?()
                    return
                }
                self.handleRegisterResponse(response, request: request, expires: expires, attempt: attempt, completion: completion)
            }
        }
    }

    private func handleRegisterResponse(_ response: SIPMessage, request: SIPMessage, expires: Int, attempt: Int,
                                        completion: (() -> Void)?) {
        let code = response.statusCode
        if (200..<300).contains(code) {
            staleContact = nil
            if let via = response.topVia {
                if let received = via.received { publicAddress = received }
                // NAT: re-register with the address the server actually sees.
                if isUDP, natRewrites < 3, via.received != nil || via.rport != nil {
                    let seenHost = via.received ?? via.host
                    let seenPort = via.rport ?? localPort
                    if seenHost != contactHost || seenPort != contactPort {
                        staleContact = contactHeader
                        contactHost = seenHost
                        contactPort = seenPort
                        natRewrites += 1
                        sipLog.info("NAT detected; contact is now \(seenHost, privacy: .public):\(seenPort, privacy: .public)")
                        sendRegister()
                        return
                    }
                }
            }
            let granted = grantedExpiry(response, requested: expires)
            registrationRetryDelay = 5
            setRegistration(.registered)
            sendWaitingMessages()
            let refresh = max(15, Double(granted) * 0.85)
            registrationTimer = after(refresh) { [weak self] in self?.sendRegister() }
        } else if code == 401 || code == 407 {
            let stale = response.allHeaders(code == 407 ? "Proxy-Authenticate" : "WWW-Authenticate")
                .compactMap { DigestChallenge(header: $0) }.contains { $0.stale }
            if attempt < (stale ? 3 : 1) || attempt == 0, let auth = authorization(for: request, challenge: response) {
                sendRegister(expires: expires, authorization: auth, attempt: attempt + 1, completion: completion)
            } else if expires == 0 {
                completion?()
            } else {
                registrationFailed("Wrong username or password", minimumDelay: 60)
            }
        } else if code == 423, let minimum = response.header("Min-Expires").flatMap({ Int($0.trimmed) }) {
            sendRegister(expires: minimum, attempt: attempt, completion: completion)
        } else {
            let message: String
            switch code {
            case 403: message = "Sign-in refused — check username and password"
            case 404: message = "Unknown user on this server"
            case 408, 480, 500, 502, 503, 504: message = "Server unavailable (\(code))"
            default: message = "\(response.reasonPhrase) (\(code))"
            }
            registrationFailed(message, minimumDelay: code == 403 ? 60 : 0)
        }
    }

    private func grantedExpiry(_ response: SIPMessage, requested: Int) -> Int {
        for value in response.headerValues("Contact") {
            guard let contact = NameAddr(value), contact.uri.host == contactHost,
                  (contact.uri.port ?? 5060) == contactPort,
                  let expires = contact.params.value("expires").flatMap({ Int($0) }) else { continue }
            return expires
        }
        if let header = response.header("Expires").flatMap({ Int($0.trimmed) }) { return header }
        return requested
    }

    private func registrationFailed(_ message: String, reconnectTransport: Bool = false, minimumDelay: Double = 0) {
        setRegistration(.failed(message))
        registrationTimer?.cancel()
        guard running else { return }
        let delay = max(registrationRetryDelay, minimumDelay)
        registrationRetryDelay = min(registrationRetryDelay * 2, 300)
        registrationTimer = after(delay) { [weak self] in
            guard let self, self.running else { return }
            if reconnectTransport || !self.transportReady {
                self.connectTransport()
            } else {
                self.sendRegister()
            }
        }
    }

    private func setRegistration(_ state: RegistrationState) {
        guard state != registration else { return }
        registration = state
        guard running else { return }
        let events = self.events
        DispatchQueue.main.async { events(.registration(state)) }
    }

    // MARK: - Audio negotiation

    /// Our offer for a call, with the encryption it already uses or else what the account asks for.
    /// `canRetry` is for an offer that we can follow with a plain one if it's refused.
    private func makeOffer(for call: SIPCall, session: MediaSession, codecs: [AudioCodec], canRetry: Bool = false) -> SessionDescription {
        if let current = call.negotiated {
            call.cryptoOffer = current.encryption.map { .init(profile: $0.profile, crypto: SDPCrypto(tag: $0.tag, key: $0.keys.local)) }
        } else if account.encryption == .off || call.encryptionRefused {
            call.cryptoOffer = nil
        } else {
            let insist = account.encryption == .required || canRetry
            call.cryptoOffer = .init(profile: insist ? .secure : .plain, crypto: SDPCrypto(tag: 1, key: .random(.aes128Tag80)))
        }
        return SDPNegotiator.offer(sessionID: call.sdpSessionID, version: call.sdpVersion, address: mediaAddress(for: session),
                                   port: session.localPort, codecs: codecs, direction: call.localHold ? .sendonly : .sendrecv,
                                   crypto: call.cryptoOffer)
    }

    /// Our answer to an offer, or nil when it has nothing we can accept.
    private func makeAnswer(to offer: SessionDescription, for call: SIPCall, session: MediaSession) -> (SessionDescription, NegotiatedAudio)? {
        SDPNegotiator.answer(to: offer, sessionID: call.sdpSessionID, version: call.sdpVersion, address: mediaAddress(for: session),
                             port: session.localPort, codecs: engine.codecs, localHold: call.localHold,
                             encryption: account.encryption, localKey: call.localKey)
    }

    /// The far end's answer to our latest offer, or nil when there is none we can use.
    private func readAnswer(in message: SIPMessage, for call: SIPCall) -> NegotiatedAudio? {
        guard message.hasSDP, let sdp = SessionDescription(parsing: message.bodyText) else { return nil }
        return SDPNegotiator.negotiate(answer: sdp, codecs: engine.codecs, localHold: call.localHold, crypto: call.cryptoOffer,
                                       encryption: account.encryption)
    }

    /// Switches a call's audio over to what was agreed.
    private func use(_ audio: NegotiatedAudio, for call: SIPCall) {
        call.negotiated = audio
        call.info.codec = audio.codec
        call.info.isEncrypted = audio.encryption != nil
        call.info.isRemoteOnHold = audio.remoteHold
        call.media?.apply(audio)
    }

    /// Why a call has no audio. Codecs nearly always match, so with required encryption that is the reason to give.
    private var noAudioReason: CallEndReason { account.encryption == .required ? .notEncrypted : .incompatibleMedia }

    // MARK: - Outgoing calls

    private func startCall(id: UUID, target: String, referrer: SIPCall?, replaces: Replaces? = nil) {
        let uri = targetURI(for: target)
        let info = CallInfo(id: id, accountID: account.id, direction: .outgoing, remoteName: nil,
                            remoteUser: uri?.user ?? uri?.host ?? target, remoteURI: uri?.description ?? target,
                            phase: .calling, startedAt: Date(), isSetupEncrypted: account.transport == .tls,
                            transferredFrom: referrer?.id)
        let call = SIPCall(info: info, callID: Random.callID(), localAddress: localIdentity,
                           remoteAddress: NameAddr(uri: uri ?? accountURI), remoteTarget: uri ?? accountURI)
        call.referrer = referrer
        call.replaces = replaces
        calls[id] = call
        emit(call)

        guard uri != nil else { end(call, .invalidNumber); return }
        guard transportReady else { end(call, .notConnected); return }

        media.makeSession(stunServer: account.stunServer) { [weak self] result in
            guard let self else { return }
            self.queue.async {
                switch result {
                case .failure(let error):
                    self.end(call, .failed("Audio unavailable: \(error.localizedDescription)"))
                case .success(let session):
                    if call.isEnded {
                        session.close()
                        return
                    }
                    call.media = session
                    self.sendInvite(call)
                }
            }
        }
    }

    private func sendInvite(_ call: SIPCall, authorization: (name: String, value: String)? = nil) {
        guard let session = call.media else { return }
        call.localCSeq += 1
        let offer = makeOffer(for: call, session: session, codecs: engine.codecs, canRetry: true)
        var from = call.localAddress
        from.tag = call.localTag
        var request = newRequest("INVITE", uri: call.remoteTarget, from: from, to: call.remoteAddress,
                                 callID: call.callID, cseq: call.localCSeq, routes: preloadedRoutes)
        request.add("Contact", contactHeader)
        request.add("Allow", allowHeader)
        request.add("Supported", supportedHeader)
        if let replaces = call.replaces { request.add("Replaces", replaces.description) }
        if let authorization { request.add(authorization.name, authorization.value) }
        request.add("Content-Type", "application/sdp")
        request.body = Data(offer.text.utf8)
        call.invite = request
        call.gotProvisional = false
        call.cancelSent = false
        sendRequest(request) { [weak self, weak call] event in
            guard let self, let call else { return }
            self.handleInviteEvent(call, request: request, event: event)
        }
    }

    private func handleInviteEvent(_ call: SIPCall, request: SIPMessage, event: ClientEvent) {
        switch event {
        case .provisional(let response):
            call.gotProvisional = true
            if call.cancelRequested {
                sendCancel(call)
                return
            }
            guard response.statusCode > 100, !call.isEnded else { return }
            if let tag = response.to?.tag { call.remoteTag = tag }
            if let negotiated = readAnswer(in: response, for: call) {
                use(negotiated, for: call)
                call.media?.setRingback(false)
                call.info.phase = .earlyMedia
            } else if call.info.phase == .calling {
                call.info.phase = .ringing
                call.media?.setRingback(true)
            }
            emit(call)

        case .final(let response):
            let code = response.statusCode
            if (200..<300).contains(code) {
                confirmOutgoing(call, response: response)
                return
            }
            if call.cancelRequested || call.isEnded { return }
            if code == 401 || code == 407, call.inviteAuthAttempts < 2,
               let auth = authorization(for: request, challenge: response) {
                call.inviteAuthAttempts += 1
                sendInvite(call, authorization: auth)
                return
            }
            if code == 301 || code == 302, call.redirects < 2, let target = response.contact?.uri {
                call.redirects += 1
                call.remoteTarget = target
                sendInvite(call)
                return
            }
            if [415, 488, 606].contains(code), call.cryptoOffer != nil, account.encryption == .whenAvailable {
                call.encryptionRefused = true
                call.negotiated = nil
                call.inviteAuthAttempts = 0
                sendInvite(call)
                return
            }
            end(call, endReason(for: response))

        case .timeout:
            if call.cancelRequested || call.isEnded { return }
            if call.gotProvisional {
                sendCancel(call)
                end(call, .noAnswer)
            } else {
                end(call, .noResponse)
            }
        }
    }

    private func endReason(for response: SIPMessage) -> CallEndReason {
        switch response.statusCode {
        case 486, 600: return .busy
        case 603: return .declined
        case 404, 604: return .notFound
        case 484: return .invalidNumber
        case 480: return .unavailable
        case 408: return .noAnswer
        case 487: return .cancelled
        case 415, 488, 606: return noAudioReason
        case 401, 407: return .authenticationFailed
        default: return .rejected(response.statusCode, response.reasonPhrase)
        }
    }

    private func confirmOutgoing(_ call: SIPCall, response: SIPMessage) {
        call.remoteTag = response.to?.tag
        if let target = response.contact?.uri { call.remoteTarget = target }
        call.routeSet = response.headerValues("Record-Route").reversed()
        let ack = inDialogRequest(call, "ACK", cseq: response.cseq?.number ?? call.localCSeq)
        call.ack = ack
        send(ack)

        if call.cancelRequested || call.isEnded {
            // We hung up while the answer was in flight.
            sendBye(call)
            return
        }
        if let negotiated = readAnswer(in: response, for: call) { use(negotiated, for: call) }
        guard call.negotiated != nil else {
            sendBye(call)
            end(call, noAudioReason)
            return
        }
        call.media?.setRingback(false)
        call.info.phase = .active
        call.info.connectedAt = Date()
        emit(call)
        notifyReferrer(of: call, status: "200 OK")
    }

    private func sendCancel(_ call: SIPCall) {
        guard let invite = call.invite, !call.cancelSent else { return }
        call.cancelSent = true
        var cancel = SIPMessage(method: "CANCEL", uri: invite.requestURI ?? "")
        if let via = invite.allHeaders("Via").first { cancel.add("Via", via) }
        cancel.add("Max-Forwards", "70")
        for route in invite.allHeaders("Route") { cancel.add("Route", route) }
        if let from = invite.header("From") { cancel.add("From", from) }
        if let to = invite.header("To") { cancel.add("To", to) }
        cancel.add("Call-ID", call.callID)
        cancel.add("CSeq", "\(invite.cseq?.number ?? call.localCSeq) CANCEL")
        cancel.add("User-Agent", PhoneEngine.userAgent)
        sendRequest(cancel) { _ in }
    }

    private func sendBye(_ call: SIPCall) {
        let bye = inDialogRequest(call, "BYE")
        sendWithAuth(bye, call: call) { _ in }
    }

    // MARK: - Incoming calls

    private func handleNewInvite(_ request: SIPMessage, _ tx: ServerTransaction) {
        guard let from = request.from, let fromTag = from.tag, let to = request.to,
              let callID = request.callID else {
            respond(tx, code: 400)
            return
        }
        if calls.values.contains(where: { $0.callID == callID && $0.remoteTag == fromTag }) {
            respond(tx, code: 482)
            return
        }
        var replaced: SIPCall?
        let replaces = request.allHeaders("Replaces")
        if !replaces.isEmpty {
            switch callToReplace(replaces) {
            case .success(let found): replaced = found
            case .failure(let refusal):
                respond(tx, code: refusal.code, toTag: Random.tag())
                return
            }
        }
        respond(tx, code: 100)

        let identity = callerIdentity(request) ?? from.withoutParams
        let info = CallInfo(id: UUID(), accountID: account.id, direction: .incoming, remoteName: identity.displayName,
                            remoteUser: identity.uri.user ?? identity.uri.host, remoteURI: identity.uri.description,
                            phase: .incoming, startedAt: Date(), isSetupEncrypted: account.transport == .tls,
                            transferredFrom: replaced?.id)
        let call = SIPCall(info: info, callID: callID, localAddress: to.withoutParams, remoteAddress: from.withoutParams,
                           remoteTarget: request.contact?.uri ?? from.uri)
        call.remoteTag = fromTag
        call.routeSet = request.headerValues("Record-Route")
        call.inviteTx = tx
        call.replacing = replaced

        if request.hasSDP {
            let offer = SessionDescription(parsing: request.bodyText)
            func canAnswer(_ encryption: MediaEncryption) -> Bool {
                offer.flatMap {
                    SDPNegotiator.answer(to: $0, sessionID: 1, version: 1, address: "0.0.0.0", port: 9,
                                         codecs: engine.codecs, localHold: false, encryption: encryption)
                } != nil
            }
            guard canAnswer(account.encryption) else {
                respond(tx, code: 488, toTag: call.localTag)
                if canAnswer(.off) {
                    // Refused for not being encrypted. It never rings, but Recents should show who tried.
                    call.info.phase = .ended(.notEncrypted)
                    call.info.endedAt = Date()
                    emit(call)
                }
                return
            }
            call.remoteOffer = offer
        }
        calls[call.id] = call

        if replaced != nil {
            // We're already on the phone with someone who is handing us over, so there is nothing to ask.
            call.answerPending = true
        } else {
            respond(tx, code: 180, toTag: call.localTag) { [allowHeader, contactHeader] r in
                r.add("Contact", contactHeader)
                r.add("Allow", allowHeader)
            }
            let info2 = call.info
            let events = self.events
            DispatchQueue.main.async { events(.incomingCall(info2)) }
        }

        media.makeSession(stunServer: account.stunServer) { [weak self] result in
            guard let self else { return }
            self.queue.async {
                switch result {
                case .failure(let error):
                    if !call.isEnded {
                        self.respond(tx, code: 500, toTag: call.localTag)
                        self.end(call, .failed("Audio unavailable: \(error.localizedDescription)"))
                    }
                case .success(let session):
                    if call.isEnded {
                        session.close()
                        return
                    }
                    call.media = session
                    if call.answerPending { self.answerInternal(call) }
                }
            }
        }
    }

    private struct Refusal: Error {
        var code: Int
    }

    /// The call an INVITE wants to take the place of (RFC 3891 section 3).
    private func callToReplace(_ headers: [String]) -> Result<SIPCall, Refusal> {
        guard headers.count == 1, let replaces = Replaces(headers[0]) else { return .failure(Refusal(code: 400)) }
        let match = calls.values.first {
            $0.callID == replaces.callID && $0.localTag == replaces.toTag && $0.remoteTag == replaces.fromTag
        }
        guard let match else { return .failure(Refusal(code: 481)) }
        switch match.info.phase {
        case .active: return replaces.earlyOnly ? .failure(Refusal(code: 486)) : .success(match)
        case .ended: return .failure(Refusal(code: 603))
        default: return .failure(Refusal(code: 481)) // still ringing
        }
    }

    private func callerIdentity(_ request: SIPMessage) -> NameAddr? {
        for header in ["P-Asserted-Identity", "Remote-Party-ID"] {
            if let value = request.headerValues(header).first, var identity = NameAddr(value) {
                if identity.displayName == nil { identity.displayName = request.from?.displayName }
                return identity.withoutParams
            }
        }
        return request.from?.withoutParams
    }

    private func answerInternal(_ call: SIPCall) {
        guard call.info.phase == .incoming, let tx = call.inviteTx else { return }
        guard let session = call.media else {
            call.answerPending = true
            return
        }
        if let replaced = call.replacing {
            guard !replaced.isEnded else {
                respond(tx, code: 603, toTag: call.localTag)
                end(call, .declined)
                return
            }
            // Someone who muted themselves or stepped away must not suddenly be heard.
            call.info.isMuted = replaced.info.isMuted
            call.localHold = replaced.localHold
            call.info.isOnHold = replaced.localHold
            session.setMuted(call.info.isMuted)
            session.setHeld(call.localHold)
        }
        let body: SessionDescription
        if let offer = call.remoteOffer {
            guard let (answer, negotiated) = makeAnswer(to: offer, for: call, session: session) else {
                respond(tx, code: 488, toTag: call.localTag)
                end(call, noAudioReason)
                return
            }
            body = answer
            use(negotiated, for: call)
        } else {
            body = makeOffer(for: call, session: session, codecs: engine.codecs)
            call.awaitingAckSDP = true
        }
        var ok = SIPMessage.response(to: tx.request, code: 200, toTag: call.localTag)
        ok.add("Contact", contactHeader)
        ok.add("Allow", allowHeader)
        ok.add("Supported", supportedHeader)
        ok.add("Content-Type", "application/sdp")
        ok.body = Data(body.text.utf8)
        respond(tx, ok)
        startOKRetransmission(call, ok: ok, destination: tx.source)
        call.info.phase = .active
        call.info.connectedAt = Date()
        let replaced = call.replacing
        call.replacing = nil
        emit(call)
        if let replaced {
            sendBye(replaced)
            end(replaced, .transferred)
        }
    }

    private func startOKRetransmission(_ call: SIPCall, ok: SIPMessage, destination: SocketAddress?) {
        call.okRetransmit?.cancel()
        call.lastOK = ok
        call.okDestination = destination
        call.okInterval = T1
        call.okStarted = Date()
        scheduleOKRetransmit(call)
    }

    private func scheduleOKRetransmit(_ call: SIPCall) {
        call.okRetransmit = after(isUDP ? call.okInterval : timer64T1) { [weak self, weak call] in
            guard let self, let call, let ok = call.lastOK else { return }
            if Date().timeIntervalSince(call.okStarted) >= timer64T1 - 0.1 {
                call.lastOK = nil
                if !call.isEnded {
                    self.sendBye(call)
                    self.end(call, .failed("The call could not be connected"))
                }
                return
            }
            self.send(ok, to: call.okDestination)
            call.okInterval = min(call.okInterval * 2, T2)
            self.scheduleOKRetransmit(call)
        }
    }

    private func handleAck(_ request: SIPMessage) {
        guard let call = dialog(for: request) else { return }
        call.okRetransmit?.cancel()
        call.lastOK = nil
        guard call.awaitingAckSDP, request.hasSDP, !call.isEnded else { return }
        call.awaitingAckSDP = false
        if let negotiated = readAnswer(in: request, for: call) {
            use(negotiated, for: call)
            emit(call)
        } else if call.negotiated == nil {
            sendBye(call)
            end(call, noAudioReason)
        }
    }

    private func declineInternal(_ call: SIPCall) {
        guard call.info.phase == .incoming, let tx = call.inviteTx else { return }
        respond(tx, code: 486, toTag: call.localTag)
        end(call, .declined)
    }

    private func hangupInternal(_ call: SIPCall) {
        switch call.info.phase {
        case .incoming:
            declineInternal(call)
        case .calling, .ringing, .earlyMedia:
            call.cancelRequested = true
            if call.gotProvisional { sendCancel(call) }
            end(call, .cancelled)
        case .active:
            sendBye(call)
            end(call, .localHangup)
        case .ended:
            break
        }
    }

    private func handleCancel(_ request: SIPMessage, _ tx: ServerTransaction, branch: String) {
        guard let inviteTx = serverTransactions[branch + "|INVITE"] else {
            respond(tx, code: 481)
            return
        }
        respond(tx, code: 200)
        guard let call = calls.values.first(where: { $0.inviteTx === inviteTx }), call.info.phase == .incoming else { return }
        let reason = request.header("Reason")?.lowercased() ?? ""
        let elsewhere = reason.contains("cause=200") || reason.contains("elsewhere")
        respond(inviteTx, code: 487, toTag: call.localTag)
        end(call, elsewhere ? .answeredElsewhere : .missed)
    }

    private func handleBye(_ request: SIPMessage, _ tx: ServerTransaction) {
        guard let call = dialog(for: request) else {
            respond(tx, code: 481)
            return
        }
        respond(tx, code: 200)
        end(call, call.info.phase == .incoming ? .missed : .remoteHangup)
    }

    private func end(_ call: SIPCall, _ reason: CallEndReason) {
        guard !call.isEnded else { return }
        call.info.phase = .ended(reason)
        call.info.endedAt = Date()
        call.okRetransmit?.cancel()
        call.transferTimer?.cancel()
        call.media?.close()
        call.media = nil
        emit(call)
        if call.info.direction == .outgoing, call.info.connectedAt == nil {
            let status: String
            switch reason {
            case .busy: status = "486 Busy Here"
            case .declined: status = "603 Decline"
            case .notFound: status = "404 Not Found"
            case .notEncrypted, .incompatibleMedia: status = "488 Not Acceptable Here"
            case .rejected(let code, let reason): status = "\(code) \(reason)"
            default: status = "487 Request Terminated"
            }
            notifyReferrer(of: call, status: status)
        }
        if let partner = call.transferPartner, partner.info.transfer == .inProgress, !partner.isEnded {
            // They hung up, or have been connected already. If so, we'll still be told.
            partner.info.transfer = .none
            emit(partner)
        }
        call.removal = after(timer64T1) { [weak self] in
            self?.calls[call.id] = nil
        }
    }

    // MARK: - Mid-call

    private func setHoldInternal(_ call: SIPCall, _ hold: Bool) {
        guard call.info.phase == .active, call.localHold != hold else { return }
        if call.reinviteInFlight {
            call.queuedHold = hold
            return
        }
        call.localHold = hold
        call.info.isOnHold = hold
        call.media?.setHeld(hold)
        emit(call)
        sendReinvite(call)
    }

    private func sendReinvite(_ call: SIPCall) {
        guard let session = call.media, !call.isEnded else { return }
        call.reinviteInFlight = true
        call.sdpVersion += 1
        let codecs = call.negotiated.map { [$0.codec] } ?? engine.codecs
        let offer = makeOffer(for: call, session: session, codecs: codecs)
        var request = inDialogRequest(call, "INVITE")
        request.add("Contact", contactHeader)
        request.add("Allow", allowHeader)
        request.add("Content-Type", "application/sdp")
        request.body = Data(offer.text.utf8)
        sendWithAuth(request, call: call) { [weak self, weak call] response in
            guard let self, let call else { return }
            call.reinviteInFlight = false
            if let response, (200..<300).contains(response.statusCode) {
                let ack = self.inDialogRequest(call, "ACK", cseq: response.cseq?.number)
                call.ack = ack
                self.send(ack)
                guard !call.isEnded else { return }
                if let target = response.contact?.uri { call.remoteTarget = target }
                if let negotiated = self.readAnswer(in: response, for: call) { self.use(negotiated, for: call) }
            } else if response?.statusCode == 491 {
                self.after(Double.random(in: 2.1...4.0)) { [weak self, weak call] in
                    guard let self, let call, !call.isEnded else { return }
                    self.sendReinvite(call)
                }
                return
            } else if !call.isEnded {
                // The far end refused the change; show the state we're really in.
                call.localHold.toggle()
                call.info.isOnHold = call.localHold
                call.media?.setHeld(call.localHold)
            }
            guard !call.isEnded else { return }
            self.emit(call)
            if let queued = call.queuedHold {
                call.queuedHold = nil
                self.setHoldInternal(call, queued)
            }
        }
    }

    private func handleReinvite(_ request: SIPMessage, _ tx: ServerTransaction, _ call: SIPCall) {
        guard !call.isEnded, let session = call.media else {
            respond(tx, code: 481)
            return
        }
        if call.reinviteInFlight || call.lastOK != nil {
            respond(tx, code: 491)
            return
        }
        if let target = request.contact?.uri { call.remoteTarget = target }
        call.sdpVersion += 1
        let body: SessionDescription
        if request.hasSDP {
            guard let offer = SessionDescription(parsing: request.bodyText),
                  let (answer, negotiated) = makeAnswer(to: offer, for: call, session: session) else {
                respond(tx, code: 488)
                return
            }
            body = answer
            use(negotiated, for: call)
        } else {
            let codecs = call.negotiated.map { [$0.codec] } ?? engine.codecs
            body = makeOffer(for: call, session: session, codecs: codecs)
            call.awaitingAckSDP = true
        }
        var ok = SIPMessage.response(to: request, code: 200)
        ok.add("Contact", contactHeader)
        ok.add("Allow", allowHeader)
        ok.add("Content-Type", "application/sdp")
        ok.body = Data(body.text.utf8)
        respond(tx, ok)
        startOKRetransmission(call, ok: ok, destination: tx.source)
        emit(call)
    }

    private func handleUpdate(_ request: SIPMessage, _ tx: ServerTransaction) {
        guard let call = dialog(for: request), !call.isEnded else {
            respond(tx, code: 481)
            return
        }
        guard request.hasSDP, let session = call.media else {
            respond(tx, code: 200) { [contactHeader] r in r.add("Contact", contactHeader) }
            return
        }
        call.sdpVersion += 1
        guard let offer = SessionDescription(parsing: request.bodyText),
              let (answer, negotiated) = makeAnswer(to: offer, for: call, session: session) else {
            respond(tx, code: 488)
            return
        }
        use(negotiated, for: call)
        respond(tx, code: 200) { [contactHeader] r in
            r.add("Contact", contactHeader)
            r.add("Content-Type", "application/sdp")
            r.body = Data(answer.text.utf8)
        }
        emit(call)
    }

    private func sendDTMFInternal(_ call: SIPCall, _ digit: Character) {
        guard call.info.phase == .active || call.info.phase == .earlyMedia else { return }
        if call.negotiated?.dtmfPayloadType != nil {
            call.media?.sendDTMF(digit)
        } else {
            media.playKeypadFeedback(digit)
            var request = inDialogRequest(call, "INFO")
            request.add("Content-Type", "application/dtmf-relay")
            request.body = Data("Signal=\(digit)\r\nDuration=160\r\n".utf8)
            sendWithAuth(request, call: call) { _ in }
        }
    }

    // MARK: - Transfer

    private func transferInternal(_ call: SIPCall, to target: String) {
        guard call.info.phase == .active, let uri = targetURI(for: target) else { return }
        call.transferPartner = nil
        sendRefer(call, to: uri) { [weak self, weak call] in
            guard let self, let call, !call.isEnded else { return }
            self.completeTransfer(call)
        }
    }

    private func transferInternal(_ call: SIPCall, toCall other: SIPCall) {
        guard call !== other, call.info.phase == .active, other.info.phase == .active, let otherTag = other.remoteTag,
              call.info.transfer != .inProgress, other.info.transfer != .inProgress else { return }
        var uri = other.remoteAddress.uri
        uri.headers = Replaces(callID: other.callID, toTag: otherTag, fromTag: other.localTag).uriHeader
        call.transferPartner = other
        sendRefer(call, to: uri) { [weak self, weak call] in
            guard let self, let call, !call.isEnded else { return }
            // Only the other call making way for theirs shows that they've been connected.
            if other.isEnded { self.completeTransfer(call) } else { self.setTransfer(call, .failed("No response")) }
        }
    }

    /// Asks the far end to call `uri`. The outcome arrives in a NOTIFY; `unanswered` runs if the server
    /// accepts but never sends one.
    private func sendRefer(_ call: SIPCall, to uri: SIPURI, unanswered: @escaping () -> Void) {
        var request = inDialogRequest(call, "REFER")
        request.add("Refer-To", "<\(uri)>")
        request.add("Referred-By", "<\(accountURI)>")
        request.add("Contact", contactHeader)
        setTransfer(call, .inProgress)
        sendWithAuth(request, call: call) { [weak self, weak call] response in
            guard let self, let call, !call.isEnded else { return }
            guard let response, (200..<300).contains(response.statusCode) else {
                self.setTransfer(call, .failed(response.map { "\($0.reasonPhrase) (\($0.statusCode))" } ?? "No response"))
                return
            }
            guard call.info.transfer == .inProgress else { return } // the NOTIFY came first
            call.transferTimer = self.after(10, unanswered)
        }
    }

    /// Both calls of an attended transfer show how it's going.
    private func setTransfer(_ call: SIPCall, _ state: TransferState) {
        for call in [call, call.transferPartner].compactMap({ $0 }) where !call.isEnded {
            call.info.transfer = state
            emit(call)
        }
    }

    private func completeTransfer(_ call: SIPCall) {
        call.transferTimer?.cancel()
        let partner = call.transferPartner
        call.transferPartner = nil
        for call in [call, partner].compactMap({ $0 }) where !call.isEnded {
            sendBye(call)
            end(call, .transferred)
        }
    }

    private func handleRefer(_ request: SIPMessage, _ tx: ServerTransaction) {
        guard let call = dialog(for: request), !call.isEnded else {
            respond(tx, code: 481)
            return
        }
        guard let referTo = request.header("Refer-To").flatMap(NameAddr.init) else {
            respond(tx, code: 400)
            return
        }
        respond(tx, code: 202) { [contactHeader] r in r.add("Contact", contactHeader) }
        sendReferNotify(call, status: "100 Trying", terminated: false)
        var target = referTo.uri
        target.headers = nil
        if call.info.phase == .active && !call.localHold {
            call.heldForTransfer = true
            setHoldInternal(call, true)
        }
        startCall(id: UUID(), target: target.description, referrer: call,
                  replaces: referTo.uri.headers.flatMap { Replaces(uriHeaders: $0) })
    }

    private func notifyReferrer(of call: SIPCall, status: String) {
        guard let referrer = call.referrer else { return }
        call.referrer = nil
        guard !referrer.isEnded else { return }
        sendReferNotify(referrer, status: status, terminated: true)
        if call.isEnded, referrer.heldForTransfer { setHoldInternal(referrer, false) }
        referrer.heldForTransfer = false
    }

    private func sendReferNotify(_ call: SIPCall, status: String, terminated: Bool) {
        var request = inDialogRequest(call, "NOTIFY")
        request.add("Event", "refer")
        request.add("Subscription-State", terminated ? "terminated;reason=noresource" : "active;expires=60")
        request.add("Contact", contactHeader)
        request.add("Content-Type", "message/sipfrag;version=2.0")
        request.body = Data("SIP/2.0 \(status)\r\n".utf8)
        sendWithAuth(request, call: call) { _ in }
    }

    // MARK: - NOTIFY (transfer progress, voicemail)

    private func handleNotify(_ request: SIPMessage, _ tx: ServerTransaction) {
        let event = request.header("Event")?.lowercased() ?? ""
        if event.hasPrefix("refer") {
            guard let call = dialog(for: request) else {
                respond(tx, code: 481)
                return
            }
            respond(tx, code: 200)
            let firstLine = request.bodyText.split(whereSeparator: \.isNewline).first ?? ""
            let parts = firstLine.split(separator: " ")
            if parts.count >= 2, let status = Int(parts[1]) {
                if (200..<300).contains(status) {
                    completeTransfer(call)
                } else if status >= 300 {
                    call.transferTimer?.cancel()
                    setTransfer(call, .failed(parts.dropFirst(2).joined(separator: " ") + " (\(status))"))
                }
            }
            return
        }
        respond(tx, code: 200)
        if event.hasPrefix("message-summary") {
            var status = VoicemailStatus(waiting: false, newCount: 0, oldCount: 0)
            for line in request.bodyText.split(whereSeparator: \.isNewline) {
                let lower = line.lowercased()
                if lower.hasPrefix("messages-waiting:") {
                    status.waiting = lower.contains("yes")
                } else if lower.hasPrefix("voice-message:") {
                    let counts = lower.dropFirst("voice-message:".count).trimmed.split(separator: " ").first ?? ""
                    let pair = counts.split(separator: "/")
                    if pair.count == 2 {
                        status.newCount = Int(pair[0]) ?? 0
                        status.oldCount = Int(pair[1]) ?? 0
                    }
                }
            }
            let events = self.events
            DispatchQueue.main.async { events(.voicemail(status)) }
        }
    }

    // MARK: - Messaging

    private func sendMessageInternal(id: UUID, target: String, text: String) {
        guard let uri = targetURI(for: target) else {
            emitStatus(id, .failed("Invalid recipient"))
            return
        }
        guard transportReady, registration == .registered else {
            waitingMessages.append((id, target, text))
            emitStatus(id, .waiting)
            return
        }
        var from = localIdentity
        from.tag = Random.tag()
        var request = newRequest("MESSAGE", uri: uri, from: from, to: NameAddr(uri: uri), callID: Random.callID(),
                                 cseq: 1, routes: preloadedRoutes)
        request.add("Content-Type", "text/plain;charset=UTF-8")
        request.body = Data(text.utf8)
        sendWithAuth(request) { [weak self] response in
            guard let self else { return }
            guard let response else {
                self.emitStatus(id, .failed("No response from server"))
                return
            }
            if (200..<300).contains(response.statusCode) {
                self.emitStatus(id, .sent)
            } else {
                self.emitStatus(id, .failed("\(response.reasonPhrase) (\(response.statusCode))"))
            }
        }
    }

    private func sendWaitingMessages() {
        guard running else { return }
        let messages = waitingMessages
        waitingMessages = []
        for message in messages {
            emitStatus(message.id, .sending)
            sendMessageInternal(id: message.id, target: message.target, text: message.text)
        }
    }

    private func handleMessage(_ request: SIPMessage, _ tx: ServerTransaction) {
        respond(tx, code: 200)
        let type = request.contentType ?? "text/plain"
        let text: String?
        if type.hasPrefix("message/cpim") {
            text = Self.cpimText(request.bodyText)
        } else if type.contains("iscomposing") || type.contains("imdn") {
            text = nil
        } else if type.hasPrefix("text/") || type.isEmpty {
            text = request.bodyText
        } else {
            text = nil
        }
        guard let text, !text.trimmed.isEmpty else { return }
        let identity = callerIdentity(request) ?? request.from?.withoutParams
        let message = IncomingMessage(id: UUID(), accountID: account.id,
                                      fromUser: identity?.uri.user ?? identity?.uri.host ?? "Unknown",
                                      fromName: identity?.displayName, fromURI: identity?.uri.description ?? "",
                                      text: text, date: Date())
        let events = self.events
        DispatchQueue.main.async { events(.message(message)) }
    }

    static func cpimText(_ body: String) -> String {
        let normalized = body.replacingOccurrences(of: "\r\n", with: "\n")
        let sections = normalized.components(separatedBy: "\n\n")
        guard sections.count >= 3 else { return sections.last ?? body }
        return sections.dropFirst(2).joined(separator: "\n\n")
    }

    // MARK: - Events

    private func emit(_ call: SIPCall) {
        guard call.replacing == nil else { return }
        let info = call.info
        let events = self.events
        DispatchQueue.main.async { events(.callUpdated(info)) }
    }

    private func emitStatus(_ id: UUID, _ status: MessageDeliveryStatus) {
        let events = self.events
        DispatchQueue.main.async { events(.messageStatus(id, status)) }
    }
}
