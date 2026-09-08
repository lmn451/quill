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

        let output = try run(executable: executable, wav: wav)
        let text = output.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }
        return [TranscriptSegment(start: 0, end: output.duration, text: text)]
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
