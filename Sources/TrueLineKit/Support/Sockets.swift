import Foundation
import Network
import dnssd

// MARK: - Socket address

/// An IPv4 endpoint.
public struct SocketAddress: Hashable, CustomStringConvertible, Sendable {
    public let ip: String
    public let port: UInt16

    public init?(ip: String, port: UInt16) {
        var addr = in_addr()
        guard inet_pton(AF_INET, ip, &addr) == 1 else { return nil }
        self.ip = ip
        self.port = port
    }

    init(_ sa: sockaddr_in) {
        var addr = sa.sin_addr
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        inet_ntop(AF_INET, &addr, &buf, socklen_t(INET_ADDRSTRLEN))
        ip = String(cString: buf)
        port = UInt16(bigEndian: sa.sin_port)
    }

    var sockaddr: sockaddr_in {
        var sa = sockaddr_in()
        sa.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        sa.sin_family = sa_family_t(AF_INET)
        sa.sin_port = port.bigEndian
        inet_pton(AF_INET, ip, &sa.sin_addr)
        return sa
    }

    public var description: String { "\(ip):\(port)" }
}

enum SocketError: Error, LocalizedError {
    case create(Int32), bind(Int32)
    var errorDescription: String? {
        switch self {
        case .create(let e): return "Could not create socket (\(String(cString: strerror(e))))"
        case .bind(let e): return "Could not bind socket (\(String(cString: strerror(e))))"
        }
    }
}

// MARK: - UDP socket

/// A non-blocking IPv4 UDP socket with a dispatch-source receive loop.
public final class UDPSocket: @unchecked Sendable {
    let fd: Int32
    public let localPort: UInt16
    private var source: DispatchSourceRead?
    private let closeLock = UnfairLock()
    private var isClosed = false

    /// Binds to `port` (0 = any free port).
    public init(port: UInt16 = 0, trafficClass: Int32 = 0) throws {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { throw SocketError.create(errno) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        if trafficClass != 0 {
            var tos = trafficClass
            setsockopt(fd, IPPROTO_IP, IP_TOS, &tos, socklen_t(MemoryLayout<Int32>.size))
        }
        var bufSize: Int32 = 256 * 1024
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = INADDR_ANY
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0 else {
            let e = errno
            Darwin.close(fd)
            throw SocketError.bind(e)
        }
        var actual = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &actual) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        self.fd = fd
        self.localPort = UInt16(bigEndian: actual.sin_port)
    }

    /// Binds an even/odd-free port inside `range`, trying random candidates (used for RTP).
    static func bindInRange(_ range: ClosedRange<UInt16>, even: Bool, trafficClass: Int32) throws -> UDPSocket {
        var lastError: Error = SocketError.bind(EADDRINUSE)
        for _ in 0..<64 {
            var p = UInt16.random(in: range)
            if even { p &= ~1 }
            do { return try UDPSocket(port: p, trafficClass: trafficClass) } catch { lastError = error }
        }
        throw lastError
    }

    deinit { close() }

    public func startReceiving(on queue: DispatchQueue, handler: @escaping (UnsafeRawBufferPointer, SocketAddress) -> Void) {
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        let fd = self.fd
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: 65536, alignment: 8)
        src.setEventHandler {
            while true {
                var from = sockaddr_in()
                var len = socklen_t(MemoryLayout<sockaddr_in>.size)
                let n = withUnsafeMutablePointer(to: &from) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, buffer, 65536, 0, $0, &len) }
                }
                if n <= 0 { break }
                handler(UnsafeRawBufferPointer(start: buffer, count: n), SocketAddress(from))
            }
        }
        src.setCancelHandler {
            buffer.deallocate()
            Darwin.close(fd)
        }
        source = src
        src.resume()
    }

    @discardableResult
    public func send(_ bytes: UnsafeRawBufferPointer, to address: SocketAddress) -> Bool {
        if closeLock.withLock({ isClosed }) { return false }
        var sa = address.sockaddr
        let n = withUnsafePointer(to: &sa) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                sendto(fd, bytes.baseAddress, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return n == bytes.count
    }

    @discardableResult
    public func send(_ data: Data, to address: SocketAddress) -> Bool {
        data.withUnsafeBytes { send($0, to: address) }
    }

    public func close() {
        closeLock.withLock {
            guard !isClosed else { return }
            isClosed = true
            if let source {
                source.cancel() // the cancel handler closes the descriptor
            } else {
                Darwin.close(fd)
            }
        }
    }
}

