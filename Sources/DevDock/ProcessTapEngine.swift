import AudioToolbox
import CoreAudio
import DevDockDSP
import Foundation

/// The system-wide EQ. A Core Audio process tap captures the audio every app sends to the
/// speakers (muting the originals), the C equalizer processes it, and a private aggregate device plays the result
/// on the real speakers. Pattern from Apple's "Capturing system audio with Core Audio taps".
///
/// Create, start and stop it on the main thread. Only the render block runs on the audio queue.
final class ProcessTapEngine {
    enum EngineError: LocalizedError {
        case noOutputDevice
        case noProcessObject
        case createTap(OSStatus)
        case unsupportedFormat
        case createAggregate(OSStatus)
        case createIOProc(OSStatus)
        case start(OSStatus)
        case dsp

        var errorDescription: String? {
            switch self {
            case .noOutputDevice: return "No output device to play through."
            case .noProcessObject: return "Couldn't identify VYNL to keep it out of its own tap."
            case .createTap(let status): return "Couldn't create the audio tap (error \(status))."
            case .unsupportedFormat: return "The audio tap uses a format the EQ doesn't handle."
            case .createAggregate(let status): return "Couldn't set up the EQ's audio device (error \(status))."
            case .createIOProc(let status): return "Couldn't attach the EQ to the audio device (error \(status))."
            case .start(let status): return "Couldn't start the EQ (error \(status))."
            case .dsp: return "Couldn't create the equalizer."
            }
        }
    }

    let outputDevice: AudioDeviceID
    private(set) var equalizer: OpaquePointer?
    private(set) var sampleRate: Double = 48_000
    /// Called on the main thread after the device's rate changed and the equalizer was redesigned.
    var onSampleRateChange: (() -> Void)?

    /// The limiter's lookahead, in frames.
    var latencyFrames: Int {
        equalizer.map { Int(dd_eq_latency_frames($0)) } ?? 0
    }

    private var tapID = AudioDevices.unknown
    private var aggregateID = AudioDevices.unknown
    private var ioProcID: AudioDeviceIOProcID?
    private var rateListener: AudioObjectPropertyListenerBlock?
    private let renderQueue = DispatchQueue(label: "com.spencermarchant.devdock.render", qos: .userInteractive)

    init(outputDevice: AudioDeviceID) {
        self.outputDevice = outputDevice
    }

    deinit {
        stop()
    }

    func start(gains: [Float]) throws {
        do {
            try build(gains: gains)
        } catch {
            stop()
            throw error
        }
    }

    func update(gains: [Float]) {
        guard let equalizer, gains.count == Int(DD_EQ_BANDS) else { return }
        gains.withUnsafeBufferPointer { buffer in
            dd_eq_set_gains(equalizer, buffer.baseAddress)
        }
    }

    /// Fades the output out over 10 ms (false) or back in (true).
    func setOutputEnabled(_ enabled: Bool) {
        guard let equalizer else { return }
        dd_eq_set_output_enabled(equalizer, enabled ? 1 : 0)
    }

    /// Stops the IO and starts it again. Once a tap's IO has run, Core Audio keeps it running
    /// (and coreaudiod busy, and idle sleep blocked) even after every app goes quiet; restarting
    /// it puts the aggregate back in tap auto-start, so it sleeps until an app plays again.
    /// Returns false if the IO couldn't be started again.
    @discardableResult
    func rearm() -> Bool {
        guard let ioProcID, aggregateID != AudioDevices.unknown else { return false }
        AudioDeviceStop(aggregateID, ioProcID)
        let status = AudioDeviceStart(aggregateID, ioProcID)
        if status != 0 {
            NSLog("VYNL: EQ re-arm failed: %d", status)
        }
        return status == 0
    }

