import AudioToolbox
import CoreAudio
import DevDockDSP
import Foundation

/// Listens to everything the Mac plays (except VYNL) without changing what you hear, for live
/// transcription and the Default visualizer. A private, unmuted Core Audio process tap feeds the
/// C capture ring; `read` drains it. Separate from the EQ's tap, which mutes the originals and
/// replays them.
///
/// Every SystemAudioCapture that's started at the same time shares one tap (a `CaptureCore`), so
/// transcription and the visualizer cost one tap between them. Only one of them may `read`; the
/// others use `copyRecent`.
///
/// Start and stop it on the main thread and read it from one other queue. Only the IO block
/// runs on the audio queue. Needs the same System Audio Recording permission as the EQ.
/// The tap is tied to the output device it started with, so `onNeedsRestart` fires (on the main
/// thread) when that stops being right: the default output changes, the device dies or the
/// sample rate changes. The owner rebuilds it with stop() and a fresh start(), which moves it to
/// a new shared tap.
final class SystemAudioCapture: @unchecked Sendable {
    enum CaptureError: LocalizedError {
        case noOutputDevice
        case noProcessObject
        case createTap(OSStatus)
        case unsupportedFormat
        case createAggregate(OSStatus)
        case createIOProc(OSStatus)
        case start(OSStatus)
        case buffer

        var errorDescription: String? {
            switch self {
            case .noOutputDevice: return "No output device to listen to."
            case .noProcessObject: return "Couldn't identify VYNL to keep it out of what it hears."
            case .createTap(let status): return "Couldn't start listening (tap error \(status))."
            case .unsupportedFormat: return "The Mac's audio uses a format VYNL can't listen to."
            case .createAggregate(let status): return "Couldn't start listening (device error \(status))."
            case .createIOProc(let status): return "Couldn't start listening (IO error \(status))."
            case .start(let status): return "Couldn't start listening (error \(status))."
            case .buffer: return "Couldn't set up the listening buffer."
            }
        }
    }

    /// Set before start(). Called on the main thread; may fire more than once for one change.
    var onNeedsRestart: (@MainActor () -> Void)?

    var sampleRate: Double { core?.sampleRate ?? 48_000 }

    private var core: CaptureCore?
    /// Whether this client drains the ring with read(). At most one started client may.
    private let reads: Bool

    init(reads: Bool = true) {
        self.reads = reads
    }

    deinit {
        stop()
    }

    /// Joins the shared tap, building it if there isn't a current one.
    func start() throws {
        stop()
        let core: CaptureCore
        if let current = CaptureCore.current, !current.isStale {
            core = current
            if reads {
                core.resetReader()
            }
        } else {
            core = CaptureCore()
            try core.start()
            CaptureCore.current = core
        }
        core.clients.append(Weak(self))
        self.core = core
    }

    /// Safe to call more than once. The shared tap goes away with its last client.
    func stop() {
        guard let core else { return }
        self.core = nil
        core.clients.removeAll { $0.value == nil || $0.value === self }
        if core.clients.isEmpty {
            core.stop()
            if CaptureCore.current === core {
                CaptureCore.current = nil
            }
        }
    }

    /// Mono samples heard since the last call, oldest first, at `sampleRate`. One reader only.
    func read(maxCount: Int) -> [Float] {
        guard let capture = core?.capture, maxCount > 0 else { return [] }
        var samples = [Float](repeating: 0, count: maxCount)
        let count = samples.withUnsafeMutableBufferPointer { buffer in
            dd_capture_read(capture, buffer.baseAddress, Int32(maxCount))
        }
        samples.removeLast(maxCount - Int(count))
        return samples
    }

    /// Copies the newest `count` samples into `buffer` without consuming them. Returns how many
    /// were copied.
    func copyRecent(into buffer: UnsafeMutablePointer<Float>, count: Int) -> Int {
        guard let capture = core?.capture, count > 0 else { return 0 }
        return Int(dd_capture_copy_recent(capture, buffer, Int32(count)))
    }

    /// False until any sound has arrived; stays false without System Audio Recording permission.
    var hasHeardAudio: Bool {
        guard let capture = core?.capture else { return false }
        return dd_capture_has_heard_audio(capture) != 0
    }

    fileprivate func needsRestart() {
        MainActor.assumeIsolated {
            onNeedsRestart?()
        }
    }
}

