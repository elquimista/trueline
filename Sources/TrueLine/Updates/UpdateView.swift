import SwiftUI

/// The Software Update window: one message at a time, from checking to installing.
struct UpdateView: View {
    var updater: Updater

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 64, height: 64)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 8) {
                content
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(20)
        .frame(width: 500)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var content: some View {
        switch updater.state {
        case .idle, .checking:
            message("Checking for updates…")
            ProgressView().progressViewStyle(.linear)
            buttons { Button("Cancel", role: .cancel) { updater.close() }.keyboardShortcut(.cancelAction) }
        case .upToDate:
            message("You're up to date", "TrueLine \(Updater.currentVersion) is the newest version.")
            buttons { okButton }
        case .available(let release):
            let onCall = !PhoneModel.shared.calls.isEmpty
            message("A new version of TrueLine is available",
                    "TrueLine \(release.version) is out. You have \(Updater.currentVersion)."
                        + (updater.canInstall ? "" : " This copy can't update itself: download the new version and move it to your Applications folder."))
            Link("What's New", destination: release.page)
            if onCall && updater.canInstall { Text("Finish your call to install it.").foregroundStyle(.secondary) }
            buttons {
                Button("Skip This Version") { updater.skip(release) }
                Spacer()
                Button("Later") { updater.close() }.keyboardShortcut(.cancelAction)
                if updater.canInstall {
                    Button("Install and Relaunch") { updater.install(release) }
                        .keyboardShortcut(.defaultAction)
                        .disabled(onCall)
                } else {
                    Link("Download…", destination: release.page).buttonStyle(.borderedProminent)
                }
            }
        case .installing(let release):
            message("Installing TrueLine \(release.version.description)…", "TrueLine will reopen when it's done.")
            ProgressView().progressViewStyle(.linear)
            buttons { Button("Cancel", role: .cancel) { updater.close() }.keyboardShortcut(.cancelAction) }
        case .installed(let release):
            message("TrueLine \(release.version.description) is installed", "Relaunch TrueLine to start using it.")
            buttons {
                Button("Later") { updater.close() }.keyboardShortcut(.cancelAction)
                Button("Relaunch") { updater.relaunch() }.keyboardShortcut(.defaultAction)
            }
        case .failed(let title, let reason, let page):
            message(title, reason)
            buttons {
                if let page { Link("Open Download Page", destination: page).buttonStyle(.bordered) }
                okButton
            }
        }
    }

    private var okButton: some View {
        Button("OK") { updater.close() }.keyboardShortcut(.defaultAction)
    }

    @ViewBuilder private func message(_ title: String, _ detail: String? = nil) -> some View {
        Text(title).font(.headline)
        if let detail {
            Text(detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func buttons<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(content: content).frame(maxWidth: .infinity, alignment: .trailing).padding(.top, 8)
    }
}
