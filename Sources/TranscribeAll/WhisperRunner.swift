import Foundation

final class WhisperRunner {
    enum Speaker: String {
        case me = "You"
        case others = "Others"
    }

    struct Segment {
        let speaker: Speaker
        let start: TimeInterval
        let end: TimeInterval
        let text: String
        /// For `.others` segments, an optional "Speaker 1" / "Speaker 2" tag
        /// assigned by post-hoc diarization. Nil for `.me` segments.
        var speakerTag: String?
    }

    struct SessionTranscript {
        var segments: [Segment] = []
        var systemPlainText: String?
        var microphonePlainText: String?
        var warnings: [String] = []
    }

    enum WhisperError: LocalizedError {
        case binaryNotFound
        case modelNotFound(URL)
        case processFailed(Int32, String)

        var errorDescription: String? {
            switch self {
            case .binaryNotFound:
                return "whisper.cpp binary not found. Install with: brew install whisper-cpp"
            case .modelNotFound(let url):
                return "Whisper model not found at \(url.path). Run the download step in README.md."
            case .processFailed(let code, let output):
                return "whisper-cli exited with status \(code):\n\(output)"
            }
        }
    }

    static var modelURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("TranscribeAll/ggml-base.en.bin")
    }

    private func locateBinary() -> URL? {
        let candidates = [
            "/opt/homebrew/bin/whisper-cli",
            "/usr/local/bin/whisper-cli",
            "/opt/homebrew/bin/whisper-cpp",
            "/usr/local/bin/whisper-cpp"
        ]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    func transcribeSession(result: AudioRecorder.Result, maxSpeakers: Int = 3) async throws -> SessionTranscript {
        guard let binary = locateBinary() else { throw WhisperError.binaryNotFound }

        let modelURL = WhisperRunner.modelURL
        guard FileManager.default.fileExists(atPath: modelURL.path) else {
            throw WhisperError.modelNotFound(modelURL)
        }

        var transcript = SessionTranscript()

        if let systemURL = result.systemAudioURL {
            do {
                var segments = try await transcribe(audioURL: systemURL, binary: binary, modelURL: modelURL, speaker: .others)
                // Assign speaker tags via simple pitch-clustering diarization.
                let ranges = segments.map { ($0.start, $0.end) }
                let tags = SpeakerDiarizer.assignSpeakers(audioURL: systemURL, segmentRanges: ranges, maxSpeakers: maxSpeakers)
                for i in 0..<segments.count where i < tags.count {
                    segments[i].speakerTag = tags[i]
                }
                transcript.segments.append(contentsOf: segments)
                transcript.systemPlainText = segments.map { $0.text }.joined(separator: " ")
            } catch {
                transcript.warnings.append("System audio transcription failed: \(error.localizedDescription)")
            }
        } else {
            transcript.warnings.append("No system audio was captured (nothing playing on your Mac, or screen recording permission missing).")
        }

        if let micURL = result.microphoneURL {
            do {
                let segments = try await transcribe(audioURL: micURL, binary: binary, modelURL: modelURL, speaker: .me)
                transcript.segments.append(contentsOf: segments)
                transcript.microphonePlainText = segments.map { $0.text }.joined(separator: " ")
            } catch {
                transcript.warnings.append("Microphone transcription failed: \(error.localizedDescription)")
            }
        } else if !result.microphoneSkipped {
            transcript.warnings.append("No microphone audio was captured.")
        }

        transcript.segments.sort { $0.start < $1.start }
        return transcript
    }

    private func transcribe(audioURL: URL, binary: URL, modelURL: URL, speaker: Speaker) async throws -> [Segment] {
        let outputBase = audioURL.deletingPathExtension()

        let process = Process()
        process.executableURL = binary
        process.arguments = [
            "-m", modelURL.path,
            "-f", audioURL.path,
            "-oj",                  // JSON output with timestamps
            "-of", outputBase.path,
            "-l", "en",
            "-sns",                 // suppress non-speech tokens like [MUSIC], [BLANK_AUDIO]
            "-nth", "0.8",          // aggressive no-speech threshold (default 0.6)
            "-et", "2.8"            // higher entropy threshold — music/noise has high entropy
        ]

        // Use separate pipes for stdout and stderr and drain them on a background
        // queue. Whisper writes a lot of stderr (model load + per-segment timing
        // info), and a single shared pipe filled past its ~64 KB buffer would
        // block whisper-cli's write() and deadlock the recording.
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let stderrCollector = AsyncDataCollector(pipe: stderrPipe)
        let stdoutCollector = AsyncDataCollector(pipe: stdoutPipe)

        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[Segment], Error>) in
            // IMPORTANT: register the termination handler BEFORE process.run().
            // If the process exits faster than we'd otherwise hook it, the handler
            // would never fire and the continuation would hang forever.
            process.terminationHandler = { proc in
                let stderr = stderrCollector.string()
                _ = stdoutCollector.string()  // drain so the process can exit cleanly
                if proc.terminationStatus != 0 {
                    continuation.resume(throwing: WhisperError.processFailed(proc.terminationStatus, stderr))
                    return
                }
                let jsonURL = outputBase.appendingPathExtension("json")
                do {
                    let segments = try Self.parseSegments(jsonURL: jsonURL, speaker: speaker)
                    continuation.resume(returning: segments)
                } catch {
                    continuation.resume(throwing: error)
                }
            }

            do {
                try process.run()
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }

    private static func parseSegments(jsonURL: URL, speaker: Speaker) throws -> [Segment] {
        let data = try Data(contentsOf: jsonURL)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let transcription = root["transcription"] as? [[String: Any]] else {
            return []
        }

        var segments: [Segment] = []
        for entry in transcription {
            let rawText = (entry["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawText.isEmpty else { continue }
            guard !isNoiseSegment(rawText) else { continue }

            var start: TimeInterval = 0
            var end: TimeInterval = 0
            if let offsets = entry["offsets"] as? [String: Any] {
                if let from = offsets["from"] as? Int { start = Double(from) / 1000.0 }
                if let to = offsets["to"] as? Int { end = Double(to) / 1000.0 }
            }
            segments.append(Segment(speaker: speaker, start: start, end: end, text: rawText))
        }
        return segments
    }

    /// Detects whisper's non-speech markers and the common hallucinations it
    /// emits when fed music or silence — so they don't pollute the transcript.
    private static func isNoiseSegment(_ text: String) -> Bool {
        let normalized = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)

        let bracketPatterns = [
            "[music]", "[music playing]", "[background music]",
            "[♪]", "♪", "[♫]", "♫", "[♬]", "♬",
            "[blank_audio]", "[silence]", "[silent]",
            "[inaudible]", "[unintelligible]", "[sound]", "[sounds]",
            "[applause]", "[laughter]", "[noise]", "[static]",
            "(music)", "(music playing)", "(background music)",
            "(inaudible)", "(silence)", "(applause)"
        ]
        for pattern in bracketPatterns where normalized == pattern || (normalized.contains(pattern) && normalized.count < pattern.count + 6) {
            return true
        }

        let letters = normalized.unicodeScalars.filter { CharacterSet.letters.contains($0) }
        if letters.isEmpty { return true }

        let knownHallucinations: Set<String> = [
            "thank you.", "thank you", "thanks for watching", "thanks for watching.",
            "you", "you.", ".", "..", "...", "bye.", "bye", "okay.", "okay"
        ]
        if knownHallucinations.contains(normalized) { return true }

        return false
    }
}

/// Continuously drains a Pipe on a background queue so a child process can't
/// block on write() when its output exceeds the pipe's kernel buffer.
private final class AsyncDataCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    init(pipe: Pipe) {
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard let self = self else { return }
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            self.lock.lock()
            self.data.append(chunk)
            self.lock.unlock()
        }
    }

    func string() -> String {
        lock.lock()
        defer { lock.unlock() }
        return String(data: data, encoding: .utf8) ?? ""
    }
}
