import AppKit
import AVFoundation
import Foundation
import Speech

/// What a transcription session reports back.
enum TranscriptionEvent {
    case preparing(String)
    case listening
    /// A finished line.
    case final(String)
    /// The line being heard right now; it may still change.
    case partial(String)
    /// Nothing audible arrived for a while: most likely no System Audio Recording permission.
    case noAudio
    case failed(String)
}

/// For songs LRCLIB doesn't have: writes down what it hears, on this Mac, as live captions in
/// the lyrics column. Uses macOS 26's SpeechAnalyzer fed by an unmuted system audio tap.
/// Sung words over a beat are hard to recognize, so the column warns to expect mistakes.
/// Runs only while asked to (the lyrics column is visible and the song isn't on LRCLIB);
/// lines are kept per song for this run, so reopening the player shows them again.
@MainActor
final class LyricsTranscriber: ObservableObject {
    enum State: Equatable {
        case idle
        case preparing(String)
        case listening
        /// The music is paused: not listening, but this song's lines so far stay on screen.
        case paused
        case unavailable(String)
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var lines: [String] = []
    @Published private(set) var partial = ""
    @Published private(set) var hearsAudio = true

    private static let keptSongs = 20
    /// Lines kept per song; the oldest go first.
    private static let maxLines = 200

    private var songID: String?
    /// The song whose lines show while paused.
    private var pausedSongID: String?
    /// A TranscriptionSession on macOS 26 and later.
    private var session: AnyObject?
    private var saved: [String: [String]] = [:]
    private var savedOrder: [String] = []

    func start(songID: String) {
        if self.songID == songID, session != nil {
            return
        }
        stop()
        self.songID = songID
        lines = saved[songID] ?? []
        partial = ""
        hearsAudio = true
        guard #available(macOS 26.0, *) else {
            state = .unavailable("Writing down lyrics needs macOS 26 or later.")
            return
        }
        state = .preparing("Getting ready to listen…")
        let session = TranscriptionSession { [weak self] event in
            self?.handle(event, for: songID)
        }
        self.session = session
        session.start()
    }

    /// Stops listening while the music is paused but keeps this song's lines on screen.
    /// Starting again (resume) carries on from them.
    func pause(songID: String) {
        guard #available(macOS 26.0, *) else {
            stop()
            return
        }
        if state == .paused, pausedSongID == songID { return }
        stop()
        pausedSongID = songID
        lines = saved[songID] ?? []
        state = .paused
    }

    func stop() {
        if let songID {
            remember(lines, for: songID)
        }
        pausedSongID = nil
        if #available(macOS 26.0, *), let session = session as? TranscriptionSession {
            session.stop()
        }
        session = nil
        songID = nil
        partial = ""
        if state != .idle {
            state = .idle
        }
    }

    // MARK: - Private

    private func handle(_ event: TranscriptionEvent, for id: String) {
        guard id == songID else { return }
        switch event {
        case .preparing(let message):
            state = .preparing(message)
        case .listening:
            state = .listening
        case .partial(let text):
            // Words arriving means sound is too, whatever the silence check thought.
            hearsAudio = true
            partial = text
        case .final(let text):
            hearsAudio = true
            if !text.isEmpty {
                lines.append(text)
                if lines.count > Self.maxLines {
                    lines.removeFirst(lines.count - Self.maxLines)
                }
                remember(lines, for: id)
            }
            partial = ""
        case .noAudio:
            hearsAudio = false
        case .failed(let message):
            if #available(macOS 26.0, *), let session = session as? TranscriptionSession {
                session.stop()
            }
            session = nil
            partial = ""
            state = .unavailable(message)
        }
    }

    private func remember(_ lines: [String], for id: String) {
        guard !lines.isEmpty else { return }
        if saved[id] == nil {
            savedOrder.append(id)
            if savedOrder.count > Self.keptSongs {
                saved[savedOrder.removeFirst()] = nil
            }
        }
        saved[id] = lines.count > Self.maxLines ? Array(lines.suffix(Self.maxLines)) : lines
    }
}

/// One listening session: speech model assets, the analyzer, the audio tap and the pump that
/// feeds one into the other. Stop it to tear everything down; it reports nothing afterwards.
@available(macOS 26.0, *)
@MainActor
final class TranscriptionSession {
    private let onEvent: (TranscriptionEvent) -> Void
    private var capture: SystemAudioCapture?
    private var pump: AudioPump?
    private var analyzer: SpeechAnalyzer?
    private var inputBuilder: AsyncStream<AnalyzerInput>.Continuation?
    private var runTask: Task<Void, Never>?
    private var resultsTask: Task<Void, Never>?
    private var isStopped = false
    /// The speech model's audio format, kept for rebuilding the capture.
    private var format: AVAudioFormat?
    /// A pending capture rebuild, so a burst of device changes rebuilds once.
    private var restartWork: DispatchWorkItem?
    private var lastStallRestart: Date?
    private var wakeObserver: NSObjectProtocol?

