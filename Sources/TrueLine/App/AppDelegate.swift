import AppKit
import TrueLineKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var terminating = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        Preferences.register()
        // Handle tel:, sip:, sips: and callto: links.
        NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(handleURLEvent(_:reply:)),
                                                     forEventClass: AEEventClass(kInternetEventClass),
                                                     andEventID: AEEventID(kAEGetURL))
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated {
            NotificationManager.shared.setUp()
            PhoneModel.shared.start()
            Updater.shared.start()
        }
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { PhoneModel.shared.networkChanged() }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Keep running so calls can still come in; the menu bar and Dock icon bring the window back.
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { MainActor.assumeIsolated { PhoneModel.shared.showMainWindow() } }
        return true
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        let dnd = NSMenuItem(title: "Do Not Disturb", action: #selector(toggleDND), keyEquivalent: "")
        dnd.target = self
        dnd.state = MainActor.assumeIsolated { PhoneModel.shared.doNotDisturb } ? .on : .off
        menu.addItem(dnd)
        return menu
    }

    @objc private func toggleDND() {
        MainActor.assumeIsolated { PhoneModel.shared.doNotDisturb.toggle() }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if terminating { return .terminateNow }
        let inCall = MainActor.assumeIsolated { PhoneModel.shared.hasActiveCall }
        if inCall {
            let alert = NSAlert()
            alert.messageText = "End your call and quit?"
            alert.informativeText = "Quitting TrueLine will hang up your current call."
            alert.addButton(withTitle: "End Call and Quit")
            alert.addButton(withTitle: "Cancel")
            if alert.runModal() != .alertFirstButtonReturn { return .terminateCancel }
        }
        terminating = true
        MainActor.assumeIsolated {
            PhoneModel.shared.shutdown {
                NSApp.reply(toApplicationShouldTerminate: true)
            }
        }
        // A backstop: signing out already gives up by itself after a second.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated { Updater.shared.applicationWillTerminate() }
    }

    @objc private func handleURLEvent(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let string = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue else { return }
        MainActor.assumeIsolated { openPhoneLink(string) }
    }

    @MainActor
    private func openPhoneLink(_ link: String) {
        var target = link
        for prefix in ["callto://", "callto:", "tel://", "tel:"] where target.lowercased().hasPrefix(prefix) {
            target = String(target.dropFirst(prefix.count))
            break
        }
        if target.lowercased().hasPrefix("sip://") { target = "sip:" + target.dropFirst(6) }
        target = target.removingPercentEncoding ?? target
        // Drop tel: parameters such as ;phone-context.
        if !target.lowercased().hasPrefix("sip") , let semi = target.firstIndex(of: ";") { target = String(target[..<semi]) }
        guard !target.trimmingCharacters(in: .whitespaces).isEmpty else { return }

        let model = PhoneModel.shared
        let display = model.displayName(for: target.replacingOccurrences(of: "sip:", with: ""), name: nil)
        if UserDefaults.standard.bool(forKey: Preferences.confirmLinkCalls) {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "Call \(display)?"
            alert.informativeText = target
            alert.addButton(withTitle: "Call")
            alert.addButton(withTitle: "Cancel")
            alert.icon = NSImage(systemSymbolName: "phone.fill", accessibilityDescription: nil)
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        model.call(target)
    }
}
