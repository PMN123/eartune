import Foundation
import Synchronization

// MARK: - Levels and helpers

/// Pure DSP for the hearing-test and centering signals. Nothing in here touches audio hardware.
public enum TestSignals {
    /// Hard ceiling for anything the player emits: peak dBFS for tones, RMS dBFS for noise.
    public static let maxLevelDBFS: Double = -12

    /// Linear amplitude for a dBFS value. `-infinity` (and NaN) map to exactly 0.
    public static func amplitude(fromDBFS db: Double) -> Double {
        guard db.isFinite else { return db == .infinity ? 1 : 0 }
        return pow(10, db / 20)
    }

    public static func dBFS(fromAmplitude amplitude: Double) -> Double {
        amplitude > 0 ? 20 * log10(amplitude) : -.infinity
    }

    /// Applies the safety ceiling. NaN becomes silence.
    public static func clampedLevel(_ db: Double) -> Double {
        db.isNaN ? -.infinity : min(db, maxLevelDBFS)
    }

    // Tone: 225 ms on / 225 ms off, 25 ms raised-cosine ramps.
    public static let tonePulse = PulseShape(onSeconds: 0.225, offSeconds: 0.225, rampSeconds: 0.025)
    // Noise: 500 ms on / 150 ms off, 20 ms ramps.
    public static let noisePulse = PulseShape(onSeconds: 0.5, offSeconds: 0.15, rampSeconds: 0.02)

    public static let warbleRateHz: Double = 8
    public static let warbleDeviation: Double = 0.05
    public static let noiseBandwidthOctaves: Double = 1.0 / 3.0
    /// Noise is generated at unit RMS and hard-limited at this many sigma, so peaks stay below
    /// 3.5 x RMS (about 11 dB crest) and can never clip the converter at the -12 dBFS ceiling.
    public static let noiseCrestLimit: Double = 3.5
}

/// A stereo block of Float samples (non-interleaved).
public struct StereoTestBuffer: Sendable {
    public var left: [Float]
    public var right: [Float]
    public var sampleRate: Double
    public init(left: [Float], right: [Float], sampleRate: Double) {
        self.left = left
        self.right = right
        self.sampleRate = sampleRate
    }
}

// MARK: - Pulse envelope

/// On/off timing with raised-cosine ramps inside the "on" part.
public struct PulseShape: Equatable, Sendable {
    public var onSeconds: Double
    public var offSeconds: Double
    public var rampSeconds: Double
    public init(onSeconds: Double, offSeconds: Double, rampSeconds: Double) {
        self.onSeconds = onSeconds
        self.offSeconds = offSeconds
        self.rampSeconds = rampSeconds
    }
    public var periodSeconds: Double { onSeconds + offSeconds }
}

/// Sample-counting pulse envelope (no drift, no allocation). Gain is exactly 0 outside the on-window and
/// at its first sample, and exactly 1 on the plateau.
public struct PulseClock: Sendable {
    public let onSamples: Int
    public let periodSamples: Int
    public let rampSamples: Int
    public private(set) var position: Int = 0

    public init(shape: PulseShape, sampleRate: Double) {
        onSamples = max(2, Int((shape.onSeconds * sampleRate).rounded()))
        periodSamples = max(onSamples + 1, Int((shape.periodSeconds * sampleRate).rounded()))
        rampSamples = max(1, min(Int((shape.rampSeconds * sampleRate).rounded()), onSamples / 2))
    }

    /// Envelope gain at sample `p` of the period.
    public func gain(atSample p: Int) -> Double {
        if p < 0 || p >= onSamples { return 0 }
        if p < rampSamples {
            return 0.5 * (1 - cos(Double.pi * Double(p) / Double(rampSamples)))
        }
        if p > onSamples - rampSamples {
            return 0.5 * (1 - cos(Double.pi * Double(onSamples - p) / Double(rampSamples)))
        }
        return 1
    }

    public mutating func next() -> Double {
        let g = gain(atSample: position)
        position += 1
        if position >= periodSamples { position = 0 }
        return g
    }
}