// MARK: - Resolution

struct SRVRecord: Equatable {
    var priority: UInt16
    var weight: UInt16
    var port: UInt16
    var target: String
}

enum Resolver {
    /// IPv4 addresses for `host` (blocking; call off the main thread).
    static func ipv4Addresses(for host: String) -> [String] {
        if SocketAddress(ip: host, port: 0) != nil { return [host] }
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_DGRAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &result) == 0, let first = result else { return [] }
        defer { freeaddrinfo(result) }
        var out: [String] = []
        var p: UnsafeMutablePointer<addrinfo>? = first
        while let ai = p {
            if ai.pointee.ai_family == AF_INET, let sa = ai.pointee.ai_addr {
                let addr = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { SocketAddress($0.pointee) }
                if !out.contains(addr.ip) { out.append(addr.ip) }
            }
            p = ai.pointee.ai_next
        }
        return out
    }

    /// The local IPv4 address the OS would use to reach `ip` (no packets are sent).
    static func localIPv4(towards ip: String) -> String? {
        guard let dest = SocketAddress(ip: ip, port: 9) else { return nil }
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var sa = dest.sockaddr
        let ok = withUnsafePointer(to: &sa) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard ok == 0 else { return nil }
        var local = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        let addr = SocketAddress(local)
        return addr.ip == "0.0.0.0" ? nil : addr.ip
    }

    /// DNS SRV lookup through the system resolver (blocking, bounded by `timeout`).
    static func srv(_ name: String, timeout: TimeInterval = 3) -> [SRVRecord] {
        final class Box { var records: [SRVRecord] = []; var done = false }
        let box = Box()
        var ref: DNSServiceRef?
        let callback: DNSServiceQueryRecordReply = { _, flags, _, error, _, _, _, rdlen, rdata, _, context in
            guard let context else { return }
            let box = Unmanaged<Box>.fromOpaque(context).takeUnretainedValue()
            if error == kDNSServiceErr_NoError, let rdata, rdlen >= 7 {
                let bytes = UnsafeRawBufferPointer(start: rdata, count: Int(rdlen))
                let priority = UInt16(bytes[0]) << 8 | UInt16(bytes[1])
                let weight = UInt16(bytes[2]) << 8 | UInt16(bytes[3])
                let port = UInt16(bytes[4]) << 8 | UInt16(bytes[5])
                var labels: [String] = []
                var i = 6
                while i < bytes.count {
                    let len = Int(bytes[i])
                    if len == 0 || i + 1 + len > bytes.count { break }
                    labels.append(String(decoding: bytes[(i + 1)..<(i + 1 + len)], as: UTF8.self))
                    i += 1 + len
                }
                let target = labels.joined(separator: ".")
                if !target.isEmpty && target != "." {
                    box.records.append(SRVRecord(priority: priority, weight: weight, port: port, target: target))
                }
            }
            if flags & DNSServiceFlags(kDNSServiceFlagsMoreComing) == 0 { box.done = true }
        }
        let ctx = Unmanaged.passUnretained(box).toOpaque()
        let err = DNSServiceQueryRecord(&ref, 0, 0, name, UInt16(kDNSServiceType_SRV), UInt16(kDNSServiceClass_IN), callback, ctx)
        guard err == kDNSServiceErr_NoError, let ref else { return [] }
        defer { DNSServiceRefDeallocate(ref) }
        let fd = DNSServiceRefSockFD(ref)
        let deadline = Date().addingTimeInterval(timeout)
        while !box.done {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { break }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let r = poll(&pfd, 1, Int32(remaining * 1000))
            if r <= 0 { break }
            if DNSServiceProcessResult(ref) != kDNSServiceErr_NoError { break }
        }
        return box.records.sorted {
            $0.priority != $1.priority ? $0.priority < $1.priority : $0.weight > $1.weight
        }
    }

    /// RFC 3263-style server location: SRV first, then the plain host on the default port.
    static func locateServer(host: String, port: Int?, transport: SIPTransportKind) -> [(host: String, port: Int)] {
        if let port { return [(host, port)] }
        if isIPAddress(host) { return [(host, transport.defaultPort)] }
        let records = srv("\(transport.srvPrefix).\(host)")
        if !records.isEmpty {
            return records.map { ($0.target.hasSuffix(".") ? String($0.target.dropLast()) : $0.target, Int($0.port)) }
        }
        return [(host, transport.defaultPort)]
    }
}

