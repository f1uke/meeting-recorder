import AppKit
import AVFoundation
import Combine

/// Orchestrates one dictation utterance. On the live route (PoopeyASR) the
/// mic streams into the sidecar and each new piece of text is typed into the
/// frontmost app while the user speaks. On the clip route (Gemini, or the
/// local fallback) the clip is transcribed after the user stops and pasted.
/// The m4a is recorded on both routes: it is the fallback's input when the
/// sidecar dies mid-utterance. A small state machine drives the HUD. Owns a
/// dedicated `MicRecorder` + `RMSRingBuffer`, independent of meeting recording.
@MainActor
final class DictationController: ObservableObject {
    enum DictationState: Equatable {
        case idle
        case listening
        case transcribing
        case injected(String)
        case failed(String)
        case cancelled
    }

    @Published private(set) var state: DictationState = .idle

    /// Live mic levels for the HUD waveform. Owned here so it survives a
    /// recorder restart, mirroring how `RecordingSession` owns its ring.
    let levels = RMSRingBuffer(capacity: 96)

    /// Injected so the controller can refuse to start while a meeting is
    /// being recorded (both drive an `AVAudioEngine` input tap and would
    /// contend for the input device).
    var recordingIsActive: () -> Bool = { false }

    private var recorder: MicRecorder?
    private var tempURL: URL?
    private var silence = SilenceDetector()
    private var silenceTimer: Timer?
    private var sampleClock: TimeInterval = 0

    /// Created on the first live dictation; keeps the Python process warm between utterances.
    private var sidecar: PoopeySidecar?
    /// The utterance on the live route, nil on the clip route and after Esc.
    private var live: LiveUtterance?
    /// The engine for the clip route, chosen when listening starts.
    private var clipProvider: TranscriptionProvider?

    private struct LiveUtterance {
        let token = UUID()
        let sidecar: PoopeySidecar
        var id: PoopeySidecar.UtteranceID = 0
        var spacer = LiveTextSpacer()
        var typed = ""
        /// The end frame was sent; the sidecar's `final` (or death) finishes the utterance.
        var ended = false
        var died = false
    }

    var isBusy: Bool { state != .idle }

    /// Called on the double-tap trigger. Starts listening when idle (or
    /// after a terminal state), stops + transcribes while listening, and
    /// ignores taps mid-transcribe.
    func toggle() {
        switch state {
        case .idle, .injected, .failed, .cancelled:
            startListening()
        case .listening:
            stopAndTranscribe()
        case .transcribing:
            break
        }
    }

    func startListening() {
        guard isTerminal(state) || state == .idle else { return }
        guard !recordingIsActive() else {
            state = .failed("Can't dictate while recording a meeting")
            autoReset(after: 2.0)
            return
        }
        levels.reset()
        silence = SilenceDetector()
        sampleClock = 0

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("dictation-\(UUID().uuidString).m4a")
        tempURL = url

        let rec = MicRecorder()
        let buffer = levels
        let deviceUID = AppPreferences.shared.micDeviceUID
        let pcmSink = beginRoute()
        state = .listening

        // AVAudioEngine.start blocks the calling thread for hundreds of ms,
        // so start off the main actor (see MicRecorder / capture-start note).
        Task.detached(priority: .userInitiated) {
            do {
                try rec.start(url: url, deviceUID: deviceUID, rmsBuffer: buffer, pcmSink: pcmSink)
            } catch {
                // `error` isn't Sendable, so hand the MainActor a String.
                let message = error.localizedDescription
                await MainActor.run { self.failStart(message) }
            }
        }
        recorder = rec
        startSilenceTimer()
    }