// MARK: - Warble oscillator

/// Sine carrier with sinusoidal FM (+-5% at 8 Hz by default). Phase is accumulated, so it is continuous
/// across blocks and across modulation cycles. Output has unit amplitude.
public struct WarbleOscillator: Sendable {
    public var frequency: Double
    public var sampleRate: Double
    public var warbleRate: Double
    public var deviation: Double
    private var phase: Double = 0
    private var modPhase: Double = 0

    public init(frequency: Double, sampleRate: Double,
                warbleRate: Double = TestSignals.warbleRateHz,
                deviation: Double = TestSignals.warbleDeviation) {
        self.frequency = frequency
        self.sampleRate = sampleRate
        self.warbleRate = warbleRate
        self.deviation = deviation
    }

    public mutating func next() -> Double {
        let out = sin(phase)
        let inst = frequency * (1 + deviation * sin(modPhase))
        phase += 2 * Double.pi * inst / sampleRate
        if phase >= 2 * Double.pi { phase -= 2 * Double.pi }
        modPhase += 2 * Double.pi * warbleRate / sampleRate
        if modPhase >= 2 * Double.pi { modPhase -= 2 * Double.pi }
        return out
    }
}

// MARK: - Narrowband noise

public struct TestNoiseRNG: RandomNumberGenerator, Sendable {
    private var state: UInt64
    public init(seed: UInt64) { state = seed }

    public mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// Uniform in [0, 1).
    public mutating func nextUnit() -> Double {
        Double(next() >> 11) * (1.0 / 9_007_199_254_740_992.0)
    }
}

/// Two identical RBJ constant-0-dB-peak bandpass biquads in cascade, plus the gain that makes white noise of
/// unit variance come out at unit RMS. The gain comes from the cascade's impulse-response energy, so the level
/// is the same for every band and sample rate (63 Hz included) without having to measure the noise.
///
/// Each stage is `y = b0 x + z1; z1 = z2 - a1 y; z2 = -b0 x - a2 y` (the BPF has b1 = 0, b2 = -b0).
public struct NoiseBandpassDesign: Equatable, Sendable {
    public var b0: Double
    public var a1: Double
    public var a2: Double
    public var normalization: Double

    /// -3 dB bandwidth of two cascaded identical 2nd-order bandpasses is sqrt(sqrt(2) - 1) = 0.6436 times
    /// the single-stage bandwidth. Each stage is widened by that factor so the cascade is `bandwidthOctaves` wide.
    static let cascadeBandwidthFactor = (2.0.squareRoot() - 1).squareRoot()

    public static let identity = NoiseBandpassDesign(b0: 1, a1: 0, a2: 0, normalization: 1)

    public init(b0: Double, a1: Double, a2: Double, normalization: Double) {
        self.b0 = b0
        self.a1 = a1
        self.a2 = a2
        self.normalization = normalization
    }

    public init(centerFrequency: Double, sampleRate: Double,
                bandwidthOctaves: Double = TestSignals.noiseBandwidthOctaves) {
        let f0 = min(max(centerFrequency, 10), sampleRate * 0.45)
        let w0 = 2 * Double.pi * f0 / sampleRate
        let stageBW = bandwidthOctaves / Self.cascadeBandwidthFactor
        let alpha = sin(w0) * sinh(log(2.0) / 2 * stageBW * w0 / sin(w0))
        let a0 = 1 + alpha
        b0 = alpha / a0
        a1 = -2 * cos(w0) / a0
        a2 = (1 - alpha) / a0
        normalization = 1

        // Energy of the cascade's impulse response = output variance for unit-variance white input.
        var z1a = 0.0, z2a = 0.0, z1b = 0.0, z2b = 0.0
        var energy = 0.0
        var n = 0
        let limit = Int(sampleRate * 8)
        while n < limit {
            var blockEnergy = 0.0
            for _ in 0..<1024 {
                let x = n == 0 ? 1.0 : 0.0
                let ya = b0 * x + z1a
                z1a = z2a - a1 * ya
                z2a = -b0 * x - a2 * ya
                let yb = b0 * ya + z1b
                z1b = z2b - a1 * yb
                z2b = -b0 * ya - a2 * yb
                blockEnergy += yb * yb
                n += 1
            }
            energy += blockEnergy
            if n >= 4096 && blockEnergy <= energy * 1e-12 { break }
        }
        normalization = energy > 0 ? 1 / energy.squareRoot() : 1
    }
}

