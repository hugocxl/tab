import AppKit
import AVFoundation
import Speech

/// Audio is used only after an explicit click. Recognition never sends audio off the Mac.
/// Uses on-device `SpeechAnalyzer` / `SpeechTranscriber` when an installed locale
/// is available, falling back to on-device `SFSpeechRecognizer` when the
/// `SpeechTranscriber` asset isn't installed yet.
@MainActor
final class AgentVoice: NSObject {
    enum State: Equatable { case idle, authorizing, listening }
    private(set) var state: State = .idle { didSet { onChange?() } }
    var onChange: (() -> Void)?
    /// The words so far, as they're recognized; then `onText` with the final words.
    var onPartial: ((String) -> Void)?
    var onText: ((String) -> Void)?
    var onError: ((String) -> Void)?
    /// Dictation stops on its own at this time.
    private(set) var stopsAt: Date?
    static let limit: TimeInterval = 60
    private var generation = UUID()
    private var authorization: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private var engine: AVAudioEngine?
    private var recognition: SFSpeechRecognitionTask?
    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var analyzerStop: (() -> Void)?
    private var partial = ""

    func toggleDictation() {
        if state == .listening || state == .authorizing { stop(); return }
        stop()
        let token = UUID(); generation = token; state = .authorizing
        authorization = Task { [weak self] in
            let microphone = await AVCaptureDevice.requestAccess(for: .audio)
            guard !Task.isCancelled, let self, self.generation == token else { return }
            guard microphone else {
                self.stop(); self.onError?("Allow microphone access for Tab in System Settings → Privacy & Security → Microphone."); return
            }
            do {
                if try await self.startModernRecognition(token: token) { return }
            } catch {
                // Fall through to legacy SFSpeechRecognizer if SpeechAnalyzer setup fails.
                guard !Task.isCancelled, self.generation == token else { return }
            }
            let permission = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
            }
            guard !Task.isCancelled, self.generation == token else { return }
            guard permission == .authorized else {
                self.stop(); self.onError?("Allow speech recognition for Tab in System Settings → Privacy & Security → Speech Recognition."); return
            }
            do { try self.startLegacyRecognition(token: token) }
            catch { self.stop(); self.onError?(error.localizedDescription) }
        }
    }

    private func startModernRecognition(token: UUID) async throws -> Bool {
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: .current) else {
            return false
        }
        let installed = await SpeechTranscriber.installedLocales
        guard installed.contains(where: { $0.identifier(.bcp47) == locale.identifier(.bcp47) }) else {
            return false
        }
        guard !Task.isCancelled, generation == token else { return true }

        let engine = AVAudioEngine()
        let inputFormat = engine.inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw ModelError("No microphone is available.")
        }

        let transcriber = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
        let targetFormat = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: [transcriber], considering: inputFormat) ?? inputFormat
        guard !Task.isCancelled, generation == token else { return true }

        let converter = targetFormat == inputFormat ? nil : AVAudioConverter(from: inputFormat, to: targetFormat)
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        let analyzer = SpeechAnalyzer(modules: [transcriber])

        let resultsTask = Task { [weak self] in
            var finalized = ""
            do {
                for try await result in transcriber.results {
                    let segment = String(result.text.characters)
                    let combined: String
                    if result.isFinal {
                        finalized = Self.joinSegments(finalized, segment)
                        combined = finalized
                    } else {
                        combined = Self.joinSegments(finalized, segment)
                    }
                    await MainActor.run { [weak self] in
                        guard let self, self.generation == token else { return }
                        if combined != self.partial {
                            self.partial = combined
                            self.onPartial?(combined)
                        }
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                let message = error.localizedDescription
                await MainActor.run { [weak self] in
                    guard let self, self.generation == token else { return }
                    let hadText = !self.partial.isEmpty
                    self.stop()
                    if !hadText { self.onError?("Dictation stopped: " + message) }
                }
            }
        }

        let analyzerTask = Task {
            try? await analyzer.start(inputSequence: stream)
        }

        self.engine = engine
        self.analyzerStop = {
            continuation.finish()
            resultsTask.cancel()
            analyzerTask.cancel()
            Task { await analyzer.cancelAndFinishNow() }
        }

        try engine.inputNode.installAudioTap(onBus: 0, bufferSize: 1024, format: inputFormat) { readOnlyBuffer, _ in
            let buffer = AVAudioPCMBuffer(copying: readOnlyBuffer)
            if let converter {
                let ratio = targetFormat.sampleRate / inputFormat.sampleRate
                let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 16
                guard let converted = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return }
                var provided = false
                var error: NSError?
                converter.convert(to: converted, error: &error) { _, outStatus in
                    if provided {
                        outStatus.pointee = .noDataNow
                        return nil
                    }
                    provided = true
                    outStatus.pointee = .haveData
                    return buffer
                }
                if error == nil, converted.frameLength > 0 {
                    continuation.yield(AnalyzerInput(buffer: converted))
                }
            } else {
                continuation.yield(AnalyzerInput(buffer: buffer))
            }
        }

        engine.prepare()
        try engine.start()
        stopsAt = Date().addingTimeInterval(Self.limit)
        state = .listening
        deadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(Self.limit)) } catch { return }
            guard let self, self.generation == token else { return }
            self.stop()
        }
        return true
    }

    private static func joinSegments(_ finalized: String, _ segment: String) -> String {
        let trimmed = segment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return finalized }
        guard !finalized.isEmpty else { return trimmed }
        return finalized + " " + trimmed
    }

    private func startLegacyRecognition(token: UUID) throws {
        guard let recognizer = SFSpeechRecognizer(locale: .current), recognizer.isAvailable,
              recognizer.supportsOnDeviceRecognition else {
            throw ModelError("On-device dictation is unavailable for your current language. Enable Dictation in System Settings → Keyboard and download its language, then try again.")
        }
        let engine = AVAudioEngine()
        let format = engine.inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw ModelError("No microphone is available.") }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        self.engine = engine; self.request = request; self.recognizer = recognizer
        try engine.inputNode.installAudioTap(onBus: 0, bufferSize: 1024, format: format) { readOnlyBuffer, _ in
            request.append(AVAudioPCMBuffer(copying: readOnlyBuffer))
        }
        recognition = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let final = result?.isFinal == true
            let message = error?.localizedDescription
            Task { @MainActor [weak self] in
                guard let self, self.generation == token else { return }
                if let text, text != self.partial {
                    self.partial = text
                    self.onPartial?(text)
                }
                if final || message != nil {
                    let hadText = !self.partial.isEmpty
                    self.stop()
                    if !hadText, let message { self.onError?("Dictation stopped: " + message) }
                }
            }
        }
        engine.prepare()
        try engine.start()
        stopsAt = Date().addingTimeInterval(Self.limit)
        state = .listening
        deadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(Self.limit)) } catch { return }
            guard let self, self.generation == token else { return }
            self.stop()
        }
    }

    func stop() {
        generation = UUID()
        authorization?.cancel(); authorization = nil
        deadline?.cancel(); deadline = nil
        engine?.stop(); engine?.inputNode.removeTap(onBus: 0); engine = nil
        analyzerStop?(); analyzerStop = nil
        request?.endAudio(); request = nil
        recognition?.cancel(); recognition = nil; recognizer = nil
        let text = partial; partial = ""; stopsAt = nil; state = .idle
        if !text.isEmpty { onText?(text) }
    }
}
