import AppKit
import TrueLineKit
@preconcurrency import UserNotifications

enum Preferences {
    static let codecOrder = "codecOrder"
    static let disabledCodecs = "disabledCodecs"
    static let inputDevice = "inputDeviceUID"
    static let outputDevice = "outputDeviceUID"
    static let voiceProcessing = "voiceProcessing"
    static let doNotDisturb = "doNotDisturb"
    static let showMenuBarExtra = "showMenuBarExtra"
    static let confirmLinkCalls = "confirmLinkCalls"
    static let ringVolume = "ringVolume"
    static let ringDevice = "ringDeviceUID"
    static let settingsTab = "settingsTab"
    static let defaultAccount = "defaultAccount"
    static let contactList = "contactList"
    static let messageSounds = "messageSounds"
    static let checkForUpdates = "checkForUpdates"
    static let lastUpdateCheck = "lastUpdateCheck"
    static let skippedVersion = "skippedVersion"

    static func register() {
        UserDefaults.standard.register(defaults: [
            voiceProcessing: true,
            showMenuBarExtra: true,
            confirmLinkCalls: true,
            ringVolume: 0.8,
            messageSounds: true,
            checkForUpdates: true,
        ])
    }
}

/// Banners for messages and missed calls, with inline reply and call-back actions.
@MainActor
final class NotificationManager: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationManager()

    private static let messageCategory = "MESSAGE"
    private static let missedCategory = "MISSED_CALL"
    private static let replyAction = "REPLY"
    private static let callBackAction = "CALL_BACK"

    /// UserNotifications needs a real app bundle; it's unavailable when run as a bare executable.
    private var available: Bool { Bundle.main.bundleIdentifier != nil && Bundle.main.bundleURL.pathExtension == "app" }

    func setUp() {
        guard available else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let reply = UNTextInputNotificationAction(identifier: Self.replyAction, title: "Reply", options: [],
                                                  textInputButtonTitle: "Send", textInputPlaceholder: "Message")
        let callBack = UNNotificationAction(identifier: Self.callBackAction, title: "Call Back", options: [.foreground])
        center.setNotificationCategories([
            UNNotificationCategory(identifier: Self.messageCategory, actions: [reply, callBack], intentIdentifiers: []),
            UNNotificationCategory(identifier: Self.missedCategory, actions: [callBack], intentIdentifiers: []),
        ])
        center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    func notifyMessage(_ message: ChatMessage, title: String) {
        guard available else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = message.summary
        content.sound = UserDefaults.standard.bool(forKey: Preferences.messageSounds) ? .default : nil
        content.categoryIdentifier = Self.messageCategory
        content.threadIdentifier = message.conversationKey
        content.userInfo = ["conversation": message.conversationKey, "peer": message.peer,
                            "account": message.accountID.uuidString]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: message.id.uuidString, content: content, trigger: nil))
    }

    func notifyMissedCall(_ record: CallRecord, title: String) {
        guard available else { return }
        let content = UNMutableNotificationContent()
        content.title = "Missed Call"
        content.body = title
        content.sound = nil
        content.categoryIdentifier = Self.missedCategory
        content.threadIdentifier = "missed"
        content.userInfo = ["peer": record.remoteUser, "account": record.accountID.uuidString]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: record.id.uuidString, content: content, trigger: nil))
    }

    func clearMessages(conversation key: String) {
        guard available else { return }
        let center = UNUserNotificationCenter.current()
        center.getDeliveredNotifications { notes in
            let ids = notes.filter { $0.request.content.threadIdentifier == key }.map(\.request.identifier)
            center.removeDeliveredNotifications(withIdentifiers: ids)
        }
    }

    func clearMessage(_ id: UUID) {
        guard available else { return }
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [id.uuidString])
    }

    func clearMissedCalls() {
        guard available else { return }
        let center = UNUserNotificationCenter.current()
        center.getDeliveredNotifications { notes in
            let ids = notes.filter { $0.request.content.threadIdentifier == "missed" }.map(\.request.identifier)
            center.removeDeliveredNotifications(withIdentifiers: ids)
        }
    }

    // MARK: Delegate

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        let key = notification.request.content.userInfo["conversation"] as? String
        DispatchQueue.main.async {
            let visible = key.map(PhoneModel.shared.isViewing) ?? false
            completionHandler(visible ? [] : [.banner, .sound, .list])
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        let peer = info["peer"] as? String
        let account = (info["account"] as? String).flatMap(UUID.init(uuidString:))
        let conversation = info["conversation"] as? String
        let action = response.actionIdentifier
        let replyText = (response as? UNTextInputNotificationResponse)?.userText
        DispatchQueue.main.async {
            let model = PhoneModel.shared
            switch action {
            case Self.replyAction:
                if let peer, let account, let text = replyText, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    model.sendMessage(text, to: peer, accountID: account)
                    if let conversation { model.markRead(conversation) }
                }
            case Self.callBackAction:
                if let peer { model.call(peer, from: account) }
            default:
                NSApp.activate(ignoringOtherApps: true)
                model.showMainWindow()
                if let conversation {
                    model.section = .messages
                    model.selectedConversation = conversation
                } else {
                    model.section = .recents
                }
            }
            completionHandler()
        }
    }
}