    /// Safe to call more than once. Other apps' audio is unmuted as soon as the tap is gone.
    func stop() {
        removeRateListener()
        if let ioProcID, aggregateID != AudioDevices.unknown {
            AudioDeviceStop(aggregateID, ioProcID)
            AudioDeviceDestroyIOProcID(aggregateID, ioProcID)
        }
        ioProcID = nil
        // Let a render already in flight finish before the equalizer is freed.
        renderQueue.sync {}
        if aggregateID != AudioDevices.unknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioDevices.unknown
        }
        destroyTap()
        if let equalizer {
            dd_eq_destroy(equalizer)
            self.equalizer = nil
        }
    }

    // MARK: - Private

    private func build(gains: [Float]) throws {
        guard let outputUID = AudioDevices.uid(of: outputDevice) else { throw EngineError.noOutputDevice }
        guard let ownProcess = AudioDevices.processObject(for: getpid()) else { throw EngineError.noProcessObject }

        // 1. A private tap of every process except VYNL, muted at the source while tapped.
        //    Excluding VYNL matters: it plays the processed audio, and tapping that would feed
        //    the output back into itself.
        let (description, format) = try makeTap(excluding: ownProcess, outputUID: outputUID)
        var status: OSStatus

        // 2. A private aggregate device: the tap as its input, the real speakers as its output.
        let aggregateDescription: [String: Any] = [
            kAudioAggregateDeviceNameKey: "VYNL EQ",
            kAudioAggregateDeviceUIDKey: "com.spencermarchant.devdock.eq.\(UUID().uuidString)",
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [
                [kAudioSubDeviceUIDKey: outputUID],
            ],
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapDriftCompensationKey: true,
                    kAudioSubTapUIDKey: description.uuid.uuidString,
                ],
            ],
        ]
        var aggregate = AudioDevices.unknown
        status = AudioHardwareCreateAggregateDevice(aggregateDescription as CFDictionary, &aggregate)
        guard status == 0 else { throw EngineError.createAggregate(status) }
        aggregateID = aggregate

        // The aggregate's input buffers start with the speakers' own inputs (a headset's mic,
        // say); the tap comes after them. Never read the device's inputs.
        let firstTapBuffer = Int32(AudioDevices.inputStreamCount(of: outputDevice))
        NSLog("VYNL: EQ tap buffer index %d", firstTapBuffer)

        // 3. The equalizer, at the rate the aggregate device runs.
        let deviceRate = AudioDevices.nominalSampleRate(of: outputDevice) ?? 0
        sampleRate = AudioDevices.nominalSampleRate(of: aggregate)
            ?? AudioDevices.nominalSampleRate(of: outputDevice)
            ?? format.mSampleRate
        NSLog("VYNL: EQ tap %.0f Hz, device %.0f Hz", format.mSampleRate, deviceRate)
        guard let dsp = dd_eq_create(sampleRate) else { throw EngineError.dsp }
        equalizer = dsp
        update(gains: gains)
        addRateListener()

        // 4. The render callback. The first start asks for System Audio Recording permission.
        var procID: AudioDeviceIOProcID?
        status = AudioDeviceCreateIOProcIDWithBlock(
            &procID, aggregate, renderQueue, Self.makeRenderBlock(dsp, firstTapBuffer: firstTapBuffer)
        )
        guard status == 0, let procID else { throw EngineError.createIOProc(status) }
        ioProcID = procID

        status = AudioDeviceStart(aggregate, procID)
        guard status == 0 else { throw EngineError.start(status) }
    }

    /// Prefers a tap of just what's headed for these speakers (stream 0, in its own channel
    /// layout and rate), so sound sent to other devices is left alone. Falls back to a stereo mix
    /// of everything if that tap can't be made or its format won't do.
    private func makeTap(
        excluding ownProcess: AudioObjectID,
        outputUID: String
    ) throws -> (CATapDescription, AudioStreamBasicDescription) {
        let perDevice = CATapDescription(excludingProcesses: [ownProcess], deviceUID: outputUID, stream: 0)
        if let format = try? createTap(perDevice), Self.isUsable(format, maxChannels: 8) {
            NSLog("VYNL: EQ tap mode %@", "device stream 0")
            return (perDevice, format)
        }
        destroyTap()

        let global = CATapDescription(stereoGlobalTapButExcludeProcesses: [ownProcess])
        let format = try createTap(global)
        guard Self.isUsable(format, maxChannels: 2) else { throw EngineError.unsupportedFormat }
        NSLog("VYNL: EQ tap mode %@", "global stereo")
        return (global, format)
    }

    /// Creates the tap (stored in tapID) and returns its format.
    private func createTap(_ description: CATapDescription) throws -> AudioStreamBasicDescription {
        description.uuid = UUID()
        description.name = "VYNL EQ"
        description.isPrivate = true
        description.muteBehavior = .mutedWhenTapped
        var tap = AudioDevices.unknown
        let status = AudioHardwareCreateProcessTap(description, &tap)
        guard status == 0 else { throw EngineError.createTap(status) }
        tapID = tap
        guard let format = AudioDevices.tapFormat(of: tap) else { throw EngineError.unsupportedFormat }
        return format
    }

    private func destroyTap() {
        if tapID != AudioDevices.unknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioDevices.unknown
        }
    }

    /// 32-bit float PCM the DSP can carry every channel of.
    private static func isUsable(_ format: AudioStreamBasicDescription, maxChannels: UInt32) -> Bool {
        format.mFormatID == kAudioFormatLinearPCM
            && format.mFormatFlags & kAudioFormatFlagIsFloat != 0
            && format.mBitsPerChannel == 32
            && format.mChannelsPerFrame >= 1
            && format.mChannelsPerFrame <= maxChannels
    }

    /// The aggregate follows the speakers' rate. Redesign for a new one; the DSP switches at once.
    private func addRateListener() {
        var address = AudioDevices.propertyAddress(kAudioDevicePropertyNominalSampleRate)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.sampleRateMayHaveChanged()
        }
        if AudioObjectAddPropertyListenerBlock(aggregateID, &address, DispatchQueue.main, block) == 0 {
            rateListener = block
        }
    }

    private func removeRateListener() {
        guard let block = rateListener else { return }
        var address = AudioDevices.propertyAddress(kAudioDevicePropertyNominalSampleRate)
        if aggregateID != AudioDevices.unknown {
            AudioObjectRemovePropertyListenerBlock(aggregateID, &address, DispatchQueue.main, block)
        }
        rateListener = nil
    }

    private func sampleRateMayHaveChanged() {
        guard let equalizer, aggregateID != AudioDevices.unknown,
              let rate = AudioDevices.nominalSampleRate(of: aggregateID),
              rate != sampleRate
        else { return }
        NSLog("VYNL: EQ sample rate %.0f -> %.0f Hz", sampleRate, rate)
        sampleRate = rate
        dd_eq_set_sample_rate(equalizer, rate)
        onSampleRateChange?()
    }

    /// Built in a static, nonisolated context so the block carries no actor isolation:
    /// it runs on the real-time audio queue and only calls into C.
    private static func makeRenderBlock(_ dsp: OpaquePointer, firstTapBuffer: Int32) -> AudioDeviceIOBlock {
        return { _, inputData, _, outputData, _ in
            dd_eq_process(dsp, inputData, firstTapBuffer, outputData)
        }
    }
}