    func stopAndTranscribe() {
        guard state == .listening else { return }
        silenceTimer?.invalidate(); silenceTimer = nil

        let rec = recorder
        recorder = nil
        state = .transcribing

        guard let url = tempURL else { state = .idle; return }
        let liveToken = live?.token
        let provider = clipProvider ?? DictationProviderFactory.fallbackProvider()

        Task {
            // Finalize the recording BEFORE reading it. MicRecorder.stop()
            // releases the AVAudioFile, which flushes the AAC encoder and
            // writes the m4a moov atom; only then is the file decodable.
            // On the live route this also guarantees every PCM buffer was
            // handed to the sidecar before the end frame.
            await Self.finalizeRecording(rec)
            guard let liveToken else {
                await transcribeClip(url: url, provider: provider, alreadyTyped: "")
                return
            }
            guard var utterance = live, utterance.token == liveToken else { return }  // Esc meanwhile
            if utterance.died {
                await transcribeClip(url: url, provider: DictationProviderFactory.fallbackProvider(),
                                     alreadyTyped: utterance.typed)
                return
            }
            utterance.ended = true
            live = utterance
            utterance.sidecar.endUtterance(utterance.id)
        }
    }

    // MARK: - Live route

    /// Picks the route for this utterance. On the live route it opens a sidecar
    /// utterance and returns the tap sink that streams 16 kHz mono into it.
    private func beginRoute() -> (@Sendable (AVAudioPCMBuffer) -> Void)? {
        live = nil
        clipProvider = nil
        let prefs = AppPreferences.shared
        let launch = PoopeyInstall.standard.launch()
        let route = DictationProviderFactory.route(config: DictationProviderConfig(
            engine: prefs.dictationEngine,
            geminiKey: prefs.geminiAPIKey,
            geminiModel: prefs.geminiModel.rawValue,
            glossary: prefs.transcriptionGlossary,
            poopeyInstalled: launch != nil
        ))
        guard case .live = route, let launch else {
            if case .clip(let provider) = route { clipProvider = provider }
            return nil
        }

        let sidecar = self.sidecar ?? PoopeySidecar(launch: launch)
        self.sidecar = sidecar
        var utterance = LiveUtterance(sidecar: sidecar)
        let token = utterance.token
        utterance.id = sidecar.beginUtterance(.init(
            onEvent: { [weak self] event in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.liveEvent(event, token: token) } }
            },
            onDeath: { [weak self] in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.liveDied(token: token) } }
            }
        ))
        live = utterance

        let id = utterance.id
        let resampler = MonoResampler()
        return { buffer in sidecar.feed(resampler.resample(buffer), to: id) }
    }

    private func liveEvent(_ event: PoopeyEvent, token: UUID) {
        guard var utterance = live, utterance.token == token else { return }
        switch event {
        case .ready:
            return
        case .delta(let delta):
            let text = utterance.spacer.push(delta)
            utterance.typed += text
            live = utterance
            TextInjector.type(text)
        case .final(let delta, _):
            let text = utterance.spacer.push(delta)
            utterance.typed += text
            live = nil
            TextInjector.type(text)
            cleanupTemp()
            finish(with: utterance.typed)
        }
    }

    /// The sidecar exited with this utterance open. It has already been relaunched for
    /// the next dictation; this one is transcribed from the m4a by the fallback engine,
    /// now if the user already stopped, otherwise when they stop.
    private func liveDied(token: UUID) {
        guard var utterance = live, utterance.token == token else { return }
        NSLog("[Meeting/Dictation] PoopeyASR sidecar died mid-utterance (%d chars typed)", utterance.typed.count)
        utterance.died = true
        live = utterance
        guard utterance.ended, let url = tempURL else { return }
        Task {
            await transcribeClip(url: url, provider: DictationProviderFactory.fallbackProvider(),
                                 alreadyTyped: utterance.typed)
        }
    }

    // MARK: - Clip route

    /// Transcribes the finalized m4a. Text goes in by paste, unless the live route already
    /// typed part of this utterance: then pasting would duplicate it, so the full text goes
    /// to the clipboard and the HUD says so.
    private func transcribeClip(url: URL, provider: TranscriptionProvider, alreadyTyped: String) async {
        live = nil
        let language = AppPreferences.shared.dictationLanguage.whisperCode
        do {
            let result = try await provider.transcribe(
                audioURL: url,
                options: TranscriptionOptions(
                    language: language,
                    withDiarization: false,
                    knownSpeaker: .me,
                    source: .mic,
                    normalizeLoudness: true
                ),
                progress: nil
            )
            await provider.unloadModels()
            cleanupTemp()
            let text = TextInjector.joinSegments(result.segments)
            guard state == .transcribing else { return }  // Esc while transcribing
            if text.isEmpty || alreadyTyped.isEmpty {
                if !text.isEmpty {
                    NSLog("[Meeting/Dictation] injecting %d chars", text.count)
                    TextInjector.inject(text)
                }
                finish(with: text)
            } else {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                state = .failed("PoopeyASR stopped. Full text copied, paste to replace")
                autoReset(after: 4.0)
            }
        } catch {
            cleanupTemp()
            let message = Self.humanMessage(for: error)
            NSLog("[Meeting/Dictation] transcribe failed: %@", message)
            state = .failed(message)
            autoReset(after: 3.0)
        }
    }

    private func finish(with text: String) {
        if text.isEmpty {
            NSLog("[Meeting/Dictation] no text")
            state = .failed("Didn't catch that")
            autoReset(after: 1.8)
        } else {
            state = .injected(text)
            autoReset(after: 1.2)
        }
    }

    /// Stop + finalize the recorder off the main actor and await completion.
    /// `MicRecorder` is `Sendable`, so it is safe to hand to a detached task.
    private static func finalizeRecording(_ rec: MicRecorder?) async {
        await Task.detached(priority: .userInitiated) { rec?.stop() }.value
    }

    /// Concise, human-readable HUD copy for a transcribe failure. Strips the
    /// meeting-oriented "Provider ... ผิดพลาด:" wrapper so the HUD shows just
    /// the underlying cause (e.g. a network error) instead of a truncated,
    /// diarization-flavoured prefix.
    nonisolated static func humanMessage(for error: Error) -> String {
        switch error {
        case TranscriptionError.providerFailed(_, let underlying):
            return underlying.localizedDescription
        case TranscriptionError.modelLoadFailed(let message):
            return message
        default:
            return error.localizedDescription
        }
    }

    /// Esc. Stops listening and typing; text already typed stays in the field.
    func cancel() {
        // Only meaningful while capturing or transcribing.
        guard state == .listening || state == .transcribing else { return }
        silenceTimer?.invalidate(); silenceTimer = nil
        let rec = recorder
        recorder = nil
        if let utterance = live {
            // End the sidecar's stream only after the last tap buffer was fed, so no
            // frame of this utterance can reach the next one. Its events are ignored.
            live = nil
            Task {
                await Self.finalizeRecording(rec)
                utterance.sidecar.endUtterance(utterance.id)
            }
        } else {
            Task.detached(priority: .userInitiated) { rec?.stop() }
        }
        cleanupTemp()
        state = .cancelled
        autoReset(after: 0.8)
    }

    /// App quit: stop the Python process with the app.
    func shutdown() {
        sidecar?.shutdown()
    }

    // MARK: - Silence auto-stop

    private func startSilenceTimer() {
        silenceTimer?.invalidate()
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tickSilence() }
        }
        RunLoop.main.add(timer, forMode: .common)
        silenceTimer = timer
    }

    private func tickSilence() {
        guard state == .listening else { return }
        sampleClock += 0.1
        let level = levels.snapshot(last: 1).first ?? 0
        if silence.sample(level: level, at: sampleClock) {
            stopAndTranscribe()
        }
    }

    // MARK: - Helpers

    private func failStart(_ message: String) {
        silenceTimer?.invalidate(); silenceTimer = nil
        recorder = nil
        if let utterance = live {
            // Close the sidecar utterance, or every later one would queue behind it.
            live = nil
            utterance.sidecar.endUtterance(utterance.id)
        }
        cleanupTemp()
        state = .failed(message)
        autoReset(after: 3.0)
    }

    private func cleanupTemp() {
        if let url = tempURL { try? FileManager.default.removeItem(at: url) }
        tempURL = nil
    }

    private func isTerminal(_ s: DictationState) -> Bool {
        switch s {
        case .injected, .failed, .cancelled: return true
        default: return false
        }
    }

    private func autoReset(after seconds: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self else { return }
            if self.isTerminal(self.state) { self.state = .idle }
        }
    }
}
