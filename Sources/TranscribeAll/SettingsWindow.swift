import AppKit
import SwiftUI

/// Holds the UserDefaults keys used by both AppDelegate and the settings UI
/// so there's a single source of truth for preference names.
enum SettingsKeys {
    static let saveFolderPath = "TranscribeAllSaveFolderPath"
    static let ignoreMicrophone = "TranscribeAllIgnoreMicrophone"
    static let showNotifications = "TranscribeAllShowNotifications"
    static let maxSpeakers = "TranscribeAllMaxSpeakers"
}

/// Default values applied on first launch / when a key is missing.
enum SettingsDefaults {
    static func registerDefaults() {
        UserDefaults.standard.register(defaults: [
            SettingsKeys.showNotifications: true,
            SettingsKeys.maxSpeakers: 3,
            SettingsKeys.ignoreMicrophone: false
        ])
    }
}

@MainActor
final class SettingsWindowController: NSWindowController {
    static let shared = SettingsWindowController()

    private init() {
        let view = SettingsView()
        let hosting = NSHostingController(rootView: view)
        let window = NSWindow(contentViewController: hosting)
        window.title = "Transcribe All Settings"
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 420, height: 340))
        super.init(window: window)
    }

    required init?(coder: NSCoder) {
        fatalError("SettingsWindowController does not support Interface Builder")
    }

    func show() {
        guard let window = window else { return }
        if !window.isVisible {
            window.center()
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

// MARK: - SwiftUI form

private struct SettingsView: View {
    @AppStorage(SettingsKeys.saveFolderPath) private var savePath: String = ""
    @AppStorage(SettingsKeys.ignoreMicrophone) private var ignoreMic: Bool = false
    @AppStorage(SettingsKeys.showNotifications) private var showNotifications: Bool = true
    @AppStorage(SettingsKeys.maxSpeakers) private var maxSpeakers: Int = 3

    var body: some View {
        Form {
            Section("Save Location") {
                HStack {
                    Text(savePath.isEmpty ? "Ask each time" : (savePath as NSString).abbreviatingWithTildeInPath)
                        .foregroundColor(savePath.isEmpty ? .secondary : .primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                }

                HStack {
                    Button("Change…") { pickSaveFolder() }
                    if !savePath.isEmpty {
                        Button("Clear") { savePath = "" }
                    }
                    Spacer()
                }
            }

            Section("Recording") {
                Toggle("Ignore microphone (capture system audio only)", isOn: $ignoreMic)
                    .help("Useful when testing with a Zoom recording playing on your Mac — stops office background noise from polluting the transcript.")
                Toggle("Show notifications", isOn: $showNotifications)
            }

            Section("Speaker Diarization") {
                Stepper(value: $maxSpeakers, in: 1...6) {
                    Text("Max speakers: \(maxSpeakers)")
                }
                .help("Upper bound for how many distinct speakers the diarizer can identify in system audio. Leave at 3 for typical meetings.")
            }
        }
        .formStyle(.grouped)
        .padding()
        .frame(width: 420)
    }

    private func pickSaveFolder() {
        let panel = NSOpenPanel()
        panel.title = "Choose a folder to save transcriptions"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Select"
        if panel.runModal() == .OK, let url = panel.url {
            savePath = url.path
        }
    }
}