/// Continuous bandpass-filtered noise at unit RMS. One instance yields ONE stream; feed the same sample to
/// both ears for a coherent (centred) image.
public struct NarrowbandNoiseSource: Sendable {
    private var rng: TestNoiseRNG
    private let design: NoiseBandpassDesign
    private var za1 = 0.0, za2 = 0.0, zb1 = 0.0, zb2 = 0.0

    public init(design: NoiseBandpassDesign, seed: UInt64, warmupSamples: Int = 0) {
        self.design = design
        self.rng = TestNoiseRNG(seed: seed)
        for _ in 0..<max(0, warmupSamples) { _ = next() }
    }

    public mutating func next() -> Double {
        // Uniform on [-1, 1) scaled by sqrt(3) has unit variance.
        let x = (rng.nextUnit() * 2 - 1) * 1.7320508075688772
        let ya = design.b0 * x + za1
        za1 = za2 - design.a1 * ya
        za2 = -design.b0 * x - design.a2 * ya
        let yb = design.b0 * ya + zb1
        zb1 = zb2 - design.a1 * yb
        zb2 = -design.b0 * ya - design.a2 * yb
        let o = yb * design.normalization
        let c = TestSignals.noiseCrestLimit
        return min(max(o, -c), c)
    }
}

// MARK: - Offline generators (used by tests and previews; the renderer uses the same building blocks)

extension TestSignals {
    /// Pulsed warble tone in one ear; the other channel is exactly zero. `levelDBFS` is peak amplitude.
    public static func warbleTone(frequency: Double, ear: Ear, levelDBFS: Double,
                                  duration: Double, sampleRate: Double) -> StereoTestBuffer {
        let n = Int(duration * sampleRate)
        var osc = WarbleOscillator(frequency: frequency, sampleRate: sampleRate)
        var pulse = PulseClock(shape: tonePulse, sampleRate: sampleRate)
        let amp = amplitude(fromDBFS: levelDBFS)
        var active = [Float](repeating: 0, count: n)
        for i in 0..<n {
            active[i] = Float(osc.next() * pulse.next() * amp)
        }
        let silent = [Float](repeating: 0, count: n)
        return StereoTestBuffer(left: ear == .left ? active : silent,
                                right: ear == .right ? active : silent,
                                sampleRate: sampleRate)
    }

    /// Continuous (un-pulsed) narrowband noise at the given RMS dBFS.
    public static func narrowbandNoise(centerFrequency: Double, levelDBFS: Double, duration: Double,
                                       sampleRate: Double, seed: UInt64 = 1) -> [Float] {
        let design = NoiseBandpassDesign(centerFrequency: centerFrequency, sampleRate: sampleRate)
        var src = NarrowbandNoiseSource(design: design, seed: seed, warmupSamples: Int(sampleRate * 0.2))
        let amp = amplitude(fromDBFS: levelDBFS)
        return (0..<Int(duration * sampleRate)).map { _ in Float(src.next() * amp) }
    }

    /// Pulsed coherent noise: the same samples go to both ears, scaled by each ear's level (RMS dBFS).
    public static func pulsedNoise(centerFrequency: Double, leftDBFS: Double, rightDBFS: Double,
                                   duration: Double, sampleRate: Double, seed: UInt64 = 1) -> StereoTestBuffer {
        let n = Int(duration * sampleRate)
        let design = NoiseBandpassDesign(centerFrequency: centerFrequency, sampleRate: sampleRate)
        var src = NarrowbandNoiseSource(design: design, seed: seed, warmupSamples: Int(sampleRate * 0.2))
        var pulse = PulseClock(shape: noisePulse, sampleRate: sampleRate)
        let aL = amplitude(fromDBFS: leftDBFS), aR = amplitude(fromDBFS: rightDBFS)
        var l = [Float](repeating: 0, count: n)
        var r = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let s = src.next() * pulse.next()
            l[i] = Float(s * aL)
            r[i] = Float(s * aR)
        }
        return StereoTestBuffer(left: l, right: r, sampleRate: sampleRate)
    }
}

