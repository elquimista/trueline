import Foundation
import Observation
import SwiftUI
import TrueLineKit

/// The Mac's microphones and speakers, kept current as devices come and go.
@MainActor @Observable
final class AudioDeviceList {
    static let shared = AudioDeviceList()

    private(set) var microphones: [AudioDevice] = []
    private(set) var speakers: [AudioDevice] = []
    private(set) var defaultMicrophone: String?
    private(set) var defaultSpeaker: String?

    private init() {
        AudioDevices.startObserving()
        NotificationCenter.default.addObserver(forName: AudioDevices.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        refresh()
    }

    private func refresh() {
        let all = AudioDevices.all()
        microphones = all.filter(\.hasInput)
        speakers = all.filter(\.hasOutput)
        defaultMicrophone = AudioDevices.defaultInputName
        defaultSpeaker = AudioDevices.defaultOutputName
    }
}

/// Picks an audio device by its UID; an empty selection follows the system default.
struct AudioDevicePicker: View {
    var title: String
    @Binding var selection: String
    var devices: [AudioDevice]
    var systemDefault: String?

    var body: some View {
        Picker(title, selection: $selection) {
            Text(systemDefault.map { "System Default (\($0))" } ?? "System Default").tag("")
            ForEach(devices) { Text($0.name).tag($0.uid) }
            // Keep showing a chosen device while it's unplugged; it's used again once it's back.
            if !selection.isEmpty, !devices.contains(where: { $0.uid == selection }) {
                Text("Not Connected (using default)").tag(selection)
            }
        }
    }
}
