import Foundation

/// Persistent queue of recording sessions in various states.
///
/// - `.transcribing`  — whisper/diarization running in the background.
/// - `.pending`       — transcription finished, awaiting a save destination.
/// - `.failed`        — processing errored; user can retry manually or discard.
///
/// Persisted as `queue.json` at the cache root so state survives app restarts.
/// Session audio + markdown live in `<cacheRoot>/<sessionDir>/`, and removing
/// the session directory is enough to clean up.
@MainActor
final class TranscriptionQueue {
    enum State: String, Codable {
        case transcribing
        case pending
        case failed
    }

    struct Item: Codable, Identifiable, Equatable {
        let id: UUID
        var sessionDirectoryPath: String
        var startedAt: Date
        var endedAt: Date
        var state: State
        var errorMessage: String?
        var microphoneSkipped: Bool

        var sessionDirectory: URL {
            URL(fileURLWithPath: sessionDirectoryPath, isDirectory: true)
        }
        var transcriptURL: URL {
            sessionDirectory.appendingPathComponent("transcript.md")
        }
        var systemAudioURL: URL {
            sessionDirectory.appendingPathComponent("system.wav")
        }
        var microphoneAudioURL: URL {
            sessionDirectory.appendingPathComponent("microphone.wav")
        }
        var durationSeconds: Double {
            endedAt.timeIntervalSince(startedAt)
        }
    }

    private let storeURL: URL
    private let onChange: () -> Void
    private(set) var items: [Item] = []

    init(storeURL: URL, onChange: @escaping () -> Void) {
        self.storeURL = storeURL
        self.onChange = onChange
        load()
        reconcileOnLaunch()
    }

    // MARK: - Mutations

    @discardableResult
    func append(_ item: Item) -> Item {
        items.append(item)
        persist()
        onChange()
        return item
    }

    func update(id: UUID, mutate: (inout Item) -> Void) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        mutate(&items[idx])
        persist()
        onChange()
    }

    func remove(id: UUID) {
        items.removeAll { $0.id == id }
        persist()
        onChange()
    }

    // MARK: - Queries

    var pendingItems: [Item] {
        items.filter { $0.state == .pending }
    }
    var transcribingItems: [Item] {
        items.filter { $0.state == .transcribing }
    }
    var failedItems: [Item] {
        items.filter { $0.state == .failed }
    }
    var hasWork: Bool {
        !items.isEmpty
    }
    var unsavedCount: Int {
        pendingItems.count + transcribingItems.count + failedItems.count
    }

    func nextTranscribing() -> Item? {
        items.first { $0.state == .transcribing }
    }

    func item(id: UUID) -> Item? {
        items.first { $0.id == id }
    }

    // MARK: - Persistence

    private func load() {
        guard let data = try? Data(contentsOf: storeURL) else { return }
        guard let decoded = try? JSONDecoder.iso.decode([Item].self, from: data) else {
            NSLog("TranscriptionQueue: failed to decode queue.json — ignoring")
            return
        }
        // Drop items whose session directory no longer exists (user cleaned up manually).
        items = decoded.filter { FileManager.default.fileExists(atPath: $0.sessionDirectoryPath) }
    }

    private func persist() {
        do {
            let data = try JSONEncoder.iso.encode(items)
            try data.write(to: storeURL, options: .atomic)
        } catch {
            NSLog("TranscriptionQueue: persist failed — \(error.localizedDescription)")
        }
    }

    /// Called after load(): fix up items that were in `.transcribing` state
    /// when the app last quit. If their markdown exists, they actually finished
    /// and belong in `.pending`. Otherwise they were interrupted mid-whisper and
    /// should be marked `.failed` so the user sees them.
    private func reconcileOnLaunch() {
        var changed = false
        for i in 0..<items.count where items[i].state == .transcribing {
            if FileManager.default.fileExists(atPath: items[i].transcriptURL.path) {
                items[i].state = .pending
            } else {
                items[i].state = .failed
                items[i].errorMessage = "Transcription was interrupted (app quit while processing)."
            }
            changed = true
        }
        if changed { persist() }
    }
}

private extension JSONEncoder {
    static var iso: JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }
}

private extension JSONDecoder {
    static var iso: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }
}
