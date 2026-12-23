import Foundation

// MARK: - Account configuration

public enum SIPTransportKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case udp, tcp, tls

    public var id: String { rawValue }
    public var displayName: String { rawValue.uppercased() }

    var viaToken: String { rawValue.uppercased() }
    var uriParam: String { rawValue }
    var defaultPort: Int { self == .tls ? 5061 : 5060 }
    var srvPrefix: String {
        switch self {
        case .udp: return "_sip._udp"
        case .tcp: return "_sip._tcp"
        case .tls: return "_sips._tcp"
        }
    }
    var isReliable: Bool { self != .udp }
}

/// Whether call audio is encrypted (SRTP). The keys travel in the call setup, so it is only
/// private when that is encrypted too, with TLS.
public enum MediaEncryption: String, Codable, CaseIterable, Identifiable, Sendable {
    case off, whenAvailable, required

    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .off: return "Off"
        case .whenAvailable: return "When Available"
        case .required: return "Required"
        }
    }
}

/// Whose contacts an account goes by.
public enum ContactSource: String, Codable, CaseIterable, Identifiable, Sendable {
    case mac, own, both

    public var id: String { rawValue }
    public var usesMac: Bool { self != .own }
    public var usesOwn: Bool { self != .mac }

    public var displayName: String {
        switch self {
        case .mac: return "Mac Contacts"
        case .own: return "Its Own List"
        case .both: return "Both"
        }
    }
}

/// Everything needed to sign in to a SIP account. The password lives in the Keychain, not here.
public struct AccountConfiguration: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID = UUID()
    /// A short name shown in the app, e.g. "Work".
    public var label: String = ""
    /// Caller name sent with calls and messages.
    public var displayName: String = ""
    public var username: String = ""
    /// Authentication user when it differs from `username`.
    public var authUsername: String = ""
    /// SIP domain / registrar, e.g. `sip.example.com` or `pbx.example.com:5080`.
    public var domain: String = ""
    /// Optional outbound proxy, `host[:port]`.
    public var outboundProxy: String = ""
    public var transport: SIPTransportKind = .udp
    /// The choice made in Settings; nil follows the transport. See `encryption`.
    public var chosenEncryption: MediaEncryption?
    public var registers: Bool = true
    public var registrationInterval: Int = 300
    public var isEnabled: Bool = true
    /// Optional STUN server (`host[:port]`) for discovering the public media address.
    public var stunServer: String = ""
    /// Accept self-signed certificates (TLS only).
    public var allowInsecureTLS: Bool = false
    /// Accept calls from addresses other than the account's server.
    public var acceptCallsFromAnyAddress: Bool = false
    /// Number dialed by the voicemail button.
    public var voicemailNumber: String = ""
    /// Whether texting is offered for this account.
    public var messagingEnabled: Bool = true
    public var contactSource: ContactSource = .mac

    public init() {}

    enum CodingKeys: String, CodingKey {
        case id, label, displayName, username, authUsername, domain, outboundProxy, transport, registers,
             registrationInterval, isEnabled, stunServer, allowInsecureTLS, acceptCallsFromAnyAddress,
             voicemailNumber, messagingEnabled, chosenEncryption, contactSource
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AccountConfiguration()
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? d.id
        label = try c.decodeIfPresent(String.self, forKey: .label) ?? d.label
        displayName = try c.decodeIfPresent(String.self, forKey: .displayName) ?? d.displayName
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? d.username
        authUsername = try c.decodeIfPresent(String.self, forKey: .authUsername) ?? d.authUsername
        domain = try c.decodeIfPresent(String.self, forKey: .domain) ?? d.domain
        outboundProxy = try c.decodeIfPresent(String.self, forKey: .outboundProxy) ?? d.outboundProxy
        transport = try c.decodeIfPresent(SIPTransportKind.self, forKey: .transport) ?? d.transport
        chosenEncryption = try c.decodeIfPresent(MediaEncryption.self, forKey: .chosenEncryption)
        registers = try c.decodeIfPresent(Bool.self, forKey: .registers) ?? d.registers
        registrationInterval = try c.decodeIfPresent(Int.self, forKey: .registrationInterval) ?? d.registrationInterval
        isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? d.isEnabled
        stunServer = try c.decodeIfPresent(String.self, forKey: .stunServer) ?? d.stunServer
        allowInsecureTLS = try c.decodeIfPresent(Bool.self, forKey: .allowInsecureTLS) ?? d.allowInsecureTLS
        acceptCallsFromAnyAddress = try c.decodeIfPresent(Bool.self, forKey: .acceptCallsFromAnyAddress) ?? d.acceptCallsFromAnyAddress
        voicemailNumber = try c.decodeIfPresent(String.self, forKey: .voicemailNumber) ?? d.voicemailNumber
        messagingEnabled = try c.decodeIfPresent(Bool.self, forKey: .messagingEnabled) ?? d.messagingEnabled
        // A choice from a later version mustn't cost them their accounts.
        contactSource = (try? c.decodeIfPresent(ContactSource.self, forKey: .contactSource)) ?? d.contactSource
    }

    /// Encryption for call audio. Without TLS the keys would be readable on the way, so then it has to be asked for.
    public var encryption: MediaEncryption { chosenEncryption ?? (transport == .tls ? .whenAvailable : .off) }

    /// The domain without a port.
    public var domainHost: String { parseHostPort(domain)?.host ?? domain }

    /// `user@domain`, for display.
    public var address: String { "\(username)@\(domainHost)" }

    public var effectiveAuthUsername: String { authUsername.trimmed.isEmpty ? username : authUsername.trimmed }

    public var title: String {
        if !label.trimmed.isEmpty { return label }
        if !displayName.trimmed.isEmpty { return displayName }
        return address
    }

    public var isComplete: Bool { !username.trimmed.isEmpty && !domain.trimmed.isEmpty }
}

