import AppKit
import os
import SwiftUI

private let panelLog = Logger(subsystem: "app.trueline", category: "panel")

/// A floating, translucent panel (like a notification banner) that hosts incoming and active calls.
/// It never steals focus from the app you're in, but becomes key when you use the keypad.
@MainActor
final class CallPanelController: NSObject, NSWindowDelegate {
    static let shared = CallPanelController()

    private var panel: CallPanel?
    private let originKey = "callPanelTopRight"
    /// Where the panel's top right corner was last put; anywhere else means the user dragged it.
    private var anchor = NSPoint.zero
    private var isDismissing = false

    func update(hasCalls: Bool) {
        panelLog.debug("update hasCalls=\(hasCalls, privacy: .public) visible=\(self.panel?.isVisible ?? false, privacy: .public)")
        if hasCalls { present() } else { dismiss() }
    }

    func present() {
        let panel = self.panel ?? makePanel()
        isDismissing = false
        if !panel.isVisible || panel.alphaValue < 1 {
            // Size to the SwiftUI content first so the banner lands in the right place.
            if let view = panel.contentViewController?.view {
                view.layoutSubtreeIfNeeded()
                let fitting = view.fittingSize
                if fitting.width > 10 && fitting.height > 10 { panel.setContentSize(fitting) }
            }
            position(panel)
            panelLog.debug("present: fitting=\(String(describing: panel.contentViewController?.view.fittingSize), privacy: .public) frame=\(String(describing: panel.frame), privacy: .public)")
            if !panel.isVisible { panel.alphaValue = 0 }
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.2
                panel.animator().alphaValue = 1
            }
        }
    }

    func dismiss() {
        guard let panel, panel.isVisible, !isDismissing else { return }
        panelLog.debug("dismiss")
        isDismissing = true
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.2
            panel.animator().alphaValue = 0
        }, completionHandler: {
            MainActor.assumeIsolated {
                guard self.isDismissing else { return }
                panel.orderOut(nil)
                self.isDismissing = false
            }
        })
    }

    /// Lets the panel receive key presses (DTMF digits, transfer field).
    func makeKey() {
        panel?.makeKey()
    }

    private func makePanel() -> CallPanel {
        let panel = CallPanel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 200),
                              styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
                              backing: .buffered, defer: true)
        panel.isFloatingPanel = true
        // Above notifications, which would otherwise cover the buttons for answering.
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .utilityWindow
        panel.title = "TrueLine Call"
        panel.setAccessibilityLabel("TrueLine call")
        panel.delegate = self

        let hosting = NSHostingController(rootView: CallPanelView().environment(PhoneModel.shared))
        hosting.sizingOptions = [.preferredContentSize]
        hosting.view.wantsLayer = true
        hosting.view.layer?.backgroundColor = NSColor.clear.cgColor
        panel.contentViewController = hosting
        self.panel = panel
        return panel
    }

    private func position(_ panel: NSPanel) {
        let screen = NSScreen.main ?? NSScreen.screens.first
        guard let visible = screen?.visibleFrame else { return }
        let size = panel.frame.size
        // Where macOS shows notifications and its own incoming calls: 16 points from the right edge
        // and 15 below the menu bar.
        var topRight = NSPoint(x: visible.maxX - 16 + CallPanelView.margin, y: visible.maxY - 15 + CallPanelView.margin)
        if let saved = UserDefaults.standard.string(forKey: originKey) {
            let point = NSPointFromString(saved)
            if NSScreen.screens.contains(where: { $0.visibleFrame.insetBy(dx: -2, dy: -2).contains(point) }) {
                topRight = point
            }
        }
        var origin = NSPoint(x: topRight.x - size.width, y: topRight.y - size.height)
        let bounds = NSScreen.screens.first(where: { $0.visibleFrame.contains(topRight) })?.visibleFrame ?? visible
        origin.x = min(max(origin.x, bounds.minX + 4), bounds.maxX - size.width - 4)
        origin.y = min(max(origin.y, bounds.minY + 4), bounds.maxY - size.height)
        anchor = NSPoint(x: origin.x + size.width, y: origin.y + size.height)
        panel.setFrameOrigin(origin)
    }

    func windowDidMove(_ notification: Notification) {
        guard let panel, panel.isVisible else { return }
        let topRight = NSPoint(x: panel.frame.maxX, y: panel.frame.maxY)
        guard hypot(topRight.x - anchor.x, topRight.y - anchor.y) > 1 else { return }
        anchor = topRight
        UserDefaults.standard.set(NSStringFromPoint(topRight), forKey: originKey)
    }
}

final class CallPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// Keep the top edge fixed when SwiftUI grows or shrinks the content (banner-like behaviour).
    override func setFrame(_ frameRect: NSRect, display flag: Bool) {
        var rect = frameRect
        if isVisible, rect.size.height != frame.size.height, rect.origin == frame.origin {
            rect.origin.y = frame.maxY - rect.size.height
            rect.origin.x = frame.maxX - rect.size.width
        }
        super.setFrame(rect, display: flag)
    }

    override func setContentSize(_ size: NSSize) {
        let topRight = NSPoint(x: frame.maxX, y: frame.maxY)
        let wasVisible = isVisible
        super.setContentSize(size)
        if wasVisible {
            setFrameOrigin(NSPoint(x: topRight.x - frame.width, y: topRight.y - frame.height))
        }
    }

    override func cancelOperation(_ sender: Any?) {
        // Escape shouldn't hang up; just give focus back.
        resignKey()
    }
}

/// NSVisualEffectView for SwiftUI: real behind-window translucency.
struct VisualEffectBackground: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .popover

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.material = material
    }
}