    /// Wait this long after a device change before rebuilding the capture.
    private static let restartDelay: TimeInterval = 0.5
    /// A stalled capture is rebuilt at most this often.
    private static let stallRestartInterval: TimeInterval = 10

    init(onEvent: @escaping (TranscriptionEvent) -> Void) {
        self.onEvent = onEvent
    }

    func start() {
        runTask = Task { [weak self] in
            await self?.run()
        }
    }

    func stop() {
        guard !isStopped else { return }
        isStopped = true
        restartWork?.cancel()
        restartWork = nil
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
        wakeObserver = nil
        runTask?.cancel()
        resultsTask?.cancel()
        pump?.stop()
        pump = nil
        capture?.stop()
        capture = nil
        inputBuilder?.finish()
        inputBuilder = nil
        if let analyzer {
            Task {
                try? await analyzer.finalizeAndFinishThroughEndOfInput()
            }
        }
        analyzer = nil
    }

    // MARK: - Private

    private func run() async {
        do {
            await Self.requestSpeechPermissionIfNeeded()
            guard !isStopped else { return }
            let locale = await Self.transcriptionLocale()
            guard !isStopped else { return }
            guard let locale else {
                emit(.failed("Writing down lyrics doesn't support this Mac's language yet."))
                return
            }
            let transcriber = SpeechTranscriber(
                locale: locale,
                transcriptionOptions: [],
                reportingOptions: [.volatileResults],
                attributeOptions: []
            )
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                emit(.preparing("Downloading the speech model (one time)…"))
                try await request.downloadAndInstall()
            }
            guard !isStopped else { return }
            let bestFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])
            guard !isStopped else { return }
            guard let format = bestFormat else {
                emit(.failed("The speech model isn't ready yet. Try again in a minute."))
                return
            }
            self.format = format

            let (sequence, builder) = AsyncStream.makeStream(of: AnalyzerInput.self)
            let analyzer = SpeechAnalyzer(modules: [transcriber])
            self.analyzer = analyzer
            inputBuilder = builder
            try await analyzer.start(inputSequence: sequence)
            guard !isStopped else {
                // stop() ran while the analyzer was starting: make sure it's finished.
                builder.finish()
                try? await analyzer.finalizeAndFinishThroughEndOfInput()
                return
            }

            resultsTask = Task { [weak self] in
                do {
                    for try await result in transcriber.results {
                        let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                        self?.emit(result.isFinal ? .final(text) : .partial(text))
                    }
                } catch {
                    if !Task.isCancelled {
                        self?.emit(.failed(error.localizedDescription))
                    }
                }
            }

            try startCapture(format: format, input: builder)
            // Sleep can leave the capture's devices stale: rebuild it on wake.
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.scheduleRestart()
                }
            }
            emit(.listening)
        } catch {
            emit(.failed(error.localizedDescription))
        }
    }

    /// The system audio tap and the pump feeding the analyzer. The capture asks for a rebuild
    /// when the output device changes or dies or its sample rate changes; the pump does when
    /// the audio stops arriving.
    private func startCapture(format: AVAudioFormat, input: AsyncStream<AnalyzerInput>.Continuation) throws {
        let capture = SystemAudioCapture()
        capture.onNeedsRestart = { [weak self] in
            self?.scheduleRestart()
        }
        try capture.start()
        self.capture = capture
        let pump = try AudioPump(
            capture: capture,
            outputFormat: format,
            input: input,
            onSilence: { [weak self] in
                Task { @MainActor in
                    self?.emit(.noAudio)
                }
            },
            onStall: { [weak self] in
                Task { @MainActor in
                    self?.captureStalled()
                }
            }
        )
        pump.start()
        self.pump = pump
    }

    /// Rebuilds the capture and pump half a second after the last request. Lines stay; the
    /// analyzer keeps running.
    private func scheduleRestart() {
        guard !isStopped, capture != nil else { return }
        restartWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.restartCapture()
            }
        }
        restartWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.restartDelay, execute: work)
    }

    private func restartCapture() {
        restartWork = nil
        guard !isStopped, capture != nil, let format, let inputBuilder else { return }
        NSLog("VYNL: rebuilding the transcription capture")
        pump?.stop()
        pump = nil
        capture?.stop()
        capture = nil
        do {
            try startCapture(format: format, input: inputBuilder)
        } catch {
            emit(.failed(error.localizedDescription))
        }
    }

    /// The capture heard audio, then nothing at all for a while: its device likely went away.
    private func captureStalled() {
        guard !isStopped else { return }
        let now = Date()
        if let lastStallRestart, now.timeIntervalSince(lastStallRestart) < Self.stallRestartInterval {
            return
        }
        lastStallRestart = now
        scheduleRestart()
    }

    private func emit(_ event: TranscriptionEvent) {
        guard !isStopped else { return }
        onEvent(event)
    }

    /// The Mac's language if the speech model supports it, else US English.
    private static func transcriptionLocale() async -> Locale? {
        let supported = await SpeechTranscriber.supportedLocales
        let current = Locale.current
        return supported.first { $0.identifier(.bcp47) == current.identifier(.bcp47) }
            ?? supported.first { $0.language.languageCode == current.language.languageCode }
            ?? supported.first { $0.identifier(.bcp47) == "en-US" }
    }

    /// Asks once, the first time. Transcription carries on whatever the answer; if macOS needs
    /// the permission, the analyzer reports the error.
    private static func requestSpeechPermissionIfNeeded() async {
        guard SFSpeechRecognizer.authorizationStatus() == .notDetermined else { return }
        _ = await withCheckedContinuation { (continuation: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
    }
}

/// Every 100 ms, drains the capture ring, converts the audio to the speech model's format and
/// hands it to the analyzer. Runs on its own queue.
@available(macOS 26.0, *)
final class AudioPump: @unchecked Sendable {
    enum PumpError: LocalizedError {
        case format

        var errorDescription: String? {
            "Couldn't convert the Mac's audio for the speech model."
        }
    }

    /// 8 s without sound while listening most likely means no permission.
    private static let silenceTicks = 80
    /// 3 s of no samples at all after hearing audio means the capture stalled.
    private static let stallTicks = 30

    private let capture: SystemAudioCapture
    private let input: AsyncStream<AnalyzerInput>.Continuation
    private let inputFormat: AVAudioFormat
    private let outputFormat: AVAudioFormat
    private let converter: AVAudioConverter
    private let onSilence: @Sendable () -> Void
    private let onStall: @Sendable () -> Void
    private let queue = DispatchQueue(label: "com.spencermarchant.vynl.transcribe", qos: .userInitiated)
    private var timer: DispatchSourceTimer?
    private var ticks = 0
    private var reportedSilence = false
    private var emptyTicks = 0

    init(
        capture: SystemAudioCapture,
        outputFormat: AVAudioFormat,
        input: AsyncStream<AnalyzerInput>.Continuation,
        onSilence: @escaping @Sendable () -> Void,
        onStall: @escaping @Sendable () -> Void
    ) throws {
        guard let inputFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: capture.sampleRate,
            channels: 1,
            interleaved: false
        ), let converter = AVAudioConverter(from: inputFormat, to: outputFormat)
        else { throw PumpError.format }
        self.capture = capture
        self.input = input
        self.inputFormat = inputFormat
        self.outputFormat = outputFormat
        self.converter = converter
        self.onSilence = onSilence
        self.onStall = onStall
    }

    func start() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100), leeway: .milliseconds(20))
        timer.setEventHandler { [weak self] in
            self?.tick()
        }
        queue.sync {
            self.timer = timer
        }
        timer.resume()
    }

    /// Returns once no tick is running, so the capture can be stopped right after.
    func stop() {
        queue.sync {
            timer?.cancel()
            timer = nil
        }
    }

    private func tick() {
        ticks += 1
        if !reportedSilence, ticks >= Self.silenceTicks, !capture.hasHeardAudio {
            reportedSilence = true
            onSilence()
        }
        let samples = capture.read(maxCount: Int(capture.sampleRate))
        if samples.isEmpty, capture.hasHeardAudio {
            emptyTicks += 1
            if emptyTicks >= Self.stallTicks {
                emptyTicks = 0
                onStall()
            }
        } else {
            emptyTicks = 0
        }
        guard !samples.isEmpty,
              let buffer = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0]
        else { return }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { source in
            if let base = source.baseAddress {
                channel.update(from: base, count: samples.count)
            }
        }
        if let converted = convert(buffer) {
            input.yield(AnalyzerInput(buffer: converted))
        }
    }

    /// Streams through one converter, so resampling carries over between chunks.
    private func convert(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let ratio = outputFormat.sampleRate / inputFormat.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return nil }
        let feed = OneBuffer(buffer)
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if let next = feed.take() {
                inputStatus.pointee = .haveData
                return next
            }
            inputStatus.pointee = .noDataNow
            return nil
        }
        guard status != .error, error == nil, output.frameLength > 0 else { return nil }
        return output
    }
}

/// Hands a buffer to AVAudioConverter exactly once.
private final class OneBuffer: @unchecked Sendable {
    private var buffer: AVAudioPCMBuffer?

    init(_ buffer: AVAudioPCMBuffer) {
        self.buffer = buffer
    }

    func take() -> AVAudioPCMBuffer? {
        defer { buffer = nil }
        return buffer
    }
}
