import AppKit
import Combine
import CoreAudio
import DevDockDSP
import Foundation

enum EQPreset: String, CaseIterable, Identifiable {
    /// The Mac's own sound: no tap, no engine, nothing between the apps and the speakers.
    case `default`
    /// Hidden: the engine runs with every band at 0 dB (bit-transparent, spectrum live).
    case flat
    case bass, treble, vocal, pop, rock, jazz, classical
    /// What you get after dragging a band.
    case custom

    /// The eight buttons under the EQ. Default takes Flat's old slot, so the grid stays 4x2.
    static let buttons: [EQPreset] = [.default, .bass, .treble, .vocal, .pop, .rock, .jazz, .classical]

    var id: String { rawValue }

    var title: String { rawValue.prefix(1).uppercased() + rawValue.dropFirst() }

    /// True for Default, the only preset that runs no engine.
    var isBypass: Bool { self == .default }

    /// dB for the ten bands (31 Hz to 16 kHz). Default's zeros are only for display.
    /// Custom is stored separately.
    var gains: [Float]? {
        switch self {
        case .default, .flat: return [0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        case .bass: return [6, 5, 4, 2, 0.5, 0, 0, 0, 0, 0]
        case .treble: return [0, 0, 0, 0, 0, 0.5, 2, 4, 5, 6]
        case .vocal: return [-3, -2, -1, 1, 3, 4, 3, 1, 0, -1]
        case .pop: return [-1, 0, 2, 3, 4, 3, 1, 0, 0, -1]
        case .rock: return [5, 4, 2, 0, -1, -1, 1, 3, 4, 5]
        case .jazz: return [3, 2, 1, 2, -1, -1, 0, 1, 2, 3]
        case .classical: return [4, 3, 2, 0, -1, -1, 0, 2, 3, 4]
        case .custom: return nil
        }
    }
}

/// EQ settings plus the audio engine's lifecycle. Main thread only.
///
/// `preset` is the user's choice for the current output device. Default means no engine at all;
/// anything else runs a ProcessTapEngine. `isEnabled` mirrors "an EQ preset is in effect" and is
/// what the header switch and the menu bar item show.
final class EQController: ObservableObject {
    static let labels = ["31", "62", "125", "250", "500", "1k", "2k", "4k", "8k", "16k"]
    static let maxGain: Float = 12

    @Published private(set) var gains: [Float]
    @Published private(set) var preset: EQPreset
    @Published private(set) var isEnabled: Bool
    @Published private(set) var isRunning = false
    /// True after the watchdog paused the engine because no sound reached it. The preset stays;
    /// the engine comes back on the next rising edge of playback (twice per launch at most) or on
    /// any preset or switch press.
    @Published private(set) var isSuspended = false
    @Published private(set) var statusMessage: String?
    /// What the EQ really does: the filters' combined response in dB (the preamp left out) at
    /// `responseFrequencies`, computed by the same C design the audio thread uses.
    @Published private(set) var response: [Float] = Array(repeating: 0, count: EQController.responsePointCount)
    /// The level drop that keeps boosts from clipping (0 or negative).
    @Published private(set) var preampDB: Float = 0
    /// Per band: false where the device's sample rate is too low to realize it.
    @Published private(set) var availableBands: [Bool] = Array(repeating: true, count: EQController.labels.count)

    static let responsePointCount = 128
    /// 31.25 Hz * 2^(10 i / 127 - 0.5): half a band past each end of the slider range, so point
    /// i sits at x = i / 127 on the shared log axis (EQGeometry.x).
    static let responseFrequencies: [Double] = (0..<responsePointCount).map { i in
        31.25 * pow(2, 10 * Double(i) / Double(responsePointCount - 1) - 0.5)
    }

    /// Set by PlayerStore. The watchdog only treats silence as a problem while music is
    /// supposed to be playing.
    var isMusicPlaying: () -> Bool = { false }

