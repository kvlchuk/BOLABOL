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
        let candidates = model.capabilities.supportedLanguageCodes
            .filter { $0 != "auto" }
            .joined(separator: ",")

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
    private static func loadAudio16kMono(from url: URL) async throws -> [Float] {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[Float], Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let file = try AVAudioFile(forReading: url)
                    guard let targetFormat = AVAudioFormat(
                        commonFormat: .pcmFormatFloat32,
                        sampleRate: 16_000,
                        channels: 1,
                        interleaved: false
                    ), let converter = AVAudioConverter(from: file.fileFormat, to: targetFormat) else {
                        throw TinyASREngineError.conversionFailed
                    }

                    let inputFrameCount = AVAudioFrameCount(file.length)
                    let outputCapacity = AVAudioFrameCount(
                        Double(file.length) * targetFormat.sampleRate / file.fileFormat.sampleRate
                    ) + 1024
                    guard let buffer = AVAudioPCMBuffer(
                        pcmFormat: targetFormat,
                        frameCapacity: max(outputCapacity, 1024)
                    ) else {
                        throw TinyASREngineError.conversionFailed
                    }

                    var inputDone = false
                    var conversionError: NSError?
                    converter.convert(to: buffer, error: &conversionError) { _, status in
                        if inputDone {
                            status.pointee = .endOfStream
                            return nil
                        }
                        inputDone = true
                        status.pointee = .haveData
                        guard let inputBuffer = AVAudioPCMBuffer(
                            pcmFormat: file.fileFormat,
                            frameCapacity: max(inputFrameCount, 1)
                        ) else {
                            status.pointee = .endOfStream
                            return nil
                        }
                        do {
                            try file.read(into: inputBuffer)
                            return inputBuffer
                        } catch {
                            status.pointee = .endOfStream
                            return nil
                        }
                    }
                    if let conversionError { throw conversionError }

                    guard let channels = buffer.floatChannelData else {
                        throw TinyASREngineError.conversionFailed
                    }
                    continuation.resume(returning: Array(UnsafeBufferPointer(
                        start: channels[0],
                        count: Int(buffer.frameLength)
                    )))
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
