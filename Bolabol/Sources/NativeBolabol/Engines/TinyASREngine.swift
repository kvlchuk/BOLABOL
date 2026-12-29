import AVFoundation
import CTinyASR
import Foundation
import NativeBolabolCore

// MARK: - TinyASREngine

/// Local recognition through the tinyasr C API (prebuilt Rust static library).
///
/// A pack lives in a folder as `<pack>.tzf` plus the shared runtime files
/// `silero_vad.onnx`, `tinylid.bin` and `tinypar.tpar`. When the caller does not force a
/// language, tinylid picks one from the first seconds of speech.
actor TinyASREngine: TranscriptionEngine {
    nonisolated let id: String
    nonisolated let displayName: String

    private let model: TranscriptionModelDescriptor
    private let modelFolderURL: URL
    private var state: TinyASRState?

    init(model: TranscriptionModelDescriptor, modelFolderURL: URL) {
        self.model = model
        self.modelFolderURL = modelFolderURL
        self.id = "tinyasr-\(model.id)"
        self.displayName = "tinyasr · \(model.displayName)"
    }

    // MARK: - TranscriptionEngine

    func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionResult {
        guard let audioFileURL = request.audioFileURL else {
            throw TinyASREngineError.missingAudioFile
        }

        let startedAt = Date()
        let state = try ensureLoaded()
        let samples = try await Self.loadAudio16kMono(from: audioFileURL)
        guard !samples.isEmpty else { throw TinyASREngineError.emptyAudio }

        let language = resolveLanguage(request: request, state: state, samples: samples)
        if ProcessInfo.processInfo.environment["BOLABOL_TINYASR_DEBUG"] != nil {
            FileHandle.standardError.write(Data(
                "[tinyasr] samples=\(samples.count) duration=\(String(format: "%.2f", Double(samples.count) / 16_000))s language=\(language)\n".utf8
            ))
        }
        let text = try transcribeFile(samples: samples, language: language, state: state)

        let elapsed = Date().timeIntervalSince(startedAt)
        let audioDuration = Double(samples.count) / 16_000.0
        return TranscriptionResult(
            text: text.trimmingCharacters(in: .whitespacesAndNewlines),
            diagnostics: EngineDiagnostics(
                backendName: displayName,
                tokensPerSecond: audioDuration > 0 ? audioDuration / max(elapsed, 0.001) : nil
            )
        )
    }

    // MARK: - Model loading

    private func ensureLoaded() throws -> TinyASRState {
        if let state { return state }

        // modelFolderURL already points at the pack directory
        // (…/tinyasr/en-ru-uk), same convention as the GigaAM/Canary engines.
        let packURL = modelFolderURL
        let modelFileURL = packURL.appendingPathComponent("\(model.modelName).tzf")
        let vadFileURL = packURL.appendingPathComponent("silero_vad.onnx")
        let lidFileURL = packURL.appendingPathComponent("tinylid.bin")
        let paraFileURL = packURL.appendingPathComponent("tinypar.tpar")

        guard FileManager.default.fileExists(atPath: modelFileURL.path) else {
            throw TinyASREngineError.modelFileMissing(modelFileURL.lastPathComponent)
        }

        var errorBuffer = [CChar](repeating: 0, count: 512)
        let models: OpaquePointer? = try withOptionalCStr(modelFileURL.path) { asrPath in
            let vadPath = FileManager.default.fileExists(atPath: vadFileURL.path) ? vadFileURL.path : nil
            return try withOptionalCStr(vadPath) { vadPathPointer in
                tinyasr_load_file(asrPath, vadPathPointer, &errorBuffer, 512)
            }
        }
        guard let models else {
            throw TinyASREngineError.loadFailed(String(cString: errorBuffer))
        }

        if FileManager.default.fileExists(atPath: paraFileURL.path) {
            var paraError = [CChar](repeating: 0, count: 512)
            try withOptionalCStr(paraFileURL.path) { paraPath in
                _ = tinyasr_set_para_file(models, paraPath, &paraError, 512)
            }
        }

        tinyasr_set_threads(models, 8)

        var lidModel: OpaquePointer?
        if FileManager.default.fileExists(atPath: lidFileURL.path) {
            let lidBytes = (try? Data(contentsOf: lidFileURL)) ?? Data()
            lidModel = lidBytes.withUnsafeBytes { raw in
                tinylid_load(raw.baseAddress, raw.count)
            }
            if let lidModel {
                if FileManager.default.fileExists(atPath: vadFileURL.path) {
                    let vadBytes = (try? Data(contentsOf: vadFileURL)) ?? Data()
                    vadBytes.withUnsafeBytes { raw in
                        _ = tinylid_set_vad(lidModel, raw.baseAddress, raw.count)
                    }
                }
                tinylid_set_threads(lidModel, 4)
            }
        }

        let newState = TinyASRState(models: models, lidModel: lidModel)
        state = newState
        return newState
    }

    // MARK: - Language

    private func resolveLanguage(
        request: TranscriptionRequest,
        state: TinyASRState,
        samples: [Float]
    ) -> String {
        let forced = (request.forcedLanguageCode ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if !forced.isEmpty, forced != "auto" {
            return forced
        }

        guard let lidModel = state.lidModel else {
            return model.capabilities.supportedLanguageCodes.first(where: { $0 != "auto" }) ?? "ru"
        }

        var languageBuffer = [CChar](repeating: 0, count: 16)
        var probability: Float = 0
        let candidates = model.capabilities.autoDetectCandidates
            .joined(separator: ",")
        guard !candidates.isEmpty else {
            return model.capabilities.supportedLanguageCodes.first(where: { $0 != "auto" }) ?? "ru"
        }

        let detected = samples.withUnsafeBufferPointer { buffer in
            candidates.withCString { candidatePointer in
                tinylid_detect(
                    lidModel,
                    buffer.baseAddress,
                    buffer.count,
                    candidatePointer,
                    &languageBuffer,
                    16,
                    &probability
                )
            }
        }
        guard detected == 1 else {
            return model.capabilities.supportedLanguageCodes.first(where: { $0 != "auto" }) ?? "ru"
        }
        return String(cString: languageBuffer)
    }

    // MARK: - Recognition

    private func transcribeFile(
        samples: [Float],
        language: String,
        state: TinyASRState
    ) throws -> String {
        var errorBuffer = [CChar](repeating: 0, count: 512)
        let session: OpaquePointer? = language.withCString { langPointer in
            tinyasr_file_new(state.models, langPointer, 4, &errorBuffer, 512)
        }
        guard let session else {
            throw TinyASREngineError.loadFailed(String(cString: errorBuffer))
        }
        defer { tinyasr_file_free(session) }

        // Feed in ~10 s blocks so the decoder's sliding window stays bounded.
        let chunkSize = 16_000 * 10
        var offset = 0
        while offset < samples.count {
            let end = min(offset + chunkSize, samples.count)
            samples[offset..<end].withUnsafeBufferPointer { buffer in
                tinyasr_file_push(session, buffer.baseAddress, buffer.count)
            }
            offset = end
        }
        tinyasr_file_finish(session)

        var pieces: [String] = []
        while let jsonPointer = tinyasr_file_next(session) {
            let json = String(cString: jsonPointer)
            guard let data = json.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
            else { continue }
            for piece in object {
                if let text = piece["text"] as? String, !text.isEmpty {
                    pieces.append(text)
                }
            }
        }
        return pieces.joined(separator: " ")
    }

    // MARK: - Audio

    /// Decodes any AVFoundation-supported file into 16 kHz mono float PCM.
    ///
    /// AVFoundation quirks handled here — each one either truncated the audio
    /// or made the recognizer hear noise instead of speech:
    ///  - buffers are created in `processingFormat`, the decoded PCM layout:
    ///    handing the converter a raw `fileFormat` buffer yields garbage for
    ///    compressed files (and traps on non-PCM ones such as AAC in .m4a);
    ///  - `read(into:)` can return fewer frames than the buffer holds, so the
    ///    source is consumed in a loop instead of a single call;
    ///  - one `AVAudioConverter` only emits output for its first
    ///    `convert(to:error:withInputFromBlock:)` call, so every block gets a
    ///    fresh converter.
    private static func loadAudio16kMono(from url: URL) async throws -> [Float] {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[Float], Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let file = try AVAudioFile(forReading: url)
                    let sourceFormat = file.processingFormat
                    guard let targetFormat = AVAudioFormat(
                        commonFormat: .pcmFormatFloat32,
                        sampleRate: 16_000,
                        channels: 1,
                        interleaved: false
                    ) else {
                        throw TinyASREngineError.conversionFailed
                    }

                    let sourceRate = max(sourceFormat.sampleRate, 1)
                    let blockFrames = AVAudioFrameCount(max(4_096, sourceRate))
                    let outputBlockFrames = AVAudioFrameCount(
                        Double(blockFrames) * targetFormat.sampleRate / sourceRate
                    ) + 64
                    var samples: [Float] = []
                    samples.reserveCapacity(
                        Int(Double(file.length) * targetFormat.sampleRate / sourceRate) + 4_096
                    )

                    while file.framePosition < AVAudioFramePosition(file.length) {
                        guard let converter = AVAudioConverter(from: sourceFormat, to: targetFormat),
                              let inputBuffer = AVAudioPCMBuffer(
                                pcmFormat: sourceFormat,
                                frameCapacity: blockFrames
                              ), let outputBuffer = AVAudioPCMBuffer(
                                pcmFormat: targetFormat,
                                frameCapacity: outputBlockFrames
                              ) else {
                            throw TinyASREngineError.conversionFailed
                        }

                        do {
                            try file.read(into: inputBuffer)
                        } catch {
                            // End of file: keep whatever was decoded already.
                            break
                        }
                        if inputBuffer.frameLength == 0 { break }

                        var conversionError: NSError?
                        var inputProvided = false
                        converter.convert(to: outputBuffer, error: &conversionError) { _, status in
                            if inputProvided {
                                status.pointee = .endOfStream
                                return nil
                            }
                            inputProvided = true
                            status.pointee = .haveData
                            return inputBuffer
                        }
                        if let conversionError { throw conversionError }

                        if let channel = outputBuffer.floatChannelData?[0], outputBuffer.frameLength > 0 {
                            samples.append(contentsOf: UnsafeBufferPointer(
                                start: channel,
                                count: Int(outputBuffer.frameLength)
                            ))
                        }
                    }

                    guard !samples.isEmpty else { throw TinyASREngineError.emptyAudio }
                    continuation.resume(returning: samples)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}

// MARK: - Supporting types

/// Keeps the C handles alive; the loaded bytes are copied by the library.
private final class TinyASRState: @unchecked Sendable {
    let models: OpaquePointer
    let lidModel: OpaquePointer?

    init(models: OpaquePointer, lidModel: OpaquePointer?) {
        self.models = models
        self.lidModel = lidModel
    }

    deinit {
        if let lidModel { tinylid_free(lidModel) }
        tinyasr_free(models)
    }
}

enum TinyASREngineError: LocalizedError {
    case missingAudioFile
    case emptyAudio
    case modelFileMissing(String)
    case loadFailed(String)
    case conversionFailed

    var errorDescription: String? {
        switch self {
        case .missingAudioFile: return "Нет аудио для tinyasr."
        case .emptyAudio: return "Запись пустая."
        case .modelFileMissing(let name): return "Модель tinyasr не найдена: \(name)."
        case .loadFailed(let message): return "tinyasr: \(message)"
        case .conversionFailed: return "Не удалось декодировать аудио."
        }
    }
}

/// Runs `body` with a NUL-terminated C string for `string`, or `nil`.
private func withOptionalCStr<T>(
    _ string: String?,
    _ body: (UnsafePointer<CChar>?) throws -> T
) rethrows -> T {
    if let string {
        return try string.withCString(body)
    }
    return try body(nil)
}