    private let output: OutputDeviceMonitor
    private var engine: ProcessTapEngine?
    private var healthTimer: Timer?
    private var startedAt = Date()
    /// Whether the current engine has heard any audio. Once it has, permission works.
    private var engineHeardAudio = false
    /// Automatic restarts after a suspension, this launch.
    private var autoRearms = 0
    private var wasMusicPlaying = false
    /// A pending engine start (after an output change), cancelled by any newer request.
    private var pendingStart: DispatchWorkItem?
    /// A pending save after a drag, in case the slider's onEnded never comes.
    private var pendingSave: DispatchWorkItem?
    /// The output device the EQ settings belong to, its UID, and its sample rate.
    private var deviceID: AudioDeviceID?
    private var deviceUID: String?
    private var deviceSampleRate: Double?
    private var cancellables = Set<AnyCancellable>()

    // Health: rebuild the engine when Core Audio restarts, the speakers vanish, the Mac wakes,
    // or the engine stops processing.
    private var serviceListener: AudioObjectPropertyListenerBlock?
    private var aliveListener: (device: AudioDeviceID, block: AudioObjectPropertyListenerBlock)?
    private var wakeObserver: NSObjectProtocol?
    private var lastFramesProcessed: UInt64 = 0
    /// When the frame count stopped moving while sound was expected; nil while it moves or
    /// while nothing should be playing.
    private var stalledSince: Date?
    private var lastStallRebuild: Date?
    /// Stall rebuilds in a row that didn't get frames moving again; each one doubles the wait.
    private var fruitlessStallRebuilds = 0
    /// True after the IO was stopped for being idle; the aggregate waits in tap auto-start and
    /// the frame count stands still until an app plays. Cleared when frames move again.
    private var isIdleArmed = false
    /// The last answer from AudioDevices.anyOtherProcessRunningOutput (about 8 ms a call).
    private var otherOutputCache: (running: Bool, at: Date)?

    private static let maxAutoRearms = 2
    private static let rebuildDelay: TimeInterval = 1.0
    private static let stallTimeout: TimeInterval = 3
    private static let minStallRebuildInterval: TimeInterval = 30
    private static let maxStallRebuildInterval: TimeInterval = 600
    /// Input silence (with nothing playing) after which the IO is stopped until an app plays.
    private static let idleRearmSilence: TimeInterval = 30
    private static let otherOutputCheckInterval: TimeInterval = 10

    private enum Keys {
        static let preset = "eqPreset"
        static let customGains = "eqCustomGains"
        /// Written for older builds only; not read after migration.
        static let enabled = "eqEnabled"
        static let heardAudio = "eqHasHeardAudio"
        static let schemaVersion = "eqSchemaVersion"
        /// Output device UID → preset, and → custom gains, so each device keeps its own EQ.
        static let presetByDevice = "eqPresetByDevice"
        static let customGainsByDevice = "eqCustomGainsByDevice"
        /// Output device UID → the preset in use before switching to Default.
        static let lastPresetByDevice = "eqLastPresetByDevice"
    }

    init(output: OutputDeviceMonitor) {
        self.output = output
        preset = .default
        gains = EQPreset.default.gains ?? []
        isEnabled = false
    }