private struct Weak {
    weak var value: SystemAudioCapture?
    init(_ value: SystemAudioCapture) { self.value = value }
}

/// One unmuted tap plus its aggregate device and capture ring, shared by every started
/// SystemAudioCapture. Main thread only, except the IO block.
private final class CaptureCore {
    /// The tap new clients join. Replaced once it goes stale.
    static var current: CaptureCore?

    var clients: [Weak] = []
    /// Set once the output device changed, died or changed rate. Clients are told to restart,
    /// and restarts build a fresh core instead of joining this one.
    private(set) var isStale = false
    private(set) var sampleRate: Double = 48_000
    private(set) var capture: OpaquePointer?
    private var tapID = AudioDevices.unknown
    private var aggregateID = AudioDevices.unknown
    private var outputDeviceID = AudioDevices.unknown
    private var ioProcID: AudioDeviceIOProcID?
    private let ioQueue = DispatchQueue(label: "com.spencermarchant.vynl.listen", qos: .userInitiated)

    /// A HAL property listener, kept so stop() can remove it with the same block.
    private struct Listener {
        let object: AudioObjectID
        var address: AudioObjectPropertyAddress
        let block: AudioObjectPropertyListenerBlock
    }
    private var listeners: [Listener] = []

    deinit {
        stop()
    }

    func start() throws {
        do {
            try build()
        } catch {
            stop()
            throw error
        }
    }

    /// A client joining late starts reading from now, not from audio heard before it came.
    func resetReader() {
        guard let capture else { return }
        dd_capture_skip_to_end(capture)
    }

