import Accelerate
import Combine
import Foundation
import QuartzCore

/// One published spectrum: 40 levels (0...1) and their falling peak markers. `tick` counts
/// published frames, so a renderer can tell a new frame from a repeat.
struct SpectrumFrame: Equatable {
    var levels: [Float]
    var peaks: [Float]
    var tick: UInt32

    static let idle = SpectrumFrame(
        levels: Array(repeating: 0, count: SpectrumAnalyzer.bandCount),
        peaks: Array(repeating: 0, count: SpectrumAnalyzer.bandCount),
        tick: 0
    )
}

/// Turns recent audio into 40 calibrated, log-spaced levels for the EQ graph: a 4096-point
/// Hann-windowed FFT at 30 fps, read from the EQ's output (while the engine runs) or from the
/// shared listening tap (the Default visualizer). Band i is centred at
/// 31.25 Hz * 2^(10 (i + 0.5) / 40 - 0.5), so it sits at x = (i + 0.5) / 40 on the EQ's log axis.
/// Every buffer is allocated once. Main thread only.
final class SpectrumAnalyzer: ObservableObject {
    static let bandCount = 40

    /// Where the samples come from.
    enum Source: Equatable {
        case none
        /// The EQ engine's output ring.
        case equalizer
        /// The shared unmuted tap: what the Mac plays, untouched (Default).
        case system
    }

    @Published private(set) var frame = SpectrumFrame.idle

    private static let fftSize = 4096
    private static let floorDB: Float = -84
    private static let rangeDB: Float = 72
    /// Levels fall at 24 dB a second.
    private static let fallPerSecond: Float = 24 / 72
    private static let peakHold: Double = 0.5
    private static let peakFallPerSecond: Float = 1.5

    private let eq: EQController
    private let systemCapture: SharedSystemCapture
    private(set) var source: Source = .none
    private var holdsSystemCapture = false
    private var timer: Timer?
    private var lastTick: CFTimeInterval = 0

    // FFT state, allocated once.
    private let log2n: vDSP_Length
    private let setup: FFTSetup
    private let samples: UnsafeMutablePointer<Float>
    private let windowed: UnsafeMutablePointer<Float>
    private let window: UnsafeMutablePointer<Float>
    private let real: UnsafeMutablePointer<Float>
    private let imag: UnsafeMutablePointer<Float>
    private let power: UnsafeMutablePointer<Float>

    /// dB to subtract from a bin's power so a full-scale sine reads 0 dBFS: the FFT's N/2 and
    /// the window's coherent gain (zrip's factor of 2 times the window's mean).
    private let normalizationDB: Float

    // Per band, for the current sample rate.
    private struct Band {
        /// Wide bands (4 bins or more) sum power across bins, fractional at the edges. Narrow ones
        /// measure the power exactly at the band's centre (a Goertzel filter), so a tone there
        /// reads its true level instead of dipping between bins.
        var wide: Bool
        var firstBin: Int
        var lastBin: Int
        var firstWeight: Float
        var lastWeight: Float
        var position: Float
        /// 2 cos(2 pi f / fs), for the narrow bands' Goertzel filter.
        var goertzelCoefficient: Double
        var cosOmega: Double
        var valid: Bool
    }
    private var bands: [Band] = []
    /// The narrow bands' Goertzel filters, 16 lanes at a time, so one pass over the block runs
    /// them all.
    private struct GoertzelGroup {
        var bandIndices: [Int]
        var coefficient: SIMD16<Double>
        var cosOmega: SIMD16<Double>
    }
    private var goertzelGroups: [GoertzelGroup] = []
    /// Per band, the narrow bands' power from the last Goertzel pass.
    private var narrowPower: [Float]
    private var bandsSampleRate: Double = 0
    private var levels: [Float]
    private var peaks: [Float]
    private var peakHeldUntil: [CFTimeInterval]

