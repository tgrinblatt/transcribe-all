import Foundation
import AVFoundation
import ScreenCaptureKit
import CoreMedia

final class AudioRecorder: NSObject {
    struct Result {
        let systemAudioURL: URL?
        let microphoneURL: URL?
        let sessionDirectory: URL
        let startedAt: Date
        let endedAt: Date
        /// True when the user disabled microphone capture for this session
        /// (via the "Ignore Microphone" toggle). Lets downstream code distinguish
        /// "mic was skipped on purpose" from "mic silently produced nothing".
        let microphoneSkipped: Bool
    }

    enum RecorderError: LocalizedError {
        case noDisplayAvailable
        case notStarted

        var errorDescription: String? {
            switch self {
            case .noDisplayAvailable: return "No display available for system audio capture."
            case .notStarted: return "Recorder was not started."
            }
        }
    }

    // Stored to disk as 16 kHz mono 16-bit PCM WAV (whisper-friendly).
    private let wavSettings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVSampleRateKey: 16_000,
        AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 16,
        AVLinearPCMIsFloatKey: false,
        AVLinearPCMIsBigEndianKey: false,
        AVLinearPCMIsNonInterleaved: false
    ]

    private var stream: SCStream?
    private var audioEngine: AVAudioEngine?

    private var systemFile: AVAudioFile?
    private var micFile: AVAudioFile?

    // AVAudioFile.processingFormat is what write(from:) actually wants —
    // typically 16 kHz mono Float32 non-interleaved, derived from wavSettings.
    private var fileProcessingFormat: AVAudioFormat?

    private var systemURL: URL?
    private var micURL: URL?
    private var sessionDirectory: URL?
    private var startedAt: Date?

    private var systemConverter: AVAudioConverter?
    private var micConverter: AVAudioConverter?
    private var micInputFormat: AVAudioFormat?

    private let writeQueue = DispatchQueue(label: "com.tyler.transcribeall.write")
    private var microphoneSkipped = false

    func start(sessionDirectory: URL, recordMicrophone: Bool) async throws {
        self.sessionDirectory = sessionDirectory
        self.microphoneSkipped = !recordMicrophone
        let systemURL = sessionDirectory.appendingPathComponent("system.wav")
        self.systemURL = systemURL

        let sys = try AVAudioFile(forWriting: systemURL, settings: wavSettings)
        systemFile = sys
        fileProcessingFormat = sys.processingFormat

        if recordMicrophone {
            let micURL = sessionDirectory.appendingPathComponent("microphone.wav")
            self.micURL = micURL
            micFile = try AVAudioFile(forWriting: micURL, settings: wavSettings)
        } else {
            self.micURL = nil
            micFile = nil
        }

        do {
            try await startSystemAudioCapture()
            if recordMicrophone {
                try startMicrophoneCapture()
            }
        } catch {
            // Tear down anything that succeeded before the failure so we don't
            // leave a dangling SCStream or audio engine running in the background.
            await teardownAfterFailedStart()
            throw error
        }

        startedAt = Date()
    }

    private func teardownAfterFailedStart() async {
        if let stream = stream {
            try? await stream.stopCapture()
        }
        stream = nil

        if let engine = audioEngine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        audioEngine = nil

        writeQueue.sync {
            systemFile = nil
            micFile = nil
        }

        systemConverter = nil
        micConverter = nil
        fileProcessingFormat = nil
    }

    func stop() async throws -> Result {
        guard let sessionDirectory = sessionDirectory, let startedAt = startedAt else {
            throw RecorderError.notStarted
        }

        if let stream = stream {
            try? await stream.stopCapture()
        }
        stream = nil

        if let engine = audioEngine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        audioEngine = nil

        writeQueue.sync {
            systemFile = nil
            micFile = nil
        }

        let endedAt = Date()
        let sys = systemURL.flatMap { nonEmptyURL($0) }
        let mic = micURL.flatMap { nonEmptyURL($0) }

        return Result(
            systemAudioURL: sys,
            microphoneURL: mic,
            sessionDirectory: sessionDirectory,
            startedAt: startedAt,
            endedAt: endedAt,
            microphoneSkipped: microphoneSkipped
        )
    }

    /// Copies a CMSampleBuffer's audio data into an AVAudioPCMBuffer without
    /// assuming a fixed AudioBufferList size. Works for both interleaved and
    /// non-interleaved multi-channel layouts.
    private func copyPCMBuffer(from sampleBuffer: CMSampleBuffer, format: AVAudioFormat, frameCount: AVAudioFrameCount) -> AVAudioPCMBuffer? {
        guard let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else { return nil }
        pcm.frameLength = frameCount

        do {
            try sampleBuffer.withAudioBufferList { srcList, _ in
                let dest = UnsafeMutableAudioBufferListPointer(pcm.mutableAudioBufferList)
                let count = min(srcList.count, dest.count)
                for i in 0..<count {
                    let src = srcList[i]
                    let dst = dest[i]
                    if let srcData = src.mData, let dstData = dst.mData {
                        let bytes = Int(min(src.mDataByteSize, dst.mDataByteSize))
                        memcpy(dstData, srcData, bytes)
                    }
                }
            }
        } catch {
            return nil
        }
        return pcm
    }

    private func nonEmptyURL(_ url: URL) -> URL? {
        // A WAV with just a header is typically <5 KB. A real recording at 16 kHz
        // mono 16-bit produces ~32 KB/sec, so anything under ~48 KB (1.5s of audio)
        // is either silent or capture never started — not worth sending to whisper.
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? Int, size > 48_000 else {
            return nil
        }
        return url
    }

    // MARK: - System audio via ScreenCaptureKit

    private func startSystemAudioCapture() async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first else {
            throw RecorderError.noDisplayAvailable
        }

        let excluded = content.applications.filter { $0.bundleIdentifier == Bundle.main.bundleIdentifier }
        let filter = SCContentFilter(display: display, excludingApplications: excluded, exceptingWindows: [])

        let config = SCStreamConfiguration()
        config.capturesAudio = true
        config.excludesCurrentProcessAudio = true
        config.sampleRate = 48_000
        config.channelCount = 2
        // Minimize video — we only care about audio.
        config.width = 2
        config.height = 2
        config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        config.queueDepth = 6
        config.showsCursor = false

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: writeQueue)
        // Dummy video output is required by SCStream — attach and drop frames.
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: writeQueue)

        try await stream.startCapture()
        self.stream = stream
    }

    // MARK: - Microphone via AVAudioEngine

    private func startMicrophoneCapture() throws {
        guard let target = fileProcessingFormat else {
            throw NSError(domain: "TranscribeAll", code: 2, userInfo: [NSLocalizedDescriptionKey: "Microphone file not initialized."])
        }

        let engine = AVAudioEngine()
        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        micInputFormat = inputFormat

        guard let converter = AVAudioConverter(from: inputFormat, to: target) else {
            throw NSError(domain: "TranscribeAll", code: 1, userInfo: [NSLocalizedDescriptionKey: "Could not create microphone converter."])
        }
        micConverter = converter

        input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { [weak self] buffer, _ in
            guard let self = self else { return }
            self.writeQueue.async {
                self.handleMicrophoneBuffer(buffer)
            }
        }

        engine.prepare()
        try engine.start()
        audioEngine = engine
    }

    private func handleMicrophoneBuffer(_ buffer: AVAudioPCMBuffer) {
        guard let converter = micConverter,
              let file = micFile,
              let target = fileProcessingFormat else { return }

        let ratio = target.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1024
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }

        var fed = false
        var error: NSError?
        converter.convert(to: outBuffer, error: &error) { _, status in
            if fed {
                status.pointee = .noDataNow
                return nil
            }
            fed = true
            status.pointee = .haveData
            return buffer
        }

        if error != nil { return }
        try? file.write(from: outBuffer)
    }

    // MARK: - System audio buffer handling

    private func handleSystemSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        guard let formatDescription = sampleBuffer.formatDescription,
              let asbdPointer = CMAudioFormatDescriptionGetStreamBasicDescription(formatDescription) else { return }

        var asbd = asbdPointer.pointee
        guard let inputFormat = AVAudioFormat(streamDescription: &asbd) else { return }

        let numSamples = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
        guard numSamples > 0 else { return }

        // Use the Swift-friendly API that allocates an AudioBufferList of the
        // correct size. The old stack-allocated AudioBufferList() only has room
        // for one buffer slot and fails with ArrayTooSmall on non-interleaved
        // multi-channel audio — which is exactly what ScreenCaptureKit delivers.
        guard let inputBuffer = copyPCMBuffer(from: sampleBuffer, format: inputFormat, frameCount: numSamples) else {
            return
        }

        guard let target = fileProcessingFormat else { return }

        if systemConverter == nil {
            systemConverter = AVAudioConverter(from: inputFormat, to: target)
        }
        guard let converter = systemConverter, let file = systemFile else { return }

        let ratio = target.sampleRate / inputFormat.sampleRate
        let capacity = AVAudioFrameCount(Double(numSamples) * ratio) + 1024
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }

        var fed = false
        var convError: NSError?
        converter.convert(to: outBuffer, error: &convError) { _, status in
            if fed {
                status.pointee = .noDataNow
                return nil
            }
            fed = true
            status.pointee = .haveData
            return inputBuffer
        }

        if convError != nil { return }
        try? file.write(from: outBuffer)
    }
}

extension AudioRecorder: SCStreamDelegate, SCStreamOutput {
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        NSLog("SCStream stopped: \(error.localizedDescription)")
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard sampleBuffer.isValid else { return }
        switch type {
        case .audio:
            handleSystemSampleBuffer(sampleBuffer)
        default:
            return
        }
    }
}
