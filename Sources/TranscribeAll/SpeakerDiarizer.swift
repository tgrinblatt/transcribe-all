import Foundation

/// Speaker diarization using sherpa-onnx (pyannote segmentation + 3D-Speaker
/// CAM++ embedding + fast clustering). Shells out to a small Python bridge
/// (`diarize.py`) running inside a venv at
/// `~/Library/Application Support/TranscribeAll/sherpa-venv`.
///
/// Returns a per-input-segment label like "Speaker 1" / "Speaker 2"... derived
/// from the diarizer's own segmentation, mapped onto whisper's segments by
/// maximum time overlap. Returns nil for any whisper segment that doesn't
/// overlap a diarizer segment (silence, music filtered out, etc.).
enum SpeakerDiarizer {
    private struct DiarizerSegment: Decodable {
        let start: Double
        let end: Double
        let speaker: Int
    }

    private static let supportRoot: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("TranscribeAll", isDirectory: true)
    }()

    static var pythonBinary: URL { supportRoot.appendingPathComponent("sherpa-venv/bin/python") }
    static var bridgeScript: URL { supportRoot.appendingPathComponent("diarize.py") }
    static var segmentationModel: URL {
        supportRoot.appendingPathComponent("diarization-models/sherpa-onnx-pyannote-segmentation-3-0/model.onnx")
    }
    static var embeddingModel: URL {
        supportRoot.appendingPathComponent("diarization-models/3dspeaker_speech_campplus_sv_en_voxceleb_16k.onnx")
    }

    static var isInstalled: Bool {
        let fm = FileManager.default
        return fm.isExecutableFile(atPath: pythonBinary.path)
            && fm.fileExists(atPath: bridgeScript.path)
            && fm.fileExists(atPath: segmentationModel.path)
            && fm.fileExists(atPath: embeddingModel.path)
    }

    static func assignSpeakers(
        audioURL: URL,
        segmentRanges: [(start: TimeInterval, end: TimeInterval)],
        maxSpeakers: Int = -1
    ) -> [String?] {
        guard !segmentRanges.isEmpty else { return [] }
        guard isInstalled else {
            // Diarization not installed — fall back to no labels rather than crashing.
            return Array(repeating: nil, count: segmentRanges.count)
        }

        let diarizerSegments: [DiarizerSegment]
        do {
            diarizerSegments = try runBridge(audioURL: audioURL, maxSpeakers: maxSpeakers)
        } catch {
            NSLog("SpeakerDiarizer bridge failed: \(error.localizedDescription)")
            return Array(repeating: nil, count: segmentRanges.count)
        }

        guard !diarizerSegments.isEmpty else {
            return Array(repeating: nil, count: segmentRanges.count)
        }

        // Map each whisper segment to a "Speaker N" label by finding the
        // diarizer segment with the largest time overlap.
        let speakerOrder = firstAppearanceOrder(diarizerSegments)
        var labels: [String?] = []
        labels.reserveCapacity(segmentRanges.count)

        for range in segmentRanges {
            let bestSpeaker = bestOverlap(range: range, in: diarizerSegments)
            if let id = bestSpeaker, let position = speakerOrder[id] {
                labels.append("Speaker \(position)")
            } else {
                labels.append(nil)
            }
        }
        return labels
    }

    /// Maps raw diarizer speaker IDs (0-based, model-internal) to 1-based
    /// "Speaker N" positions in order of first appearance in time.
    private static func firstAppearanceOrder(_ segments: [DiarizerSegment]) -> [Int: Int] {
        var order: [Int: Int] = [:]
        var next = 1
        for seg in segments where order[seg.speaker] == nil {
            order[seg.speaker] = next
            next += 1
        }
        return order
    }

    private static func bestOverlap(
        range: (start: TimeInterval, end: TimeInterval),
        in segments: [DiarizerSegment]
    ) -> Int? {
        var bestSpeaker: Int?
        var bestOverlap: Double = 0

        for seg in segments {
            let overlap = min(range.end, seg.end) - max(range.start, seg.start)
            if overlap > bestOverlap {
                bestOverlap = overlap
                bestSpeaker = seg.speaker
            }
        }

        // Require at least 200ms of overlap to claim a speaker — anything
        // less is probably just edge bleed and shouldn't get a label.
        guard bestOverlap >= 0.2 else { return nil }
        return bestSpeaker
    }

    private static func runBridge(audioURL: URL, maxSpeakers: Int) throws -> [DiarizerSegment] {
        let process = Process()
        process.executableURL = pythonBinary

        var arguments = [
            bridgeScript.path,
            audioURL.path,
            segmentationModel.path,
            embeddingModel.path
        ]
        if maxSpeakers > 0 {
            arguments.append(String(maxSpeakers))
        }
        process.arguments = arguments

        // Drain pipes continuously so sherpa-onnx's stderr (model load info,
        // warnings) never blocks on a full kernel buffer.
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        let stdoutCollector = DiarizerDataCollector(pipe: stdoutPipe)
        let stderrCollector = DiarizerDataCollector(pipe: stderrPipe)

        try process.run()

        // Wait with a generous timeout. Diarization on a 1-hour meeting should
        // take well under 10 minutes on Apple Silicon — if we exceed that
        // something is genuinely wrong and we'd rather kill the process than
        // hang the app forever.
        let timeoutSeconds: TimeInterval = 600
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while process.isRunning {
            if Date() >= deadline {
                process.terminate()
                throw NSError(
                    domain: "SpeakerDiarizer",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: "diarization timed out after \(Int(timeoutSeconds))s"]
                )
            }
            Thread.sleep(forTimeInterval: 0.1)
        }

        if process.terminationStatus != 0 {
            throw NSError(
                domain: "SpeakerDiarizer",
                code: Int(process.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: "diarize.py failed: \(stderrCollector.string())"]
            )
        }

        let outData = stdoutCollector.data()
        return try JSONDecoder().decode([DiarizerSegment].self, from: outData)
    }
}

/// Drains a pipe on a background thread so a child process can't deadlock
/// when its output exceeds the kernel pipe buffer (~64 KB).
private final class DiarizerDataCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()

    init(pipe: Pipe) {
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard let self = self else { return }
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            self.lock.lock()
            self.buffer.append(chunk)
            self.lock.unlock()
        }
    }

    func data() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return buffer
    }

    func string() -> String {
        String(data: data(), encoding: .utf8) ?? ""
    }
}