// MARK: - Stream (TCP / TLS) connection

/// A SIP-over-TCP/TLS connection that frames messages by Content-Length.
final class StreamConnection: @unchecked Sendable {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private var buffer = Data()
    private var closed = false

    var onReady: ((_ localHost: String, _ localPort: Int) -> Void)?
    var onMessage: ((SIPMessage) -> Void)?
    var onClosed: ((String) -> Void)?

    init(host: String, port: Int, tls: Bool, allowInsecure: Bool, queue: DispatchQueue) {
        self.queue = queue
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 30
        tcp.connectionTimeout = 10
        let params: NWParameters
        if tls {
            let tlsOptions = NWProtocolTLS.Options()
            if allowInsecure {
                sec_protocol_options_set_verify_block(tlsOptions.securityProtocolOptions, { _, _, complete in
                    complete(true)
                }, queue)
            }
            params = NWParameters(tls: tlsOptions, tcp: tcp)
        } else {
            params = NWParameters(tls: nil, tcp: tcp)
        }
        params.serviceClass = .interactiveVoice
        connection = NWConnection(
            host: NWEndpoint.Host(host),
            port: NWEndpoint.Port(rawValue: UInt16(clamping: port)) ?? 5060,
            using: params
        )
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                var host = "0.0.0.0"
                var port = 0
                if case let .hostPort(h, p)? = self.connection.currentPath?.localEndpoint {
                    host = Self.string(for: h)
                    port = Int(p.rawValue)
                }
                self.onReady?(host, port)
                self.receive()
            case .failed(let error):
                self.fail(error.localizedDescription)
            case .waiting(let error):
                self.fail(error.localizedDescription)
            case .cancelled:
                self.fail("Connection closed")
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self, !self.closed else { return }
            if let data, !data.isEmpty {
                self.buffer.append(data)
                while let frame = SIPMessage.nextStreamFrame(&self.buffer) {
                    if let message = SIPMessage.parse(frame) { self.onMessage?(message) }
                }
            }
            if let error {
                self.fail(error.localizedDescription)
            } else if isComplete {
                self.fail("Server closed the connection")
            } else {
                self.receive()
            }
        }
    }

    func send(_ data: Data) {
        guard !closed else { return }
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            if let error { self?.fail(error.localizedDescription) }
        })
    }

    func close() {
        guard !closed else { return }
        closed = true
        connection.cancel()
    }

    private func fail(_ reason: String) {
        guard !closed else { return }
        closed = true
        connection.cancel()
        onClosed?(reason)
    }

    private static func string(for host: NWEndpoint.Host) -> String {
        switch host {
        case .ipv4(let a): return "\(a)"
        case .ipv6(let a):
            let s = "\(a)"
            return s.split(separator: "%").first.map(String.init) ?? s
        case .name(let n, _): return n
        @unknown default: return "0.0.0.0"
        }
    }
}