    /// Safe to call more than once.
    func stop() {
        removeListeners()
        if let ioProcID, aggregateID != AudioDevices.unknown {
            AudioDeviceStop(aggregateID, ioProcID)
            AudioDeviceDestroyIOProcID(aggregateID, ioProcID)
        }
        ioProcID = nil
        // Let a callback already in flight finish before the buffer is freed.
        ioQueue.sync {}
        if aggregateID != AudioDevices.unknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioDevices.unknown
        }
        if tapID != AudioDevices.unknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioDevices.unknown
        }
        if let capture {
            dd_capture_destroy(capture)
            self.capture = nil
        }
        outputDeviceID = AudioDevices.unknown
    }

    // MARK: - Private

    private func build() throws {
        typealias CaptureError = SystemAudioCapture.CaptureError
        guard let outputDevice = AudioDevices.defaultOutputDevice(),
              let outputUID = AudioDevices.uid(of: outputDevice)
        else { throw CaptureError.noOutputDevice }
        guard let ownProcess = AudioDevices.processObject(for: getpid()) else { throw CaptureError.noProcessObject }

        // A private stereo tap of every process except VYNL, left audible.
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [ownProcess])
        description.uuid = UUID()
        description.name = "VYNL Listen"
        description.isPrivate = true
        description.muteBehavior = .unmuted

        var tap = AudioDevices.unknown
        var status = AudioHardwareCreateProcessTap(description, &tap)
        guard status == 0 else { throw CaptureError.createTap(status) }
        tapID = tap

        guard let format = AudioDevices.tapFormat(of: tap),
              format.mFormatID == kAudioFormatLinearPCM,
              format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              format.mBitsPerChannel == 32
        else { throw CaptureError.unsupportedFormat }

        // A private aggregate device clocked by the speakers, with the tap as its input.
        // Its output is kept silent.
        let aggregateDescription: [String: Any] = [
            kAudioAggregateDeviceNameKey: "VYNL Listen",
            kAudioAggregateDeviceUIDKey: "com.spencermarchant.vynl.listen.\(UUID().uuidString)",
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
        guard status == 0 else { throw CaptureError.createAggregate(status) }
        aggregateID = aggregate

        sampleRate = AudioDevices.nominalSampleRate(of: aggregate)
            ?? AudioDevices.nominalSampleRate(of: outputDevice)
            ?? format.mSampleRate
        guard let buffer = dd_capture_create() else { throw CaptureError.buffer }
        capture = buffer

        // The speakers' own inputs (a headset mic) come first in the aggregate; the tap after.
        let firstTapBuffer = Int32(AudioDevices.inputStreamCount(of: outputDevice))
        NSLog("VYNL: listen tap buffer index %d", firstTapBuffer)

        var procID: AudioDeviceIOProcID?
        status = AudioDeviceCreateIOProcIDWithBlock(
            &procID, aggregate, ioQueue, Self.makeIOBlock(buffer, firstTapBuffer: firstTapBuffer)
        )
        guard status == 0, let procID else { throw CaptureError.createIOProc(status) }
        ioProcID = procID

        status = AudioDeviceStart(aggregate, procID)
        guard status == 0 else { throw CaptureError.start(status) }

        outputDeviceID = outputDevice
        addListener(AudioDevices.system, kAudioHardwarePropertyDefaultOutputDevice)
        addListener(outputDevice, kAudioDevicePropertyDeviceIsAlive)
        addListener(aggregate, kAudioDevicePropertyNominalSampleRate)
    }

    /// Listens on the main queue. Each change is checked before asking for a rebuild, so a
    /// notification that changes nothing (or arrives late, after a rebuild) is ignored.
    private func addListener(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) {
        var address = AudioDevices.propertyAddress(selector)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, self.needsRestart(for: selector) else { return }
            self.isStale = true
            if CaptureCore.current === self {
                CaptureCore.current = nil
            }
            for client in self.clients {
                client.value?.needsRestart()
            }
        }
        let status = AudioObjectAddPropertyListenerBlock(object, &address, DispatchQueue.main, block)
        if status == 0 {
            listeners.append(Listener(object: object, address: address, block: block))
        } else {
            NSLog("VYNL: couldn't watch the listening device (error %d)", status)
        }
    }

    private func removeListeners() {
        for var listener in listeners {
            AudioObjectRemovePropertyListenerBlock(listener.object, &listener.address, DispatchQueue.main, listener.block)
        }
        listeners.removeAll()
    }

    /// Whether the change behind a notification means the capture is out of date.
    private func needsRestart(for selector: AudioObjectPropertySelector) -> Bool {
        guard aggregateID != AudioDevices.unknown, outputDeviceID != AudioDevices.unknown else { return false }
        switch selector {
        case kAudioHardwarePropertyDefaultOutputDevice:
            return AudioDevices.defaultOutputDevice() != outputDeviceID
        case kAudioDevicePropertyDeviceIsAlive:
            return !AudioDevices.isAlive(outputDeviceID)
        case kAudioDevicePropertyNominalSampleRate:
            guard let rate = AudioDevices.nominalSampleRate(of: aggregateID) else { return true }
            return rate != sampleRate
        default:
            return true
        }
    }

    /// Built in a static, nonisolated context so the block carries no actor isolation:
    /// it runs on the real-time audio queue and only calls into C.
    private static func makeIOBlock(_ capture: OpaquePointer, firstTapBuffer: Int32) -> AudioDeviceIOBlock {
        return { _, inputData, _, outputData, _ in
            dd_capture_write(capture, inputData, firstTapBuffer, outputData)
        }
    }
}

/// The Default visualizer's hold on the shared listening tap: acquire while the spectrum should
/// animate without the EQ, release when it shouldn't. Rebuilds the tap after device changes.
/// Main thread only.
final class SharedSystemCapture {
    static let shared = SharedSystemCapture()

    private var capture: SystemAudioCapture?
    private var users = 0
    private var restartWork: DispatchWorkItem?

    /// The capture while at least one user holds it and it started; nil otherwise.
    var current: SystemAudioCapture? { capture }

    /// Returns false if the tap couldn't start (the hold still counts; release it as usual).
    @discardableResult
    func acquire() -> Bool {
        users += 1
        if capture == nil {
            start()
        }
        return capture != nil
    }

    func release() {
        guard users > 0 else { return }
        users -= 1
        guard users == 0 else { return }
        restartWork?.cancel()
        restartWork = nil
        capture?.stop()
        capture = nil
    }

    private func start() {
        let capture = SystemAudioCapture(reads: false)
        capture.onNeedsRestart = { [weak self] in
            self?.scheduleRestart()
        }
        do {
            try capture.start()
            self.capture = capture
        } catch {
            NSLog("VYNL: visualizer couldn't listen: %@", error.localizedDescription)
        }
    }

    private func scheduleRestart() {
        restartWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.users > 0 else { return }
            self.restartWork = nil
            self.capture?.stop()
            self.capture = nil
            self.start()
        }
        restartWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }
}