// MARK: - Lock-free parameter hand-off

struct SignalParams: Equatable {
    enum Kind: UInt64 { case silence = 0, tone = 1, noise = 2 }
    var kind: Kind = .silence
    /// Tone frequency, or noise centre frequency.
    var frequency: Double = 0
    var leftDBFS: Double = -.infinity
    var rightDBFS: Double = -.infinity
    /// Changes whenever the signal must restart (kind, frequency or ear changed). Level-only changes keep it.
    var token: UInt64 = 0
    var design: NoiseBandpassDesign = .identity
}

/// Seqlock built from sequentially-consistent atomics. Writers are serialised by the caller; the single reader
/// (the audio thread) never blocks, never allocates, and gives up after a few tries (keeping its old values).
final class SignalMailbox: @unchecked Sendable {
    private let seq = Atomic<UInt64>(0)
    private let kind = Atomic<UInt64>(0)
    private let frequency = Atomic<UInt64>(0)
    private let left = Atomic<UInt64>(0)
    private let right = Atomic<UInt64>(0)
    private let token = Atomic<UInt64>(0)
    private let b0 = Atomic<UInt64>(0)
    private let a1 = Atomic<UInt64>(0)
    private let a2 = Atomic<UInt64>(0)
    private let norm = Atomic<UInt64>(0)

    init() { publish(SignalParams()) }

    func publish(_ p: SignalParams) {
        let s = seq.load(ordering: .relaxed)
        seq.store(s &+ 1, ordering: .sequentiallyConsistent)
        kind.store(p.kind.rawValue, ordering: .sequentiallyConsistent)
        frequency.store(p.frequency.bitPattern, ordering: .sequentiallyConsistent)
        left.store(p.leftDBFS.bitPattern, ordering: .sequentiallyConsistent)
        right.store(p.rightDBFS.bitPattern, ordering: .sequentiallyConsistent)
        token.store(p.token, ordering: .sequentiallyConsistent)
        b0.store(p.design.b0.bitPattern, ordering: .sequentiallyConsistent)
        a1.store(p.design.a1.bitPattern, ordering: .sequentiallyConsistent)
        a2.store(p.design.a2.bitPattern, ordering: .sequentiallyConsistent)
        norm.store(p.design.normalization.bitPattern, ordering: .sequentiallyConsistent)
        seq.store(s &+ 2, ordering: .sequentiallyConsistent)
    }

    func read() -> SignalParams? {
        for _ in 0..<4 {
            let s1 = seq.load(ordering: .sequentiallyConsistent)
            if s1 & 1 == 1 { continue }
            var p = SignalParams()
            p.kind = SignalParams.Kind(rawValue: kind.load(ordering: .sequentiallyConsistent)) ?? .silence
            p.frequency = Double(bitPattern: frequency.load(ordering: .sequentiallyConsistent))
            p.leftDBFS = Double(bitPattern: left.load(ordering: .sequentiallyConsistent))
            p.rightDBFS = Double(bitPattern: right.load(ordering: .sequentiallyConsistent))
            p.token = token.load(ordering: .sequentiallyConsistent)
            p.design = NoiseBandpassDesign(b0: Double(bitPattern: b0.load(ordering: .sequentiallyConsistent)),
                                           a1: Double(bitPattern: a1.load(ordering: .sequentiallyConsistent)),
                                           a2: Double(bitPattern: a2.load(ordering: .sequentiallyConsistent)),
                                           normalization: Double(bitPattern: norm.load(ordering: .sequentiallyConsistent)))
            if seq.load(ordering: .sequentiallyConsistent) == s1 { return p }
        }
        return nil
    }
}

// MARK: - Real-time renderer