    func start() {
        // Follow the default output: each device has its own EQ.
        output.$deviceID
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] id in self?.outputChanged(to: id) }
            .store(in: &cancellables)
        setDevice(output.deviceID ?? AudioDevices.defaultOutputDevice())
        Self.migrateIfNeeded(currentUID: deviceUID)
        loadSettingsForCurrentDevice()
        startHealthListeners()
        apply()
    }

    func shutdown() {
        cancelPendingStart()
        saveNow()
        stopEngine()
        stopHealthTimer()
        stopHealthListeners()
    }

    /// The header switch and the menu bar item. On: the preset last used on this device (Flat
    /// the first time). Off: Default.
    func setEnabled(_ enabled: Bool) {
        if enabled {
            // A preset that failed to start or was paused is still the choice: retry it.
            select(preset.isBypass ? (lastActivePreset() ?? .flat) : preset)
        } else {
            select(.default)
        }
    }

    func select(_ newPreset: EQPreset) {
        cancelPendingStart()
        clearSuspension()
        if newPreset.isBypass, !preset.isBypass {
            rememberLastActive(preset)
        }
        // Staying on Custom (the switch retrying it) keeps the curve as it is, unsaved drag included.
        if !(newPreset == .custom && preset == .custom) {
            gains = newPreset.gains ?? savedCustomGains(for: deviceUID)
        }
        preset = newPreset
        saveNow()
        apply()
    }

    /// Drags snap to 0.1 dB. Ignored on Default, which has nothing to adjust.
    func setGain(_ value: Float, at band: Int) {
        guard !preset.isBypass, gains.indices.contains(band), value.isFinite else { return }
        let clamped = min(max((value * 10).rounded() / 10, -Self.maxGain), Self.maxGain)
        guard clamped != gains[band] else { return }
        gains[band] = clamped
        if preset != .custom {
            preset = .custom
        }
        engine?.update(gains: gains)
        recomputeResponse()
        scheduleSave()
    }

    /// Called when a drag ends: saves now instead of waiting for the debounce.
    func commitGains() {
        saveNow()
    }

    func resetBand(_ band: Int) {
        setGain(0, at: band)
        commitGains()
    }

    // MARK: - For the spectrum analyzer

    var sampleRate: Double? { engine?.sampleRate }

    /// Copies the newest processed samples. Returns how many were copied.
    func copyRecentSamples(into buffer: UnsafeMutablePointer<Float>, count: Int) -> Int {
        guard let dsp = engine?.equalizer else { return 0 }
        return Int(dd_eq_copy_recent(dsp, buffer, Int32(count)))
    }

    // MARK: - Engine

    /// Makes the engine match `preset`: none for Default, otherwise running with `gains`.
    private func apply() {
        if preset.isBypass {
            stopEngineWithFade()
            stopHealthTimer()
            setIsEnabled(false)
        } else if isSuspended {
            // Paused by the watchdog: the preset stays in effect, the engine stays off.
            setIsEnabled(true)
        } else if let engine {
            engine.update(gains: gains)
            setIsEnabled(true)
        } else {
            setIsEnabled(startEngine())
        }
        recomputeResponse()
    }

    private func setIsEnabled(_ enabled: Bool) {
        if isEnabled != enabled {
            isEnabled = enabled
        }
        // Older builds read this; keep it true to what's in effect.
        UserDefaults.standard.set(enabled, forKey: Keys.enabled)
    }

    /// Returns whether the engine started. A failure leaves the saved preset alone, so pressing
    /// a preset (or the switch) tries again.
    @discardableResult
    private func startEngine() -> Bool {
        stopEngine()
        guard let device = deviceID ?? output.deviceID ?? AudioDevices.defaultOutputDevice() else {
            statusMessage = "No output device to play through."
            NSLog("VYNL: EQ failed to start: %@", "no output device")
            return false
        }
        let engine = ProcessTapEngine(outputDevice: device)
        engine.onSampleRateChange = { [weak self] in
            self?.engineSampleRateChanged()
        }
        do {
            try engine.start(gains: gains)
            self.engine = engine
            isRunning = true
            statusMessage = nil
            startedAt = Date()
            engineHeardAudio = false
            resetIdleState()
            watchAlive(device)
            startHealthTimer()
            return true
        } catch {
            isRunning = false
            statusMessage = error.localizedDescription
            NSLog("VYNL: EQ failed to start: %@", error.localizedDescription)
            return false
        }
    }

    /// Stops at once. Other apps are unmuted as soon as the tap is gone.
    private func stopEngine() {
        unwatchAlive()
        engine?.stop()
        engine = nil
        if isRunning {
            isRunning = false
        }
    }

    /// Fades the output out, detaches the engine now, and tears it down 30 ms later.
    private func stopEngineWithFade() {
        guard let old = engine else { return }
        unwatchAlive()
        old.setOutputEnabled(false)
        engine = nil
        if isRunning {
            isRunning = false
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
            old.stop()
        }
    }

    private func cancelPendingStart() {
        pendingStart?.cancel()
        pendingStart = nil
    }

    /// Runs `apply()` after `delay`, replacing any start already pending.
    private func scheduleApply(after delay: TimeInterval) {
        cancelPendingStart()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingStart = nil
            self.apply()
        }
        pendingStart = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Tears the engine down and builds a new one after `delay`, if a preset is still in effect.
    private func scheduleRebuild(after delay: TimeInterval, reason: String) {
        guard !preset.isBypass, !isSuspended else { return }
        NSLog("VYNL: EQ rebuilding: %@", reason)
        cancelPendingStart()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingStart = nil
            guard !self.preset.isBypass, !self.isSuspended else { return }
            self.stopEngine()
            self.apply()
        }
        pendingStart = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// The engine redesigned itself for a new device rate.
    private func engineSampleRateChanged() {
        deviceSampleRate = engine?.sampleRate ?? deviceSampleRate
        recomputeResponse()
    }

    // MARK: - Response

    /// The rate the curve is drawn for: the engine's, else the device's.
    var responseSampleRate: Double {
        engine?.sampleRate ?? deviceSampleRate ?? 48_000
    }

    private func setDevice(_ device: AudioDeviceID?) {
        deviceID = device
        deviceUID = device.flatMap { AudioDevices.uid(of: $0) }
        deviceSampleRate = device.flatMap { AudioDevices.nominalSampleRate(of: $0) }
    }

    private func recomputeResponse() {
        let count = Self.responsePointCount
        let rate = responseSampleRate
        var next = [Float](repeating: 0, count: count)
        var preamp: Float = 0
        if gains.count == Self.labels.count {
            preamp = gains.withUnsafeBufferPointer { gainBuffer in
                Self.responseFrequencies.withUnsafeBufferPointer { freqBuffer in
                    next.withUnsafeMutableBufferPointer { outBuffer in
                        dd_eq_response(
                            gainBuffer.baseAddress, rate, 1, freqBuffer.baseAddress, outBuffer.baseAddress, Int32(count)
                        )
                    }
                }
            }
            // Past 0.49 fs there's nothing to show: hold the last real value.
            var last = next[0]
            for i in 0..<count {
                if Self.responseFrequencies[i] >= 0.49 * rate {
                    next[i] = last
                } else {
                    last = next[i]
                }
            }
        }
        if next != response {
            response = next
        }
        if preamp != preampDB {
            preampDB = preamp
        }
        let available = (0..<Self.labels.count).map { dd_eq_band_available(Int32($0), rate) != 0 }
        if available != availableBands {
            availableBands = available
        }
    }

    private func outputChanged(to device: AudioDeviceID?) {
        // The engine belongs to the old speakers: stop it now, without a fade.
        cancelPendingStart()
        stopEngine()
        // @Published sends before it stores, so use the new ID passed in, not output.deviceID.
        saveNow()
        setDevice(device)
        loadSettingsForCurrentDevice()
        if preset.isBypass {
            apply()
        } else {
            // Give macOS a moment to finish switching (Bluetooth can take a beat).
            recomputeResponse()
            scheduleApply(after: 0.4)
        }
    }

    // MARK: - Watchdog

    private func startHealthTimer() {
        guard healthTimer == nil else { return }
        wasMusicPlaying = isMusicPlaying()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            self?.healthTick()
        }
        timer.tolerance = 0.3
        RunLoop.main.add(timer, forMode: .common)
        healthTimer = timer
    }

    private func stopHealthTimer() {
        healthTimer?.invalidate()
        healthTimer = nil
    }

    private func healthTick() {
        if isSuspended {
            watchForRearm()
            return
        }
        guard let dsp = engine?.equalizer else { return }
        let frames = dd_eq_frames_processed(dsp)
        let advanced = frames != lastFramesProcessed
        lastFramesProcessed = frames
        if advanced {
            stalledSince = nil
            fruitlessStallRebuilds = 0
            isIdleArmed = false
        }
        if !engineHeardAudio {
            if dd_eq_has_heard_audio(dsp) != 0 {
                engineHeardAudio = true
                UserDefaults.standard.set(true, forKey: Keys.heardAudio)
            } else if !isIdleArmed {
                checkPermission(dsp)
                if engine == nil { return }
            }
        }
        if advanced {
            rearmIfIdle(dsp)
        } else {
            checkForStall()
        }
    }

    /// The aggregate starts its IO when an app plays (tap auto-start), so a frame count that
    /// stands still is normal while nothing plays: from launch, and after rearmIfIdle. It's a
    /// stall only if it stands still for a few seconds while sound is expected; then the device
    /// probably went away under the engine. Rebuild, at most every 30 s, backing off while
    /// rebuilds don't help (say an app is playing to some other device).
    private func checkForStall() {
        let now = Date()
        guard isMusicPlaying() || otherOutputRunning(maxAge: Self.otherOutputCheckInterval) else {
            stalledSince = nil
            return
        }
        guard let since = stalledSince else {
            stalledSince = now
            return
        }
        guard now.timeIntervalSince(since) > Self.stallTimeout, pendingStart == nil else { return }
        let wait = min(
            Self.minStallRebuildInterval * pow(2, Double(min(fruitlessStallRebuilds, 5))),
            Self.maxStallRebuildInterval
        )
        if let last = lastStallRebuild, now.timeIntervalSince(last) < wait { return }
        lastStallRebuild = now
        stalledSince = nil
        // Counted before the rebuild resets the engine state, so it survives into the next engine.
        fruitlessStallRebuilds += 1
        scheduleRebuild(after: 0, reason: "stalled")
    }

    /// Once a tap's IO has run, Core Audio keeps it running after every app goes quiet, which
    /// keeps coreaudiod at about 12% CPU and stops the Mac from idle-sleeping. After 30 s of
    /// input silence with nothing playing anywhere, restart the IO so the aggregate goes back to
    /// waiting for an app to play. The first moment of the next sound may be lost, as on the
    /// first play after launch.
    private func rearmIfIdle(_ dsp: OpaquePointer) {
        guard dd_eq_silent_seconds(dsp) > Self.idleRearmSilence else {
            // Ask Core Audio afresh the moment the silence next crosses the threshold.
            otherOutputCache = nil
            return
        }
        guard !isMusicPlaying(), !otherOutputRunning(maxAge: Self.otherOutputCheckInterval),
              let engine, engine.rearm()
        else { return }
        // The count starts over, so the next re-arm needs another 30 s of silence with the IO
        // running, and the permission check doesn't read the idle time as silence.
        dd_eq_reset_silence(dsp)
        lastFramesProcessed = dd_eq_frames_processed(dsp)
        isIdleArmed = true
        stalledSince = nil
        otherOutputCache = nil
        NSLog("VYNL: EQ idle: %@", "IO stopped until an app plays")
    }

    /// AudioDevices.anyOtherProcessRunningOutput, asked again only when the last answer is older
    /// than maxAge.
    private func otherOutputRunning(maxAge: TimeInterval) -> Bool {
        let now = Date()
        if let cache = otherOutputCache, now.timeIntervalSince(cache.at) < maxAge {
            return cache.running
        }
        let running = AudioDevices.anyOtherProcessRunningOutput()
        otherOutputCache = (running, now)
        return running
    }

    private func resetIdleState() {
        lastFramesProcessed = 0
        stalledSince = nil
        isIdleArmed = false
        otherOutputCache = nil
    }

    // MARK: - Health listeners

    private func startHealthListeners() {
        if serviceListener == nil {
            var address = AudioDevices.propertyAddress(kAudioHardwarePropertyServiceRestarted)
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                self?.scheduleRebuild(after: Self.rebuildDelay, reason: "Core Audio restarted")
            }
            if AudioObjectAddPropertyListenerBlock(AudioDevices.system, &address, DispatchQueue.main, block) == 0 {
                serviceListener = block
            }
        }
        if wakeObserver == nil {
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                self?.scheduleRebuild(after: Self.rebuildDelay, reason: "wake")
            }
        }
    }

    private func stopHealthListeners() {
        if let block = serviceListener {
            var address = AudioDevices.propertyAddress(kAudioHardwarePropertyServiceRestarted)
            AudioObjectRemovePropertyListenerBlock(AudioDevices.system, &address, DispatchQueue.main, block)
            serviceListener = nil
        }
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
    }

    private func watchAlive(_ device: AudioDeviceID) {
        unwatchAlive()
        var address = AudioDevices.propertyAddress(kAudioDevicePropertyDeviceIsAlive)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard !AudioDevices.isAlive(device) else { return }
            self?.scheduleRebuild(after: Self.rebuildDelay, reason: "output device went away")
        }
        if AudioObjectAddPropertyListenerBlock(device, &address, DispatchQueue.main, block) == 0 {
            aliveListener = (device, block)
        }
    }

    private func unwatchAlive() {
        guard let listener = aliveListener else { return }
        var address = AudioDevices.propertyAddress(kAudioDevicePropertyDeviceIsAlive)
        AudioObjectRemovePropertyListenerBlock(listener.device, &address, DispatchQueue.main, listener.block)
        aliveListener = nil
    }

    /// If permission was denied, the tap delivers silence while still muting every app. Pause
    /// the EQ rather than leave the Mac silent. Once this engine has heard audio the permission
    /// works, so later silence (dead air at a song's end, a quiet intro) is real.
    private func checkPermission(_ dsp: OpaquePointer) {
        // Before audio has ever come through, leave time to answer the permission prompt.
        let grace: TimeInterval = UserDefaults.standard.bool(forKey: Keys.heardAudio) ? 10 : 20
        guard Date().timeIntervalSince(startedAt) > grace,
              dd_eq_silent_seconds(dsp) > 10,
              isMusicPlaying() || AudioDevices.anyOtherProcessRunningOutput()
        else { return }

        stopEngine()
        isSuspended = true
        wasMusicPlaying = isMusicPlaying()
        statusMessage = "No sound reached the EQ, so VYNL paused it. If this keeps happening, allow VYNL in System Settings > Privacy & Security > Screen & System Audio Recording."
        NSLog("VYNL: EQ paused: %@", "no audio reached the tap")
    }

    /// While paused, a new start of playback restarts the engine (twice per launch at most).
    private func watchForRearm() {
        let playing = isMusicPlaying()
        defer { wasMusicPlaying = playing }
        guard playing, !wasMusicPlaying, autoRearms < Self.maxAutoRearms, !preset.isBypass else { return }
        autoRearms += 1
        NSLog("VYNL: EQ restarting after a pause (%d)", autoRearms)
        clearSuspension()
        apply()
    }

    private func clearSuspension() {
        if isSuspended {
            isSuspended = false
        }
        if statusMessage != nil {
            statusMessage = nil
        }
    }

    // MARK: - Per-device settings

    /// Loads the preset saved for this output device. A device seen for the first time starts on
    /// Default, so it gets no tap (and no permission prompt) until a preset is picked there.
    private func loadSettingsForCurrentDevice() {
        let saved = deviceUID
            .flatMap { (UserDefaults.standard.dictionary(forKey: Keys.presetByDevice) as? [String: String])?[$0] }
            .flatMap { EQPreset(rawValue: $0) }
            ?? .default
        let savedGains = saved.gains ?? savedCustomGains(for: deviceUID)
        if saved != preset {
            preset = saved
        }
        if savedGains != gains {
            gains = savedGains
        }
    }

    private func scheduleSave() {
        pendingSave?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.pendingSave = nil
            self?.saveNow()
        }
        pendingSave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    private func saveNow() {
        pendingSave?.cancel()
        pendingSave = nil
        let defaults = UserDefaults.standard
        defaults.set(preset.rawValue, forKey: Keys.preset)
        if preset == .custom {
            defaults.set(gains.map { Double($0) }, forKey: Keys.customGains)
        }
        guard let uid = deviceUID else { return }
        var presets = defaults.dictionary(forKey: Keys.presetByDevice) as? [String: String] ?? [:]
        presets[uid] = preset.rawValue
        defaults.set(presets, forKey: Keys.presetByDevice)
        if preset == .custom {
            var custom = defaults.dictionary(forKey: Keys.customGainsByDevice) as? [String: [Double]] ?? [:]
            custom[uid] = gains.map { Double($0) }
            defaults.set(custom, forKey: Keys.customGainsByDevice)
        }
    }

    private func rememberLastActive(_ preset: EQPreset) {
        guard let uid = deviceUID, !preset.isBypass else { return }
        let defaults = UserDefaults.standard
        var last = defaults.dictionary(forKey: Keys.lastPresetByDevice) as? [String: String] ?? [:]
        last[uid] = preset.rawValue
        defaults.set(last, forKey: Keys.lastPresetByDevice)
    }

    private func lastActivePreset() -> EQPreset? {
        guard let uid = deviceUID,
              let raw = (UserDefaults.standard.dictionary(forKey: Keys.lastPresetByDevice) as? [String: String])?[uid],
              let saved = EQPreset(rawValue: raw),
              !saved.isBypass
        else { return nil }
        return saved
    }

    /// This device's custom curve, falling back to the last custom curve on any device.
    private func savedCustomGains(for uid: String?) -> [Float] {
        if let uid,
           let saved = (UserDefaults.standard.dictionary(forKey: Keys.customGainsByDevice) as? [String: [Double]])?[uid],
           saved.count == Self.labels.count {
            return saved.map { Self.snap(Float($0)) }
        }
        let saved = (UserDefaults.standard.array(forKey: Keys.customGains) as? [Double])?.map { Self.snap(Float($0)) } ?? []
        return saved.count == Self.labels.count ? saved : Array(repeating: 0, count: Self.labels.count)
    }

    private static func snap(_ value: Float) -> Float {
        guard value.isFinite else { return 0 }
        return min(max((value * 10).rounded() / 10, -maxGain), maxGain)
    }

    /// Schema 2 adds Default. Builds before it had a global on/off switch (`eqEnabled`) and a
    /// preset per device; Default now takes the switch's place in each device's preset.
    private static func migrateIfNeeded(currentUID: String?) {
        let defaults = UserDefaults.standard
        guard defaults.integer(forKey: Keys.schemaVersion) < 2 else { return }
        var presets = defaults.dictionary(forKey: Keys.presetByDevice) as? [String: String] ?? [:]
        var last = defaults.dictionary(forKey: Keys.lastPresetByDevice) as? [String: String] ?? [:]
        let global = EQPreset(rawValue: defaults.string(forKey: Keys.preset) ?? "")
            .flatMap { $0.isBypass ? nil : $0 } ?? .flat
        let defaultRaw = EQPreset.default.rawValue

        if defaults.bool(forKey: Keys.enabled) {
            // The EQ was on: every device keeps its preset; the current one gets the global one.
            if let uid = currentUID, presets[uid] == nil {
                presets[uid] = global.rawValue
            }
        } else {
            // The EQ was off: every device goes to Default and remembers its preset for the switch.
            for (uid, raw) in presets where raw != defaultRaw {
                last[uid] = raw
                presets[uid] = defaultRaw
            }
            if let uid = currentUID, presets[uid] == nil {
                last[uid] = global.rawValue
                presets[uid] = defaultRaw
            }
        }
        defaults.set(presets, forKey: Keys.presetByDevice)
        defaults.set(last, forKey: Keys.lastPresetByDevice)
        defaults.set(2, forKey: Keys.schemaVersion)
    }
}
