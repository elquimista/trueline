import Foundation
import Network

/// Process-wide engine: the SIP queue, the media engine, codec preferences and network monitoring.
public final class PhoneEngine: @unchecked Sendable {
    public static let shared = PhoneEngine()

    public static let userAgent: String = {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        return "TrueLine/\(version) (macOS)"
    }()

    /// Every SIP state machine runs on this one serial queue.
    let queue = DispatchQueue(label: "app.trueline.sip", qos: .userInitiated)
    public let media: MediaEngine

    private let lock = UnfairLock()
    private var _codecs: [AudioCodec] = AudioCodec.allCases
    private let agents = NSHashTable<SIPAgent>.weakObjects()
    private let pathMonitor = NWPathMonitor()
    private var lastPathSignature: String?
    private var networkDebounce: DispatchWorkItem?

    /// `headless` engines never open audio devices (used by tests).
    public init(headless: Bool = false) {
        media = MediaEngine(headless: headless)
        pathMonitor.pathUpdateHandler = { [weak self] path in
            self?.pathChanged(path)
        }
        pathMonitor.start(queue: queue)
    }

    /// Codecs in preference order; Opus is dropped automatically if the system can't provide it.
    public var codecs: [AudioCodec] {
        get { lock.withLock { _codecs } }
        set {
            var list = newValue.isEmpty ? [.pcmu, .pcma] : newValue
            if !CodecFactory.opusAvailable { list.removeAll { $0 == .opus } }
            lock.withLock { _codecs = list }
        }
    }

    public static var isOpusAvailable: Bool { CodecFactory.opusAvailable }

    public func makeAgent(account: AccountConfiguration, password: String,
                          events: @escaping (AgentEvent) -> Void) -> SIPAgent {
        let agent = SIPAgent(account: account, password: password, engine: self, events: events)
        lock.withLock { agents.add(agent) }
        return agent
    }

    /// Re-registers every account (call after wake from sleep).
    public func networkDidChange() {
        let all = lock.withLock { agents.allObjects }
        all.forEach { $0.networkChanged() }
    }

    private func pathChanged(_ path: NWPath) {
        let signature = path.status == .satisfied
            ? path.availableInterfaces.map(\.name).joined(separator: ",") + "|" + (path.gateways.map { "\($0)" }.joined(separator: ","))
            : "offline"
        defer { lastPathSignature = signature }
        if path.status != .satisfied {
            let all = lock.withLock { agents.allObjects }
            for agent in all where !agent.isServerLocal { agent.networkLost() }
        }
        guard let last = lastPathSignature, last != signature, path.status == .satisfied else { return }
        networkDebounce?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.networkDidChange() }
        networkDebounce = item
        queue.asyncAfter(deadline: .now() + 1.5, execute: item)
    }
}
