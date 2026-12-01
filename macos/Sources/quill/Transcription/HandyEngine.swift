@preconcurrency import AVFoundation
import Foundation

/// Uses Handy's installed command-line transcription path so Quill can reuse
/// Handy's local GGUF models without bundling a second inference runtime.
actor HandyEngine: TranscriptionEngine {
    enum EngineError: Error, CustomStringConvertible {
        case executableNotFound
        case unreadableAudio(URL, Error?)
        case conversionFailed(String)
        case processFailed(Int32, String)
        case invalidOutput(String)

        var description: String {
            switch self {
            case .executableNotFound:
                return "Handy executable not found"
            case .unreadableAudio(let url, let error):
                return "unreadable or empty audio \(url.lastPathComponent)"
                    + (error.map { ": \($0)" } ?? "")
            case .conversionFailed(let message):
                return "can't convert audio for Handy: \(message)"
            case .processFailed(let status, let output):
                return "Handy failed (status \(status))"
                    + (output.isEmpty ? "" : ": \(output)")
            case .invalidOutput(let message):
                return "Handy returned invalid output: \(message)"
            }
        }
    }

    nonisolated let name = "handy"
    nonisolated let model: String

    private let executable: URL?

    /// Handy's batch path crashes on very long files, so keep each request bounded.
    private static let maxChunkDuration: TimeInterval = 300

    init(model: String = Config.handyModel()) {
        self.model = model
        executable = Self.findExecutable()
    }

    func prepare() async throws {
        guard executable != nil else { throw EngineError.executableNotFound }
    }

    func transcribe(_ audio: URL) async throws -> [TranscriptSegment] {
        guard let executable else { throw EngineError.executableNotFound }
        let wav = try Self.makeWAV(from: audio)
        defer { try? FileManager.default.removeItem(at: wav) }
        let chunks = try Self.splitWAV(wav, maxDuration: Self.maxChunkDuration)
        defer { chunks.forEach { try? FileManager.default.removeItem(at: $0) } }

        var segments: [TranscriptSegment] = []
        for (index, chunk) in chunks.enumerated() {
            let output = try run(executable: executable, wav: chunk)
            let text = output.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let start = TimeInterval(index) * Self.maxChunkDuration
            segments.append(TranscriptSegment(
                start: start,
                end: start + output.duration,
                text: text
            ))
        }
        return segments
    }

    func release() async {}

    static func findExecutable() -> URL? {
        let candidates = [
            "/Applications/Handy.app/Contents/MacOS/handy",
            "/usr/local/bin/handy",
            "/opt/homebrew/bin/handy",
        ]
        return candidates
            .map { URL(fileURLWithPath: $0) }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    private struct Result {
        let text: String
        let duration: TimeInterval
    }

    private final class InputState: @unchecked Sendable {
        var supplied = false
    }

    private func run(executable: URL, wav: URL) throws -> Result {
        let task = Process()
        let stdout = Pipe()
        task.executableURL = executable
        task.arguments = [
            "--transcribe-file", wav.path,
            "--model", model,
            "--json",
        ]
        task.standardOutput = stdout
        task.standardError = FileHandle.nullDevice
        try task.run()
        task.waitUntilExit()

        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        let rawOutput = String(data: data, encoding: .utf8) ?? ""
        guard task.terminationStatus == 0 else {
            throw EngineError.processFailed(task.terminationStatus, rawOutput)
        }
        guard
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let text = json["text"] as? String
        else {
            throw EngineError.invalidOutput(rawOutput)
        }
        let duration = json["audio_secs"] as? Double ?? 0
        return Result(text: text, duration: duration)
    }

    private static func splitWAV(
        _ wav: URL,
        maxDuration: TimeInterval
    ) throws -> [URL] {
        var chunks: [URL] = []
        do {
            let input = try AVAudioFile(forReading: wav)
            let format = input.processingFormat
            let chunkFrames = AVAudioFramePosition(
                max(1, Int(maxDuration * format.sampleRate))
            )
            var remaining = input.length
            while remaining > 0 {
                let frameCount = min(remaining, chunkFrames)
                let chunk = FileManager.default.temporaryDirectory
                    .appendingPathComponent("quill-handy-chunk-\(UUID().uuidString).wav")
                chunks.append(chunk)
                try writeChunk(from: input, format: format, frameCount: frameCount, to: chunk)
                remaining -= frameCount
            }
            return chunks
        } catch let error as EngineError {
            chunks.forEach { try? FileManager.default.removeItem(at: $0) }
            throw error
        } catch {
            chunks.forEach { try? FileManager.default.removeItem(at: $0) }
            throw EngineError.conversionFailed("can't split temporary WAV: \(error)")
        }
    }

    private static func writeChunk(
        from input: AVAudioFile,
        format: AVAudioFormat,
        frameCount: AVAudioFramePosition,
        to url: URL
    ) throws {
        guard let target = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: format.sampleRate,
            channels: format.channelCount,
            interleaved: true
        ) else {
            throw EngineError.conversionFailed("can't create chunk format")
        }
        guard let converter = AVAudioConverter(from: format, to: target) else {
            throw EngineError.conversionFailed("can't create chunk converter")
        }
        let output = try AVAudioFile(
            forWriting: url,
            settings: target.settings,
            commonFormat: .pcmFormatInt16,
            interleaved: true
        )
        var remaining = frameCount
        while remaining > 0 {
            let capacity = AVAudioFrameCount(min(remaining, 4096))
            guard let inputBuffer = AVAudioPCMBuffer(
                pcmFormat: format,
                frameCapacity: capacity
            ) else {
                throw EngineError.conversionFailed("can't allocate chunk buffer")
            }
            try input.read(into: inputBuffer, frameCount: capacity)
            guard inputBuffer.frameLength > 0 else { break }
            guard let outputBuffer = AVAudioPCMBuffer(
                pcmFormat: target,
                frameCapacity: inputBuffer.frameLength
            ) else {
                throw EngineError.conversionFailed("can't allocate converted chunk")
            }
            let state = InputState()
            var conversionError: NSError?
            converter.convert(to: outputBuffer, error: &conversionError) { _, status in
                guard !state.supplied else {
                    status.pointee = .noDataNow
                    return nil
                }
                state.supplied = true
                status.pointee = .haveData
                return inputBuffer
            }
            if let conversionError {
                throw EngineError.conversionFailed(conversionError.localizedDescription)
            }
            try output.write(from: outputBuffer)
            remaining -= AVAudioFramePosition(inputBuffer.frameLength)
        }
    }

    private static func makeWAV(from audio: URL) throws -> URL {
        let input: AVAudioFile
        do {
            input = try AVAudioFile(forReading: audio)
            guard input.length > 0 else {
                throw EngineError.unreadableAudio(audio, nil)
            }
        } catch let error as EngineError {
            throw error
        } catch {
            throw EngineError.unreadableAudio(audio, error)
        }

        guard let target = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: 16_000,
            channels: 1,
            interleaved: true
        ) else {
            throw EngineError.conversionFailed("can't create 16 kHz mono format")
        }
        guard let converter = AVAudioConverter(
            from: input.processingFormat,
            to: target
        ) else {
            throw EngineError.conversionFailed("unsupported source format")
        }

        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("quill-handy-\(UUID().uuidString).wav")
        let output: AVAudioFile
        do {
            output = try AVAudioFile(
                forWriting: outputURL,
                settings: target.settings,
                commonFormat: .pcmFormatInt16,
                interleaved: true
            )
        } catch {
            throw EngineError.conversionFailed("can't create temporary WAV: \(error)")
        }

        let inputCapacity: AVAudioFrameCount = 4096
        while input.framePosition < input.length {
            guard let inputBuffer = AVAudioPCMBuffer(
                pcmFormat: input.processingFormat,
                frameCapacity: inputCapacity
            ) else {
                throw EngineError.conversionFailed("can't allocate input buffer")
            }
            do {
                try input.read(into: inputBuffer)
            } catch {
                throw EngineError.conversionFailed("can't read source: \(error)")
            }
            guard inputBuffer.frameLength > 0 else { break }

            let outputCapacity = AVAudioFrameCount(
                Double(inputBuffer.frameLength) * target.sampleRate
                    / input.processingFormat.sampleRate + 1
            )
            guard let outputBuffer = AVAudioPCMBuffer(
                pcmFormat: target,
                frameCapacity: max(outputCapacity, 1)
            ) else {
                throw EngineError.conversionFailed("can't allocate output buffer")
            }

            let inputState = InputState()
            var conversionError: NSError?
            converter.convert(to: outputBuffer, error: &conversionError) { _, status in
                guard !inputState.supplied else {
                    status.pointee = .noDataNow
                    return nil
                }
                inputState.supplied = true
                status.pointee = .haveData
                return inputBuffer
            }
            if let conversionError {
                throw EngineError.conversionFailed(conversionError.localizedDescription)
            }
            do {
                if outputBuffer.frameLength > 0 {
                    try output.write(from: outputBuffer)
                }
            } catch {
                throw EngineError.conversionFailed("can't write temporary WAV: \(error)")
            }
        }
        return outputURL
    }
}