    init(eq: EQController, systemCapture: SharedSystemCapture = .shared) {
        self.eq = eq
        self.systemCapture = systemCapture
        let n = Self.fftSize
        log2n = vDSP_Length(log2(Double(n)))
        setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))!
        samples = .allocate(capacity: n)
        windowed = .allocate(capacity: n)
        window = .allocate(capacity: n)
        real = .allocate(capacity: n / 2)
        imag = .allocate(capacity: n / 2)
        power = .allocate(capacity: n / 2)
        samples.initialize(repeating: 0, count: n)
        windowed.initialize(repeating: 0, count: n)
        real.initialize(repeating: 0, count: n / 2)
        imag.initialize(repeating: 0, count: n / 2)
        power.initialize(repeating: 0, count: n / 2)
        vDSP_hann_window(window, vDSP_Length(n), Int32(vDSP_HANN_NORM))
        var windowMean: Float = 0
        vDSP_meanv(window, 1, &windowMean, vDSP_Length(n))
        normalizationDB = 20 * log10(Float(n) / 2) + 20 * log10(2 * windowMean)
        levels = Array(repeating: 0, count: Self.bandCount)
        narrowPower = Array(repeating: 0, count: Self.bandCount)
        peaks = Array(repeating: 0, count: Self.bandCount)
        peakHeldUntil = Array(repeating: 0, count: Self.bandCount)
    }

    deinit {
        timer?.invalidate()
        if holdsSystemCapture {
            systemCapture.release()
        }
        vDSP_destroy_fftsetup(setup)
        samples.deallocate()
        windowed.deallocate()
        window.deallocate()
        real.deallocate()
        imag.deallocate()
        power.deallocate()
    }

    /// Runs the analyzer on a source, or stops it (`.none`) and shows the idle state.
    func setSource(_ newSource: Source) {
        guard newSource != source else { return }
        source = newSource
        if newSource == .system, !holdsSystemCapture {
            holdsSystemCapture = true
            systemCapture.acquire()
        } else if newSource != .system, holdsSystemCapture {
            holdsSystemCapture = false
            systemCapture.release()
        }
        if newSource == .none {
            timer?.invalidate()
            timer = nil
            resetLevels()
            if frame.levels.contains(where: { $0 != 0 }) || frame.peaks.contains(where: { $0 != 0 }) {
                frame = SpectrumFrame(levels: levels, peaks: peaks, tick: frame.tick &+ 1)
            }
        } else if timer == nil {
            lastTick = CACurrentMediaTime()
            let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
                self?.tick()
            }
            // .common keeps it running while you drag a slider.
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }
    }

    // MARK: - Private

    private func resetLevels() {
        for i in 0..<Self.bandCount {
            levels[i] = 0
            peaks[i] = 0
            peakHeldUntil[i] = 0
        }
    }

    /// Copies the newest fftSize samples from the source. Returns the sample rate, or nil if
    /// there isn't a full window yet.
    private func fetchSamples() -> Double? {
        let n = Self.fftSize
        switch source {
        case .none:
            return nil
        case .equalizer:
            guard let rate = eq.sampleRate, eq.copyRecentSamples(into: samples, count: n) == n else { return nil }
            return rate
        case .system:
            guard let capture = systemCapture.current, capture.copyRecent(into: samples, count: n) == n else { return nil }
            return capture.sampleRate
        }
    }

    private func tick() {
        let now = CACurrentMediaTime()
        let dt = Float(min(max(now - lastTick, 0), 0.1))
        lastTick = now

        if let rate = fetchSamples() {
            if rate != bandsSampleRate {
                bands = Self.makeBands(sampleRate: rate, fftSize: Self.fftSize)
                goertzelGroups = Self.makeGoertzelGroups(bands)
                bandsSampleRate = rate
            }
            var peak: Float = 0
            vDSP_maxmgv(samples, 1, &peak, vDSP_Length(Self.fftSize))
            if peak > 0 {
                analyze(dt: dt, now: now)
            } else {
                // Digital silence (or a ring that stopped with the EQ's idle IO): every band's
                // target is 0, which is all falling does.
                fall(dt: dt, now: now)
            }
        } else {
            fall(dt: dt, now: now)
        }
        publish()
    }

    private func analyze(dt: Float, now: CFTimeInterval) {
        let n = Self.fftSize
        let half = n / 2
        vDSP_vmul(samples, 1, window, 1, windowed, 1, vDSP_Length(n))
        var split = DSPSplitComplex(realp: real, imagp: imag)
        windowed.withMemoryRebound(to: DSPComplex.self, capacity: half) { complex in
            vDSP_ctoz(complex, 2, &split, 1, vDSP_Length(half))
        }
        vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
        // zrip packs Nyquist into imag[0]; bin 0 (DC) is skipped below anyway.
        imag[0] = 0
        vDSP_zvmags(&split, 1, power, 1, vDSP_Length(half))
        runGoertzel()

        for i in 0..<Self.bandCount {
            let band = bands[i]
            var target: Float = 0
            if band.valid {
                var p: Float
                if band.wide {
                    p = power[band.firstBin] * band.firstWeight + power[band.lastBin] * band.lastWeight
                    if band.lastBin > band.firstBin + 1 {
                        for bin in (band.firstBin + 1)..<band.lastBin {
                            p += power[bin]
                        }
                    }
                    p /= 1.5 // the Hann window's noise bandwidth, in bins
                } else {
                    p = narrowPower[i]
                }
                let db = 10 * log10(max(p, 1e-20)) - normalizationDB
                target = min(max((db - Self.floorDB) / Self.rangeDB, 0), 1)
            }
            update(band: i, target: target, dt: dt, now: now)
        }
    }

    /// The windowed block's power exactly at each narrow band's centre, scaled like zrip's bins,
    /// into narrowPower. Each lane runs the same arithmetic a one-band loop would.
    private func runGoertzel() {
        let n = Self.fftSize
        for group in goertzelGroups {
            let coefficient = group.coefficient
            var s1 = SIMD16<Double>(repeating: 0)
            var s2 = SIMD16<Double>(repeating: 0)
            for i in 0..<n {
                let s0 = SIMD16<Double>(repeating: Double(windowed[i])) + coefficient * s1 - s2
                s2 = s1
                s1 = s0
            }
            let magnitudeSquared = s1 * s1 + s2 * s2 - 2 * group.cosOmega * s1 * s2
            for (lane, band) in group.bandIndices.enumerated() {
                narrowPower[band] = Float(4 * max(magnitudeSquared[lane], 0))
            }
        }
    }

    private static func makeGoertzelGroups(_ bands: [Band]) -> [GoertzelGroup] {
        let narrow = bands.indices.filter { bands[$0].valid && !bands[$0].wide }
        return stride(from: 0, to: narrow.count, by: 16).map { start in
            let indices = Array(narrow[start..<min(start + 16, narrow.count)])
            var coefficient = SIMD16<Double>(repeating: 0)
            var cosOmega = SIMD16<Double>(repeating: 0)
            for (lane, band) in indices.enumerated() {
                coefficient[lane] = bands[band].goertzelCoefficient
                cosOmega[lane] = bands[band].cosOmega
            }
            return GoertzelGroup(bandIndices: indices, coefficient: coefficient, cosOmega: cosOmega)
        }
    }

    private func fall(dt: Float, now: CFTimeInterval) {
        for i in 0..<Self.bandCount {
            update(band: i, target: 0, dt: dt, now: now)
        }
    }

    /// Instant attack, a 24 dB/s fall; peaks hold half a second, then fall.
    private func update(band i: Int, target: Float, dt: Float, now: CFTimeInterval) {
        var level = max(target, levels[i] - Self.fallPerSecond * dt)
        if level < 0.001 { level = 0 }
        levels[i] = level
        var peak = peaks[i]
        if level >= peak {
            peak = level
            peakHeldUntil[i] = now + Self.peakHold
        } else if now > peakHeldUntil[i] {
            peak = max(level, peak - Self.peakFallPerSecond * dt)
        }
        if peak < 0.001 { peak = 0 }
        peaks[i] = peak
    }

    /// Publishes one frame, unless everything is at rest at zero and was already published so.
    private func publish() {
        if frame.levels == levels, frame.peaks == peaks {
            return
        }
        frame = SpectrumFrame(levels: levels, peaks: peaks, tick: frame.tick &+ 1)
    }

    /// Band edges sit at the geometric midpoints between centres (a quarter octave apart).
    private static func makeBands(sampleRate: Double, fftSize: Int) -> [Band] {
        let half = fftSize / 2
        let binHz = sampleRate / Double(fftSize)
        return (0..<bandCount).map { i in
            let centre = 31.25 * pow(2, 10 * (Double(i) + 0.5) / Double(bandCount) - 0.5)
            let lowEdge = centre * pow(2, -5.0 / Double(bandCount))
            let highEdge = centre * pow(2, 5.0 / Double(bandCount))
            // In bin units: bin k covers [k - 0.5, k + 0.5).
            let low = max(lowEdge / binHz, 0.5)
            let high = min(highEdge / binHz, Double(half) - 0.5)
            let position = centre / binHz
            let valid = position >= 1 && position < Double(half - 1)
            let omega = 2 * Double.pi * centre / sampleRate
            guard valid else {
                return Band(
                    wide: false, firstBin: 1, lastBin: 1, firstWeight: 0, lastWeight: 0, position: 1,
                    goertzelCoefficient: 0, cosOmega: 1, valid: false
                )
            }
            if high - low >= 4 {
                let first = Int((low + 0.5).rounded(.down))
                let last = Int((high + 0.5).rounded(.down))
                let firstWeight = Float(Double(first) + 0.5 - low)
                let lastWeight = Float(high - (Double(last) - 0.5))
                return Band(
                    wide: true, firstBin: max(first, 1), lastBin: min(last, half - 1),
                    firstWeight: firstWeight, lastWeight: lastWeight, position: Float(position),
                    goertzelCoefficient: 0, cosOmega: 1, valid: true
                )
            }
            return Band(
                wide: false, firstBin: 1, lastBin: 1, firstWeight: 0, lastWeight: 0,
                position: Float(position), goertzelCoefficient: 2 * cos(omega), cosOmega: cos(omega), valid: true
            )
        }
    }
}