/// Turns the latest requested signal into stereo samples. `render` is real-time safe: no locks, no allocation,
/// parameters arrive through a seqlock, level changes are smoothed per sample, and a change of tone / band
/// fades the old signal out (15 ms) before the new one starts from the beginning of a pulse.
///
/// `setTone` / `setNoise` / `silence` may be called from any thread (one at a time is serialised internally);
/// `render` must be called from one thread at a time.
public final class TestSignalRenderer: @unchecked Sendable {
    public let sampleRate: Double

    private let mailbox = SignalMailbox()
    private let writeLock = NSLock()
    private var published = SignalParams()
    private var publishedEarMask = 0            // tone only: 1 = left, 2 = right
    private var nextToken: UInt64 = 0

    private struct State {
        var wanted = SignalParams()
        var current = SignalParams()
        var osc: WarbleOscillator
        var noise: NarrowbandNoiseSource
        var pulse: PulseClock
        var gate = 0.0
        var ampL = 0.0
        var ampR = 0.0
        var noiseSeed: UInt64
    }
    private var state: State

    private let tonePulse: PulseClock
    private let noisePulse: PulseClock
    private let levelSmoothing: Double
    private let gateStep: Double
    private let noiseWarmup: Int

    /// Largest linear amplitude any ear may be asked for (-12 dBFS).
    static let maxAmplitude = TestSignals.amplitude(fromDBFS: TestSignals.maxLevelDBFS)

    public init(sampleRate: Double, seed: UInt64 = UInt64.random(in: 1...UInt64.max)) {
        self.sampleRate = sampleRate
        let tp = PulseClock(shape: TestSignals.tonePulse, sampleRate: sampleRate)
        let np = PulseClock(shape: TestSignals.noisePulse, sampleRate: sampleRate)
        tonePulse = tp
        noisePulse = np
        levelSmoothing = 1 - exp(-1 / (0.010 * sampleRate))
        gateStep = 1 / (0.015 * sampleRate)
        noiseWarmup = Int(sampleRate * 0.2)
        state = State(osc: WarbleOscillator(frequency: 1000, sampleRate: sampleRate),
                      noise: NarrowbandNoiseSource(design: .identity, seed: seed),
                      pulse: tp,
                      noiseSeed: seed)
    }

    // MARK: Control (non-real-time)

    /// Levels as actually requested after the -12 dBFS ceiling. -infinity = that ear is off.
    public var requestedLevelsDBFS: (left: Double, right: Double) {
        writeLock.lock(); defer { writeLock.unlock() }
        return (published.leftDBFS, published.rightDBFS)
    }

    /// Pulsed warble tone in one ear only. The other channel is exactly zero.
    public func setTone(frequency: Double, ear: Ear, levelDBFS: Double) {
        let level = TestSignals.clampedLevel(levelDBFS)
        let f = min(max(frequency, 20), sampleRate * 0.45)
        let mask = ear == .left ? 1 : 2
        writeLock.lock(); defer { writeLock.unlock() }
        var p = published
        let restart = p.kind != .tone || p.frequency != f || publishedEarMask != mask
        p.kind = .tone
        p.frequency = f
        p.leftDBFS = ear == .left ? level : -.infinity
        p.rightDBFS = ear == .right ? level : -.infinity
        publishedEarMask = mask
        if restart { nextToken &+= 1; p.token = nextToken }
        published = p
        mailbox.publish(p)
    }

    /// Pulsed, coherent narrowband noise (the same samples in both ears) with a level per ear (RMS dBFS).
    public func setNoise(centerFrequency: Double, leftDBFS: Double, rightDBFS: Double) {
        let l = TestSignals.clampedLevel(leftDBFS)
        let r = TestSignals.clampedLevel(rightDBFS)
        let f = min(max(centerFrequency, 20), sampleRate * 0.45)
        writeLock.lock(); defer { writeLock.unlock() }
        var p = published
        let restart = p.kind != .noise || p.frequency != f
        if restart {
            p.design = NoiseBandpassDesign(centerFrequency: f, sampleRate: sampleRate)
            nextToken &+= 1
            p.token = nextToken
        }
        p.kind = .noise
        p.frequency = f
        p.leftDBFS = l
        p.rightDBFS = r
        publishedEarMask = 3
        published = p
        mailbox.publish(p)
    }