// MARK: - Registration

public enum RegistrationState: Equatable, Sendable {
    case disabled
    case connecting
    case registered
    case unregistered
    case failed(String)

    public var isRegistered: Bool { self == .registered }
}

// MARK: - Calls

public enum CallDirection: String, Codable, Sendable {
    case incoming, outgoing
}

public enum CallEndReason: Equatable, Sendable {
    case localHangup
    case remoteHangup
    case cancelled
    case missed
    case declined
    case answeredElsewhere
    case busy
    case notFound
    case unavailable
    case noAnswer
    case rejected(Int, String)
    case noResponse
    case notConnected
    case incompatibleMedia
    case notEncrypted
    case authenticationFailed
    case transferred
    case invalidNumber
    case failed(String)

    public var displayText: String {
        switch self {
        case .localHangup, .remoteHangup: return "Call ended"
        case .cancelled: return "Cancelled"
        case .missed: return "Missed call"
        case .declined: return "Declined"
        case .answeredElsewhere: return "Answered on another device"
        case .busy: return "Busy"
        case .notFound: return "Number not found"
        case .unavailable: return "Unavailable"
        case .noAnswer: return "No answer"
        case .rejected(let code, let reason): return "\(reason) (\(code))"
        case .noResponse: return "No response from server"
        case .notConnected: return "Not connected to your phone service"
        case .incompatibleMedia: return "No compatible audio format"
        case .notEncrypted: return "The call couldn't be encrypted"
        case .authenticationFailed: return "Authentication failed"
        case .transferred: return "Transferred"
        case .invalidNumber: return "Invalid number"
        case .failed(let s): return s
        }
    }

    /// Whether the call was ever answered.
    public var wasMissed: Bool { self == .missed }
}

public enum CallPhase: Equatable, Sendable {
    /// Placing the call; waiting for the far end.
    case calling
    /// The far end is ringing.
    case ringing
    /// The far end is ringing and providing audio (announcements, custom ringback).
    case earlyMedia
    /// Someone is calling us.
    case incoming
    case active
    case ended(CallEndReason)

    public var isEnded: Bool {
        if case .ended = self { return true }
        return false
    }

    public var isProgressing: Bool { self == .calling || self == .ringing || self == .earlyMedia }
}

public enum TransferState: Equatable, Sendable {
    case none, inProgress, failed(String)
}

/// A snapshot of a call, delivered on the main queue whenever anything changes.
public struct CallInfo: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let accountID: UUID
    public let direction: CallDirection
    public var remoteName: String?
    public var remoteUser: String
    public var remoteURI: String
    public var phase: CallPhase
    public var startedAt: Date
    public var connectedAt: Date?
    public var endedAt: Date?
    public var isMuted = false
    public var isOnHold = false
    public var isRemoteOnHold = false
    public var codec: AudioCodec?
    /// The audio is encrypted in both directions.
    public var isEncrypted = false
    /// The call setup, and so the audio keys in it, goes over TLS.
    public var isSetupEncrypted = false
    /// Nobody between this Mac and the phone service can listen in.
    public var isPrivate: Bool { isEncrypted && isSetupEncrypted }
    public var transfer: TransferState = .none
    /// Set when this call was started because the far end transferred us.
    public var transferredFrom: UUID?

    public var duration: TimeInterval {
        guard let connectedAt else { return 0 }
        return (endedAt ?? Date()).timeIntervalSince(connectedAt)
    }
}

// MARK: - Messages

public struct IncomingMessage: Sendable {
    public let id: UUID
    public let accountID: UUID
    public let fromUser: String
    public let fromName: String?
    public let fromURI: String
    /// Empty if they only sent a picture or so.
    public let text: String
    public let attachments: [MessageBody.Attachment]
    /// When it was sent if it comes late and says so, or else when it arrived.
    public let date: Date
}

public enum MessageDeliveryStatus: Equatable, Sendable {
    /// We're offline; it will be sent once that changes.
    case waiting
    case sending
    case sent
    case failed(String)
}

public struct VoicemailStatus: Equatable, Sendable {
    public var waiting: Bool
    public var newCount: Int
    public var oldCount: Int
}

/// Live audio quality for an active call.
public struct CallQuality: Equatable, Sendable {
    public var packetsReceived: Int = 0
    public var packetsLost: Int = 0
    public var jitterMs: Double = 0
    public var bufferMs: Double = 0

    public var lossPercent: Double {
        let total = packetsReceived + packetsLost
        return total == 0 ? 0 : Double(packetsLost) / Double(total) * 100
    }

    /// 0 (poor) ... 3 (excellent), for a signal-bars style indicator.
    public var bars: Int {
        if packetsReceived < 25 { return 3 }
        if lossPercent > 8 || jitterMs > 80 { return 1 }
        if lossPercent > 2 || jitterMs > 40 { return 2 }
        return 3
    }
}

/// Events an account agent reports to the app, always on the main queue.
public enum AgentEvent: Sendable {
    case registration(RegistrationState)
    case incomingCall(CallInfo)
    case callUpdated(CallInfo)
    case message(IncomingMessage)
    case messageStatus(UUID, MessageDeliveryStatus)
    case voicemail(VoicemailStatus)
}
