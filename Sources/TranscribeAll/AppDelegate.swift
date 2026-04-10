import AppKit
import Foundation
import UserNotifications

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    // MARK: - UI

    private var statusItem: NSStatusItem!
    private var statusMenuItem: NSMenuItem!
    private var toggleMenuItem: NSMenuItem!
    private var saveLocationMenuItem: NSMenuItem!
    private var setFolderMenuItem: NSMenuItem!
    private var clearFolderMenuItem: NSMenuItem!
    private var ignoreMicrophoneMenuItem: NSMenuItem!
    private var pendingSection: [NSMenuItem] = []

    // MARK: - Recording state

    private var recorder: AudioRecorder?
    private var isRecording = false
    private var recordingStartedAt: Date?

    // MARK: - Transcription queue / processor

    private var queue: TranscriptionQueue!
    private var processingTask: Task<Void, Never>?

    // MARK: - Preferences
    // Keys live in SettingsKeys so the SwiftUI settings view and this file
    // share a single source of truth.

    /// Where in-progress recordings + pending transcripts live.
    static let cacheRoot: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        let url = base.appendingPathComponent("TranscribeAll", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    // MARK: - Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        SettingsDefaults.registerDefaults()
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }

        queue = TranscriptionQueue(
            storeURL: AppDelegate.cacheRoot.appendingPathComponent("queue.json"),
            onChange: { [weak self] in
                Task { @MainActor in self?.rebuildMenu() }
            }
        )

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        rebuildMenu()
        refreshStatusButton()

        // Resume processing if the queue has transcribing items left over from a prior run.
        kickProcessor()
    }

    // MARK: - Menu construction

    private func rebuildMenu() {
        let menu = NSMenu()

        statusMenuItem = NSMenuItem(title: statusLine(), action: nil, keyEquivalent: "")
        statusMenuItem.isEnabled = false
        menu.addItem(statusMenuItem)

        menu.addItem(NSMenuItem.separator())

        toggleMenuItem = NSMenuItem(
            title: isRecording ? "Stop Recording" : "Start Recording",
            action: #selector(toggleRecording),
            keyEquivalent: "r"
        )
        toggleMenuItem.target = self
        menu.addItem(toggleMenuItem)

        menu.addItem(NSMenuItem.separator())

        // Pending Transcripts section
        let unsaved = queue.items.filter { $0.state != .transcribing || true }
        if !queue.items.isEmpty {
            let header = NSMenuItem(title: "Pending Transcripts (\(queue.unsavedCount))", action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)

            for item in queue.items.reversed() {  // newest first
                menu.addItem(makePendingMenuItem(for: item))
            }

            if !queue.pendingItems.isEmpty || !queue.failedItems.isEmpty {
                let discardAll = NSMenuItem(title: "Discard All Pending", action: #selector(discardAllPending), keyEquivalent: "")
                discardAll.target = self
                menu.addItem(discardAll)
            }

            menu.addItem(NSMenuItem.separator())
            _ = unsaved  // silence warning
        }

        // Save folder preference
        saveLocationMenuItem = NSMenuItem(title: saveLocationTitle(), action: nil, keyEquivalent: "")
        saveLocationMenuItem.isEnabled = false
        menu.addItem(saveLocationMenuItem)

        setFolderMenuItem = NSMenuItem(title: "Set Save Folder…", action: #selector(pickSaveFolder), keyEquivalent: "s")
        setFolderMenuItem.target = self
        menu.addItem(setFolderMenuItem)

        if resolvedSaveFolder() != nil {
            clearFolderMenuItem = NSMenuItem(title: "Clear Save Folder", action: #selector(clearSaveFolder), keyEquivalent: "")
            clearFolderMenuItem.target = self
            menu.addItem(clearFolderMenuItem)
        }

        menu.addItem(NSMenuItem.separator())

        ignoreMicrophoneMenuItem = NSMenuItem(title: "Ignore Microphone", action: #selector(toggleIgnoreMicrophone), keyEquivalent: "m")
        ignoreMicrophoneMenuItem.target = self
        ignoreMicrophoneMenuItem.state = isMicrophoneIgnored ? .on : .off
        menu.addItem(ignoreMicrophoneMenuItem)

        menu.addItem(NSMenuItem.separator())

        let openFolder = NSMenuItem(title: "Open Current Save Folder", action: #selector(openSaveFolder), keyEquivalent: "o")
        openFolder.target = self
        menu.addItem(openFolder)

        let settings = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)

        menu.addItem(NSMenuItem.separator())

        let quit = NSMenuItem(title: "Quit Transcribe All", action: #selector(quitApp), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        statusItem.menu = menu
    }

    private func makePendingMenuItem(for item: TranscriptionQueue.Item) -> NSMenuItem {
        let formatter = DateFormatter()
        formatter.dateFormat = "MMM d, h:mm a"
        let time = formatter.string(from: item.startedAt)
        let dur = formatDuration(Int(item.durationSeconds))

        let prefix: String
        switch item.state {
        case .transcribing: prefix = "⏳"
        case .pending:      prefix = "📄"
        case .failed:       prefix = "⚠️"
        }

        let title = "\(prefix)  \(time) · \(dur)"
        let menuItem = NSMenuItem(title: title, action: nil, keyEquivalent: "")

        // Build submenu: Save / Reveal / Discard
        let sub = NSMenu()

        if item.state == .pending {
            let save = NSMenuItem(title: "Save to Folder…", action: #selector(savePendingItem(_:)), keyEquivalent: "")
            save.target = self
            save.representedObject = item.id.uuidString
            sub.addItem(save)
        } else if item.state == .transcribing {
            let info = NSMenuItem(title: "Transcribing…", action: nil, keyEquivalent: "")
            info.isEnabled = false
            sub.addItem(info)
        } else if item.state == .failed {
            let retryInfo = NSMenuItem(title: item.errorMessage ?? "Failed", action: nil, keyEquivalent: "")
            retryInfo.isEnabled = false
            sub.addItem(retryInfo)
        }

        let reveal = NSMenuItem(title: "Reveal in Finder", action: #selector(revealPendingItem(_:)), keyEquivalent: "")
        reveal.target = self
        reveal.representedObject = item.id.uuidString
        sub.addItem(reveal)

        sub.addItem(NSMenuItem.separator())

        let discard = NSMenuItem(title: "Discard", action: #selector(discardPendingItem(_:)), keyEquivalent: "")
        discard.target = self
        discard.representedObject = item.id.uuidString
        sub.addItem(discard)

        menuItem.submenu = sub
        return menuItem
    }

    private func statusLine() -> String {
        if isRecording {
            let elapsed = recordingStartedAt.map { Int(Date().timeIntervalSince($0)) } ?? 0
            return "Recording (\(formatDuration(elapsed)))"
        }
        let transcribing = queue.transcribingItems.count
        let pending = queue.pendingItems.count
        if transcribing > 0 && pending > 0 {
            return "Transcribing \(transcribing) · \(pending) pending save"
        } else if transcribing > 0 {
            return "Transcribing \(transcribing)"
        } else if pending > 0 {
            return "\(pending) pending save"
        }
        return "Idle"
    }

    private func saveLocationTitle() -> String {
        if let folder = resolvedSaveFolder() {
            return "Save Location: \(folder.lastPathComponent)"
        }
        return "Save Location: Ask each time"
    }

    // MARK: - Status button

    private func refreshStatusButton() {
        guard let button = statusItem.button else { return }
        if isRecording {
            button.title = "● REC"
            button.contentTintColor = .systemRed
        } else if queue.transcribingItems.count > 0 {
            button.title = "⏳"
            button.contentTintColor = nil
        } else if queue.pendingItems.count > 0 {
            button.title = "🎙 \(queue.pendingItems.count)"
            button.contentTintColor = nil
        } else {
            button.title = "🎙"
            button.contentTintColor = nil
        }
    }

    private func formatDuration(_ seconds: Int) -> String {
        let m = seconds / 60, s = seconds % 60
        return String(format: "%d:%02d", m, s)
    }

    // MARK: - Save folder preference

    private func resolvedSaveFolder() -> URL? {
        guard let path = UserDefaults.standard.string(forKey: SettingsKeys.saveFolderPath),
              FileManager.default.fileExists(atPath: path) else {
            return nil
        }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    @objc private func pickSaveFolder() {
        let panel = NSOpenPanel()
        panel.title = "Choose a folder to save transcriptions"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Select"

        guard panel.runModal() == .OK, let url = panel.url else { return }
        UserDefaults.standard.set(url.path, forKey: SettingsKeys.saveFolderPath)
        rebuildMenu()
    }

    @objc private func clearSaveFolder() {
        UserDefaults.standard.removeObject(forKey: SettingsKeys.saveFolderPath)
        rebuildMenu()
    }

    // MARK: - Ignore microphone toggle

    private var isMicrophoneIgnored: Bool {
        UserDefaults.standard.bool(forKey: SettingsKeys.ignoreMicrophone)
    }

    @objc private func toggleIgnoreMicrophone() {
        let newValue = !isMicrophoneIgnored
        UserDefaults.standard.set(newValue, forKey: SettingsKeys.ignoreMicrophone)
        ignoreMicrophoneMenuItem.state = newValue ? .on : .off
    }

    @objc private func openSettings() {
        SettingsWindowController.shared.show()
    }

    @objc private func openSaveFolder() {
        if let folder = resolvedSaveFolder() {
            NSWorkspace.shared.open(folder)
        } else {
            NSWorkspace.shared.open(AppDelegate.cacheRoot)
        }
    }

    // MARK: - Recording flow

    @objc private func toggleRecording() {
        if isRecording {
            Task { await stopRecording() }
        } else {
            Task { await startRecording() }
        }
    }

    private func startRecording() async {
        let recorder = AudioRecorder()
        let timestamp = AppDelegate.timestampString()
        let sessionDir = AppDelegate.cacheRoot.appendingPathComponent("Session \(timestamp)", isDirectory: true)
        try? FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)

        do {
            try await recorder.start(sessionDirectory: sessionDir, recordMicrophone: !isMicrophoneIgnored)
            self.recorder = recorder
            self.isRecording = true
            self.recordingStartedAt = Date()
            refreshStatusButton()
            rebuildMenu()
            notify(title: "Recording started", body: "Transcribe All is listening.")
        } catch {
            // Clean up empty session dir if start failed.
            try? FileManager.default.removeItem(at: sessionDir)
            presentError("Failed to start recording", error: error)
        }
    }

    /// Stops audio capture immediately and hands the session off to the background
    /// processor. Returns as soon as the recorder is torn down — the user can start
    /// a new recording right away.
    private func stopRecording() async {
        guard let recorder = recorder else { return }
        self.recorder = nil
        self.isRecording = false

        let result: AudioRecorder.Result
        do {
            result = try await recorder.stop()
        } catch {
            presentError("Failed to stop recording", error: error)
            refreshStatusButton()
            rebuildMenu()
            return
        }

        // Enqueue the session for background transcription.
        let item = TranscriptionQueue.Item(
            id: UUID(),
            sessionDirectoryPath: result.sessionDirectory.path,
            startedAt: result.startedAt,
            endedAt: result.endedAt,
            state: .transcribing,
            errorMessage: nil,
            microphoneSkipped: result.microphoneSkipped
        )
        queue.append(item)

        refreshStatusButton()
        rebuildMenu()
        notify(title: "Recording stopped", body: "Transcribing in background…")

        kickProcessor()
    }

    // MARK: - Background processor

    private func kickProcessor() {
        guard processingTask == nil, queue.nextTranscribing() != nil else { return }

        processingTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while let next = self.queue.nextTranscribing() {
                await self.processItem(next)
                self.refreshStatusButton()
            }
            self.processingTask = nil
            self.refreshStatusButton()
            self.rebuildMenu()
        }
    }

    private func processItem(_ item: TranscriptionQueue.Item) async {
        // Reconstruct an AudioRecorder.Result from the session directory.
        let fm = FileManager.default
        let sysURL: URL? = fm.fileExists(atPath: item.systemAudioURL.path) ? item.systemAudioURL : nil
        let micURL: URL? = fm.fileExists(atPath: item.microphoneAudioURL.path) ? item.microphoneAudioURL : nil

        let result = AudioRecorder.Result(
            systemAudioURL: sysURL,
            microphoneURL: micURL,
            sessionDirectory: item.sessionDirectory,
            startedAt: item.startedAt,
            endedAt: item.endedAt,
            microphoneSkipped: item.microphoneSkipped
        )

        let transcript: WhisperRunner.SessionTranscript
        do {
            let runner = WhisperRunner()
            let maxSpeakers = max(1, UserDefaults.standard.integer(forKey: SettingsKeys.maxSpeakers))
            transcript = try await runner.transcribeSession(result: result, maxSpeakers: maxSpeakers)
        } catch {
            queue.update(id: item.id) {
                $0.state = .failed
                $0.errorMessage = error.localizedDescription
            }
            notify(title: "Transcription failed", body: error.localizedDescription)
            return
        }

        let markdown = renderMarkdown(result: result, transcript: transcript)
        do {
            try markdown.write(to: item.transcriptURL, atomically: true, encoding: .utf8)
        } catch {
            queue.update(id: item.id) {
                $0.state = .failed
                $0.errorMessage = "Could not write transcript.md: \(error.localizedDescription)"
            }
            return
        }

        // Auto-save if a save folder is set, otherwise park in pending.
        if let folder = resolvedSaveFolder() {
            do {
                let dest = try moveSession(at: item.sessionDirectory, toParent: folder)
                queue.remove(id: item.id)
                notify(title: "Transcription saved", body: dest.lastPathComponent)
            } catch {
                queue.update(id: item.id) {
                    $0.state = .pending
                    $0.errorMessage = "Auto-save failed: \(error.localizedDescription)"
                }
                notify(title: "Saved to Pending", body: "Auto-save to your save folder failed")
            }
        } else {
            queue.update(id: item.id) { $0.state = .pending }
            notify(title: "Transcript ready", body: "Open the menu to save it.")
        }
    }

    /// Moves a session directory into `parent`, avoiding name collisions by
    /// suffixing " (N)" if needed.
    private func moveSession(at sessionDir: URL, toParent parent: URL) throws -> URL {
        let fm = FileManager.default
        let baseName = sessionDir.lastPathComponent
        var dest = parent.appendingPathComponent(baseName, isDirectory: true)
        var suffix = 2
        while fm.fileExists(atPath: dest.path) {
            dest = parent.appendingPathComponent("\(baseName) (\(suffix))", isDirectory: true)
            suffix += 1
        }
        try fm.moveItem(at: sessionDir, to: dest)
        return dest
    }

    // MARK: - Pending item actions

    private func queueItem(from menuItem: NSMenuItem) -> TranscriptionQueue.Item? {
        guard let idString = menuItem.representedObject as? String,
              let id = UUID(uuidString: idString) else { return nil }
        return queue.item(id: id)
    }

    @objc private func savePendingItem(_ sender: NSMenuItem) {
        guard let item = queueItem(from: sender) else { return }

        let panel = NSOpenPanel()
        panel.title = "Save Transcript"
        panel.message = "Choose a folder. The session will be moved there with its transcript.md and audio files."
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Save Here"

        guard panel.runModal() == .OK, let parent = panel.url else { return }

        do {
            let dest = try moveSession(at: item.sessionDirectory, toParent: parent)
            queue.remove(id: item.id)
            NSWorkspace.shared.activateFileViewerSelecting([dest.appendingPathComponent("transcript.md")])
        } catch {
            presentError("Could not save transcript", error: error)
        }
    }

    @objc private func revealPendingItem(_ sender: NSMenuItem) {
        guard let item = queueItem(from: sender) else { return }
        let transcript = item.transcriptURL
        if FileManager.default.fileExists(atPath: transcript.path) {
            NSWorkspace.shared.activateFileViewerSelecting([transcript])
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([item.sessionDirectory])
        }
    }

    @objc private func discardPendingItem(_ sender: NSMenuItem) {
        guard let item = queueItem(from: sender) else { return }
        let alert = NSAlert()
        alert.messageText = "Discard this transcript?"
        alert.informativeText = "The recording and transcript will be deleted permanently."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Discard")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        try? FileManager.default.removeItem(at: item.sessionDirectory)
        queue.remove(id: item.id)
    }

    @objc private func discardAllPending() {
        let count = queue.pendingItems.count + queue.failedItems.count
        guard count > 0 else { return }
        let alert = NSAlert()
        alert.messageText = "Discard \(count) pending transcript\(count == 1 ? "" : "s")?"
        alert.informativeText = "This deletes their recordings and transcripts permanently. Items still transcribing will not be touched."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Discard All")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        for item in queue.pendingItems + queue.failedItems {
            try? FileManager.default.removeItem(at: item.sessionDirectory)
            queue.remove(id: item.id)
        }
    }

    // MARK: - Markdown rendering

    private func renderMarkdown(result: AudioRecorder.Result, transcript: WhisperRunner.SessionTranscript) -> String {
        let dateFormatter = DateFormatter()
        dateFormatter.dateStyle = .full
        dateFormatter.timeStyle = .medium

        let duration = Int(result.endedAt.timeIntervalSince(result.startedAt))

        var md = "# Meeting Transcript\n\n"
        md += "- **Date:** \(dateFormatter.string(from: result.startedAt))\n"
        md += "- **Duration:** \(formatDuration(duration))\n\n"

        if !transcript.warnings.isEmpty {
            md += "> **Warnings:**\n"
            for warning in transcript.warnings {
                md += "> - \(warning)\n"
            }
            md += "\n"
        }

        md += "---\n\n"

        if transcript.segments.isEmpty {
            md += "_No speech detected in either audio stream._\n"
            return md
        }

        md += "## Conversation\n\n"
        md += "_**You** = your microphone, **Speaker N** = diarized voices from system audio. Paragraphs break on speaker change or >8s silence._\n\n"

        let paragraphs = groupIntoParagraphs(segments: transcript.segments, speakerGapSeconds: 8)
        for paragraph in paragraphs {
            let time = formatTimestamp(paragraph.start)
            let speakerLabel: String
            if paragraph.speaker == .me {
                speakerLabel = "You"
            } else if let tag = paragraph.speakerTag {
                speakerLabel = tag
            } else {
                speakerLabel = "Others"
            }
            md += "**[\(time)] \(speakerLabel):** \(paragraph.text)\n\n"
        }

        return md
    }

    private struct Paragraph {
        let speaker: WhisperRunner.Speaker
        let speakerTag: String?
        let start: TimeInterval
        var text: String
    }

    private func groupIntoParagraphs(segments: [WhisperRunner.Segment], speakerGapSeconds: TimeInterval) -> [Paragraph] {
        var paragraphs: [Paragraph] = []
        var lastEnd: TimeInterval = -1

        for segment in segments {
            let cleaned = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if cleaned.isEmpty { continue }

            let shouldBreak: Bool
            if let current = paragraphs.last {
                shouldBreak = current.speaker != segment.speaker
                    || current.speakerTag != segment.speakerTag
                    || (segment.start - lastEnd) > speakerGapSeconds
            } else {
                shouldBreak = true
            }

            if shouldBreak {
                paragraphs.append(Paragraph(
                    speaker: segment.speaker,
                    speakerTag: segment.speakerTag,
                    start: segment.start,
                    text: cleaned
                ))
            } else {
                paragraphs[paragraphs.count - 1].text += " " + cleaned
            }

            lastEnd = segment.end
        }

        for i in 0..<paragraphs.count {
            paragraphs[i].text = paragraphs[i].text.replacingOccurrences(of: "  ", with: " ")
        }
        return paragraphs
    }

    private func formatTimestamp(_ seconds: TimeInterval) -> String {
        let total = Int(seconds)
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%d:%02d", m, s)
    }

    // MARK: - Misc

    @objc private func quitApp() {
        if isRecording {
            let recorder = self.recorder
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                NSApp.terminate(nil)
            }
            Task {
                _ = try? await recorder?.stop()
                await MainActor.run { NSApp.terminate(nil) }
            }
        } else {
            NSApp.terminate(nil)
        }
    }

    private func presentError(_ title: String, error: Error) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = (error as NSError).localizedDescription
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    private func notify(title: String, body: String) {
        guard UserDefaults.standard.bool(forKey: SettingsKeys.showNotifications) else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    static func timestampString() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return formatter.string(from: Date())
    }
}