    public func silence() {
        writeLock.lock(); defer { writeLock.unlock() }
        var p = published
        guard p.kind != .silence else { return }
        p.kind = .silence
        p.leftDBFS = -.infinity
        p.rightDBFS = -.infinity
        publishedEarMask = 0
        nextToken &+= 1
        p.token = nextToken
        published = p
        mailbox.publish(p)
    }

    // MARK: Rendering (real-time)

    public func render(frameCount: Int, left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>) {
        var st = state
        if let p = mailbox.read() { st.wanted = p }

        // Level-only changes (same token) apply right away. While a restart is pending, the outgoing signal
        // keeps its own levels as it fades, so it can never leak into an ear that was off.
        if st.wanted.token == st.current.token {
            st.current.leftDBFS = st.wanted.leftDBFS
            st.current.rightDBFS = st.wanted.rightDBFS
        }
        // Belt and braces: even if a caller bypassed the clamp, never exceed the ceiling.
        var targetL = min(TestSignals.amplitude(fromDBFS: st.current.leftDBFS), Self.maxAmplitude)
        var targetR = min(TestSignals.amplitude(fromDBFS: st.current.rightDBFS), Self.maxAmplitude)
        let k = levelSmoothing
        let gateStep = self.gateStep

        for i in 0..<frameCount {
            if st.wanted.token != st.current.token {
                if st.gate <= 0 {
                    st.current = st.wanted
                    st.gate = 0
                    switch st.current.kind {
                    case .tone:
                        st.osc = WarbleOscillator(frequency: st.current.frequency, sampleRate: sampleRate)
                        st.pulse = tonePulse
                    case .noise:
                        st.noiseSeed = st.noiseSeed &+ 0x9E37_79B9
                        st.noise = NarrowbandNoiseSource(design: st.current.design, seed: st.noiseSeed,
                                                         warmupSamples: noiseWarmup)
                        st.pulse = noisePulse
                    case .silence:
                        break
                    }
                    targetL = min(TestSignals.amplitude(fromDBFS: st.current.leftDBFS), Self.maxAmplitude)
                    targetR = min(TestSignals.amplitude(fromDBFS: st.current.rightDBFS), Self.maxAmplitude)
                    st.ampL = targetL
                    st.ampR = targetR
                } else {
                    st.gate = max(0, st.gate - gateStep)
                }
            } else if st.current.kind != .silence {
                st.gate = min(1, st.gate + gateStep)
            }

            var x = 0.0
            switch st.current.kind {
            case .tone:
                x = st.osc.next() * st.pulse.next()
            case .noise:
                x = st.noise.next() * st.pulse.next()
            case .silence:
                break
            }
            let g = st.gate * st.gate * (3 - 2 * st.gate)   // smoothstep: no kink at either end of a fade
            x *= g

            st.ampL += (targetL - st.ampL) * k
            st.ampR += (targetR - st.ampR) * k
            if targetL == 0 && st.ampL < 1e-9 { st.ampL = 0 }
            if targetR == 0 && st.ampR < 1e-9 { st.ampR = 0 }

            left[i] = Float(x * st.ampL)
            right[i] = Float(x * st.ampR)
        }
        state = st
    }

    /// Convenience for tests and offline use (allocates; never call from an audio callback).
    public func render(frames: Int) -> StereoTestBuffer {
        var l = [Float](repeating: 0, count: frames)
        var r = [Float](repeating: 0, count: frames)
        l.withUnsafeMutableBufferPointer { lp in
            r.withUnsafeMutableBufferPointer { rp in
                guard let lb = lp.baseAddress, let rb = rp.baseAddress else { return }
                render(frameCount: frames, left: lb, right: rb)
            }
        }
        return StereoTestBuffer(left: l, right: r, sampleRate: sampleRate)
    }
}
