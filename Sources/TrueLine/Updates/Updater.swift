import AppKit
import Observation
import os
import SwiftUI

/// Finds new versions among the project's GitHub releases, once a day or when asked, and installs them.
@MainActor @Observable
final class Updater: NSObject, NSWindowDelegate {
    static let shared = Updater()

    enum State {
        case idle, checking, upToDate
        case available(Release)
        case installing(Release)
        /// In place, but a call kept the app from relaunching.
        case installed(Release)
        case failed(title: String, reason: String, page: URL?)
    }

    private(set) var state = State.idle

    /// Dev builds and bare executables aren't released, so there's nothing to update them to.
    static let isSupported = Bundle.main.bundleIdentifier == "app.trueline.mac"
    static let currentVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"

    /// GitHub leaves drafts and pre-releases out of this.
    private static let feed = URL(string: "https://api.github.com/repos/elquimista/trueline/releases/latest")!
    private static let interval: TimeInterval = 24 * 60 * 60
    @ObservationIgnored private let log = Logger(subsystem: "app.trueline.mac", category: "updates")
    @ObservationIgnored private let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.httpAdditionalHeaders = ["User-Agent": "TrueLine/\(currentVersion)"]
        return URLSession(configuration: configuration)
    }()
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var window: NSWindow?
    /// An automatic check found something the user hasn't been shown yet.
    @ObservationIgnored private var hasNews = false
    @ObservationIgnored private var isRelaunching = false

    var canInstall: Bool { UpdateInstaller.team != nil && UpdateInstaller.canReplace(Bundle.main.bundleURL) }

    // MARK: Checking

    /// Starts the daily checks.
    func start() {
        guard Self.isSupported else { return }
        // Looks every hour whether a day has passed: a day-long timer would stop while the Mac sleeps.
        let timer = Timer(timeInterval: 60 * 60, repeats: true) { _ in
            MainActor.assumeIsolated { Updater.shared.checkIfDue() }
        }
        timer.tolerance = 10 * 60
        RunLoop.main.add(timer, forMode: .common)
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { Updater.shared.showNews() }
        }
        checkIfDue()
    }

    private func checkIfDue() {
        if case .installed = state { return }
        let defaults = UserDefaults.standard
        let elapsed = Date().timeIntervalSince1970 - defaults.double(forKey: Preferences.lastUpdateCheck)
        // A negative time means the clock was set back.
        guard defaults.bool(forKey: Preferences.checkForUpdates), elapsed < 0 || elapsed >= Self.interval, window == nil else { return }
        task = Task {
            do {
                let release = try await latestRelease()
                guard isNewer(release), release.version.description != defaults.string(forKey: Preferences.skippedVersion) else { return }
                state = .available(release)
                hasNews = true
                showNews()
            } catch {
                log.error("Automatic check failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Shows an update found in the background once the user is here and not on a call.
    private func showNews() {
        guard hasNews, NSApp.isActive, PhoneModel.shared.calls.isEmpty else { return }
        showWindow()
    }

    /// Checks because the user asked, and shows the answer whatever it is.
    func checkNow() {
        switch state {
        case .checking, .installing, .installed: break
        default:
            task?.cancel()
            state = .checking
            task = Task {
                do {
                    let release = try await latestRelease()
                    state = isNewer(release) ? .available(release) : .upToDate
                } catch {
                    guard !Task.isCancelled else { return }
                    state = .failed(title: "Couldn't check for updates", reason: error.localizedDescription, page: nil)
                }
            }
        }
        NSApp.activate(ignoringOtherApps: true)
        showWindow()
    }

    private func latestRelease() async throws -> Release {
        let (data, response) = try await session.data(from: Self.feed)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw UpdateError.server(status) }
        let release = try JSONDecoder().decode(Release.self, from: data)
        try Task.checkCancellation()
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Preferences.lastUpdateCheck)
        return release
    }

    private func isNewer(_ release: Release) -> Bool {
        AppVersion(Self.currentVersion).map { $0 < release.version } ?? false
    }

    // MARK: Installing

    func install(_ release: Release) {
        guard let team = UpdateInstaller.team, let identifier = Bundle.main.bundleIdentifier else { return }
        state = .installing(release)
        task = Task {
            do {
                try await UpdateInstaller.install(release, over: Bundle.main.bundleURL, identifier: identifier, team: team, session: session)
                state = .installed(release)
                if !Task.isCancelled { relaunch() }
            } catch {
                guard !Task.isCancelled else { return }
                log.error("Update failed: \(error.localizedDescription, privacy: .public)")
                // Don't send anyone to download by hand what was just refused.
                var page: URL? = release.page
                if case UpdateError.untrusted = error { page = nil }
                state = .failed(title: "Couldn't install the update", reason: error.localizedDescription, page: page)
            }
        }
    }

    func relaunch() {
        // From the run loop, because quitting waits for work on the main queue (signing out), and that
        // can't run while the queue is still busy with the task that called this.
        RunLoop.main.perform {
            MainActor.assumeIsolated {
                self.isRelaunching = true
                NSApp.terminate(nil)
                self.isRelaunching = false // Only reached when the user chose to stay, to finish a call.
            }
        }
    }

    func applicationWillTerminate() {
        if isRelaunching { UpdateInstaller.reopenAfterQuitting(Bundle.main.bundleURL) }
    }

    func skip(_ release: Release) {
        UserDefaults.standard.set(release.version.description, forKey: Preferences.skippedVersion)
        close()
    }

    // MARK: Window

    func close() { window?.close() }

    private func showWindow() {
        hasNews = false
        if window == nil {
            let hosting = NSHostingController(rootView: UpdateView(updater: self))
            hosting.sizingOptions = [.preferredContentSize]
            let window = NSWindow(contentViewController: hosting)
            window.title = "Software Update"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.layoutIfNeeded()
            window.center()
            self.window = window
        }
        window?.makeKeyAndOrderFront(nil)
    }

    /// Closing the window calls off whatever it was showing, except an update that's already in place.
    func windowWillClose(_ notification: Notification) {
        window = nil
        if case .installed = state { return }
        task?.cancel()
        state = .idle
    }
}
