import Foundation
import Synchronization

/// Everything the processor needs to build its filter chains.
public struct EQConfiguration: Equatable, Sendable {
    public var sampleRate: Double
    public var bands: [Double]
    public var leftGainsDB: [Double]
    public var rightGainsDB: [Double]
    public var preampDB: Double
    public var limiterEnabled: Bool
    public var bypass: Bool

    public init(sampleRate: Double, bands: [Double], leftGainsDB: [Double], rightGainsDB: [Double],
                preampDB: Double, limiterEnabled: Bool, bypass: Bool) {
        self.sampleRate = sampleRate
        self.bands = bands
        self.leftGainsDB = leftGainsDB
        self.rightGainsDB = rightGainsDB
        self.preampDB = preampDB
        self.limiterEnabled = limiterEnabled
        self.bypass = bypass
    }
}

/// Decaying peak meters. Peaks are dBFS with a -120 floor; `limiterReductionDB` is the gain reduction the
/// limiter applied (>= 0, 0 when idle).
public struct EQMeters: Sendable {
    public var inputPeakDB: Float
    public var outputPeakDB: Float
    public var limiterReductionDB: Float

    public init(inputPeakDB: Float = -120, outputPeakDB: Float = -120, limiterReductionDB: Float = 0) {
        self.inputPeakDB = inputPeakDB
        self.outputPeakDB = outputPeakDB
        self.limiterReductionDB = limiterReductionDB
    }
}

/// Real-time stereo EQ: preamp -> per-ear biquad cascade -> stereo-linked peak limiter -> hard clip.
///
/// Threading model
/// - `configure` runs on a non-real-time thread, designs the filters and publishes them through a
///   lock-free triple buffer (three preallocated parameter slots and one atomic word).
/// - `process` runs on the audio thread. It never allocates, locks or touches reference-counted objects:
///   all of its state lives in raw preallocated memory.
///
/// Click-free updates
/// - The audio thread owns two filter chains. When a new configuration arrives it copies it into the idle
///   chain, copies the running chain's filter state into it (state is kept per band, so the new filters
///   start from the signal history the old ones had) and then runs both chains for 20 ms, cross-fading
///   with a smoothstep ramp. Both chains see the same input, so the cross-fade is level-neutral. Preamp,
///   bypass and EQ changes all go through the same mechanism (bypass is a chain with no sections and unity
///   gain). Configurations that arrive mid-fade are held and the newest one is applied when the fade ends.
/// - The limiter sits after the cross-fade and keeps its gain across changes. Disabling it lets the gain
///   relax to unity over the release time instead of switching off instantly.
public final class StereoEQProcessor: @unchecked Sendable {
    // MARK: Constants

    /// Most bands (and so filters per ear) the processor handles; extra bands are ignored.
    static let maxSections = 32
    static let crossfadeSeconds = 0.020
    /// -1 dBFS.
    static let limiterThreshold = 0.8912509381337456
    static let limiterReleaseSeconds = 0.080
    static let meterFloorDB: Float = -120
    static let meterDecayDBPerSecond: Float = 40
    static let defaultSampleRate = 48_000.0
    private static let dirtyBit = 4

    // MARK: Storage layout (all preallocated; plain-old-data so the audio thread never retains or releases)

    /// One published configuration, written by `configure` and read by the audio thread.
    private struct ParamSlot {
        var sampleRate: Double
        var preamp: Double
        var limiterEnabled: Bool
        var countL: Int
        var countR: Int
        var idxL: UnsafeMutablePointer<Int32>
        var idxR: UnsafeMutablePointer<Int32>
        var coefL: UnsafeMutablePointer<Double>
        var coefR: UnsafeMutablePointer<Double>
    }

    /// A running filter chain. Coefficients are compact (active sections only, 5 doubles each); `idx`
    /// gives each section's band number, which selects its 2-double state slot.
    private struct Chain {
        var gain: Double
        var countL: Int
        var countR: Int
        var idxL: UnsafeMutablePointer<Int32>
        var idxR: UnsafeMutablePointer<Int32>
        var coefL: UnsafeMutablePointer<Double>
        var coefR: UnsafeMutablePointer<Double>
        var stateL: UnsafeMutablePointer<Double>
        var stateR: UnsafeMutablePointer<Double>
    }

    /// Audio-thread state.
    private struct RealtimeState {
        var configured = false
        var cur = 0
        var fading = false
        var fadePos = 0
        var fadeLen = 1
        var readSlot = 2
        var sampleRate = StereoEQProcessor.defaultSampleRate
        var limiterEnabled = false
        var limiterGain = 1.0
        var releaseCoef = 0.0
        var meterIn = StereoEQProcessor.meterFloorDB
        var meterOut = StereoEQProcessor.meterFloorDB
        var meterReduction: Float = 0
    }

    private let maxFrames: Int
    private let slots: UnsafeMutablePointer<ParamSlot>
    private let chains: UnsafeMutablePointer<Chain>
    private let rt: UnsafeMutablePointer<RealtimeState>
    private let scratchAL: UnsafeMutablePointer<Double>
    private let scratchAR: UnsafeMutablePointer<Double>
    private let scratchBL: UnsafeMutablePointer<Double>
    private let scratchBR: UnsafeMutablePointer<Double>

    // Triple buffer: slot index in the low two bits, `dirtyBit` set when it holds an unconsumed update.
    // The producer owns `writeSlot`, the audio thread owns `rt.readSlot`, `middle` holds the third one.
    private let middle = Atomic<Int>(1)
    private var writeSlot = 0
    private let configLock = NSLock()

    private let resetRequested = Atomic<Bool>(false)
    private let meterInBits = Atomic<UInt32>(StereoEQProcessor.meterFloorDB.bitPattern)
    private let meterOutBits = Atomic<UInt32>(StereoEQProcessor.meterFloorDB.bitPattern)
    private let meterReductionBits = Atomic<UInt32>(Float(0).bitPattern)

    // MARK: Lifecycle

    public init(maxFramesPerBuffer: Int = 8192) {
        let frames = max(maxFramesPerBuffer, 1)
        maxFrames = frames
        let sections = Self.maxSections

        func zeroed<T>(_ value: T, _ count: Int) -> UnsafeMutablePointer<T> {
            let p = UnsafeMutablePointer<T>.allocate(capacity: count)
            p.initialize(repeating: value, count: count)
            return p
        }

        slots = UnsafeMutablePointer<ParamSlot>.allocate(capacity: 3)
        for i in 0..<3 {
            (slots + i).initialize(to: ParamSlot(
                sampleRate: Self.defaultSampleRate, preamp: 1, limiterEnabled: false, countL: 0, countR: 0,
                idxL: zeroed(Int32(0), sections), idxR: zeroed(Int32(0), sections),
                coefL: zeroed(0.0, sections * 5), coefR: zeroed(0.0, sections * 5)))
        }
        chains = UnsafeMutablePointer<Chain>.allocate(capacity: 2)
        for i in 0..<2 {
            (chains + i).initialize(to: Chain(
                gain: 1, countL: 0, countR: 0,
                idxL: zeroed(Int32(0), sections), idxR: zeroed(Int32(0), sections),
                coefL: zeroed(0.0, sections * 5), coefR: zeroed(0.0, sections * 5),
                stateL: zeroed(0.0, sections * 2), stateR: zeroed(0.0, sections * 2)))
        }
        rt = UnsafeMutablePointer<RealtimeState>.allocate(capacity: 1)
        rt.initialize(to: RealtimeState())
        scratchAL = zeroed(0.0, frames)
        scratchAR = zeroed(0.0, frames)
        scratchBL = zeroed(0.0, frames)
        scratchBR = zeroed(0.0, frames)
    }

    deinit {
        for i in 0..<3 {
            let s = slots[i]
            s.idxL.deallocate(); s.idxR.deallocate(); s.coefL.deallocate(); s.coefR.deallocate()
        }
        for i in 0..<2 {
            let c = chains[i]
            c.idxL.deallocate(); c.idxR.deallocate(); c.coefL.deallocate(); c.coefR.deallocate()
            c.stateL.deallocate(); c.stateR.deallocate()
        }
        slots.deallocate()
        chains.deallocate()
        rt.deallocate()
        scratchAL.deallocate(); scratchAR.deallocate(); scratchBL.deallocate(); scratchBR.deallocate()
    }

    // MARK: Control side

    /// Designs the filters for `config` and hands them to the audio thread. Safe to call at any rate and
    /// concurrently with `process`; if several updates arrive before the audio thread looks, the newest wins.
    public func configure(_ config: EQConfiguration) {
        configLock.lock()
        defer { configLock.unlock() }

        let sampleRate = config.sampleRate.isFinite && config.sampleRate >= 1000 ? config.sampleRate : Self.defaultSampleRate
        let n = min(config.bands.count, config.leftGainsDB.count, config.rightGainsDB.count, Self.maxSections)
        let bands = Array(config.bands.prefix(n))
        var left: [EQDesigner.Section] = []
        var right: [EQDesigner.Section] = []
        if !config.bypass {
            left = EQDesigner.designSections(bandFrequencies: bands, targetGainsDB: Array(config.leftGainsDB.prefix(n)), sampleRate: sampleRate)
            right = EQDesigner.designSections(bandFrequencies: bands, targetGainsDB: Array(config.rightGainsDB.prefix(n)), sampleRate: sampleRate)
        }
        let preampDB = config.preampDB.isFinite ? min(max(config.preampDB, -80), 40) : 0

        let slot = slots + writeSlot
        slot.pointee.sampleRate = sampleRate
        slot.pointee.preamp = config.bypass ? 1 : pow(10, preampDB / 20)
        slot.pointee.limiterEnabled = config.limiterEnabled && !config.bypass
        slot.pointee.countL = Self.store(left, idx: slot.pointee.idxL, coef: slot.pointee.coefL)
        slot.pointee.countR = Self.store(right, idx: slot.pointee.idxR, coef: slot.pointee.coefR)

        let previous = middle.exchange(writeSlot | Self.dirtyBit, ordering: .acquiringAndReleasing)
        writeSlot = previous & 3
    }

    /// Clears filter state, limiter state and meters. Call while audio is stopped; the state itself is
    /// cleared by the audio thread at the start of the next `process` call.
    public func resetState() {
        resetRequested.store(true, ordering: .releasing)
        meterInBits.store(Self.meterFloorDB.bitPattern, ordering: .relaxed)
        meterOutBits.store(Self.meterFloorDB.bitPattern, ordering: .relaxed)
        meterReductionBits.store(Float(0).bitPattern, ordering: .relaxed)
    }

    public var meters: EQMeters {
        EQMeters(inputPeakDB: Float(bitPattern: meterInBits.load(ordering: .relaxed)),
                 outputPeakDB: Float(bitPattern: meterOutBits.load(ordering: .relaxed)),
                 limiterReductionDB: Float(bitPattern: meterReductionBits.load(ordering: .relaxed)))
    }

    private static func store(_ sections: [EQDesigner.Section], idx: UnsafeMutablePointer<Int32>,
                              coef: UnsafeMutablePointer<Double>) -> Int {
        let count = min(sections.count, maxSections)
        for k in 0..<count {
            let c = sections[k].coefficients
            idx[k] = Int32(sections[k].bandIndex)
            coef[k * 5] = c.b0
            coef[k * 5 + 1] = c.b1
            coef[k * 5 + 2] = c.b2
            coef[k * 5 + 3] = c.a1
            coef[k * 5 + 4] = c.a2
        }
        return count
    }

    // MARK: Audio thread

    /// Processes `frameCount` frames in place. Real-time safe.
    public func process(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frameCount: Int) {
        guard frameCount > 0 else { return }
        if resetRequested.load(ordering: .acquiring), resetRequested.exchange(false, ordering: .acquiringAndReleasing) {
            applyReset()
        }
        let rt = self.rt
        var offset = 0
        while offset < frameCount {
            if !rt.pointee.fading { pollConfiguration() }
            var n = min(frameCount - offset, maxFrames)
            if rt.pointee.fading { n = min(n, rt.pointee.fadeLen - rt.pointee.fadePos) }
            processChunk(left + offset, right + offset, n)
            offset += n
        }
    }

    /// Takes the newest published configuration, if any, and starts fading to it.
    private func pollConfiguration() {
        guard middle.load(ordering: .acquiring) & Self.dirtyBit != 0 else { return }
        let rt = self.rt
        let taken = middle.exchange(rt.pointee.readSlot, ordering: .acquiringAndReleasing) & 3
        rt.pointee.readSlot = taken
        beginTransition(to: slots + taken)
    }

    /// Loads `slot` into the idle chain and starts the cross-fade from the running chain.
    private func beginTransition(to slot: UnsafeMutablePointer<ParamSlot>) {
        let rt = self.rt
        let from = chains + rt.pointee.cur
        let to = chains + (1 - rt.pointee.cur)
        let s = slot.pointee

        to.pointee.gain = s.preamp
        to.pointee.countL = s.countL
        to.pointee.countR = s.countR
        to.pointee.idxL.update(from: s.idxL, count: s.countL)
        to.pointee.idxR.update(from: s.idxR, count: s.countR)
        to.pointee.coefL.update(from: s.coefL, count: s.countL * 5)
        to.pointee.coefR.update(from: s.coefR, count: s.countR * 5)
        Self.inheritState(into: to.pointee.stateL, from: from.pointee.stateL, idx: s.idxL, count: s.countL)
        Self.inheritState(into: to.pointee.stateR, from: from.pointee.stateR, idx: s.idxR, count: s.countR)

        rt.pointee.configured = true
        rt.pointee.fading = true
        rt.pointee.fadePos = 0
        rt.pointee.fadeLen = max(1, Int((Self.crossfadeSeconds * s.sampleRate).rounded()))
        rt.pointee.sampleRate = s.sampleRate
        rt.pointee.limiterEnabled = s.limiterEnabled
        rt.pointee.releaseCoef = exp(-1 / (Self.limiterReleaseSeconds * s.sampleRate))
    }

    /// The incoming chain starts with the running chain's state for every band it uses and zero elsewhere.
    private static func inheritState(into dst: UnsafeMutablePointer<Double>, from src: UnsafeMutablePointer<Double>,
                                     idx: UnsafeMutablePointer<Int32>, count: Int) {
        dst.update(repeating: 0, count: maxSections * 2)
        for k in 0..<count {
            let b = Int(idx[k]) * 2
            dst[b] = src[b]
            dst[b + 1] = src[b + 1]
        }
    }

    private func applyReset() {
        let rt = self.rt
        for i in 0..<2 { clearState(chains + i) }
        rt.pointee.limiterGain = 1
        rt.pointee.meterIn = Self.meterFloorDB
        rt.pointee.meterOut = Self.meterFloorDB
        rt.pointee.meterReduction = 0
        if rt.pointee.fading { finishFade() }
    }

    private func clearState(_ chain: UnsafeMutablePointer<Chain>) {
        chain.pointee.stateL.update(repeating: 0, count: Self.maxSections * 2)
        chain.pointee.stateR.update(repeating: 0, count: Self.maxSections * 2)
    }

    private func finishFade() {
        let rt = self.rt
        rt.pointee.cur = 1 - rt.pointee.cur
        rt.pointee.fading = false
        rt.pointee.fadePos = 0
    }

    /// One chunk of at most `maxFrames` frames that does not straddle the end of a cross-fade.
    private func processChunk(_ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>, _ n: Int) {
        let rt = self.rt

        var inPeak: Float = 0
        for i in 0..<n {
            let a = abs(left[i])
            if a > inPeak { inPeak = a }
            let b = abs(right[i])
            if b > inPeak { inPeak = b }
        }

        // Nothing configured yet: audio passes through untouched.
        guard rt.pointee.configured else {
            updateMeters(inPeak: inPeak, outPeak: inPeak, minGain: 1, frames: n)
            return
        }

        // 1. Preamp + filter cascade (in Double), for the running chain and, while fading, the new one.
        let running = chains + rt.pointee.cur
        Self.runChain(running, left, right, n, scratchAL, scratchAR)
        if rt.pointee.fading {
            Self.runChain(chains + (1 - rt.pointee.cur), left, right, n, scratchBL, scratchBR)
            let pos = rt.pointee.fadePos
            let invLength = 1 / Double(rt.pointee.fadeLen)
            let aL = scratchAL, aR = scratchAR, bL = scratchBL, bR = scratchBR
            for i in 0..<n {
                let t = Double(pos + i + 1) * invLength
                let w = t * t * (3 - 2 * t)
                left[i] = Float(aL[i] + w * (bL[i] - aL[i]))
                right[i] = Float(aR[i] + w * (bR[i] - aR[i]))
            }
        } else {
            let aL = scratchAL, aR = scratchAR
            for i in 0..<n {
                left[i] = Float(aL[i])
                right[i] = Float(aR[i])
            }
        }

        // 2. Stereo-linked peak limiter: instant attack, exponential release. When disabled the gain
        //    still relaxes towards unity so switching it off does not step the level.
        var gain = rt.pointee.limiterGain
        var minGain = 1.0
        if rt.pointee.limiterEnabled || gain < 1 {
            let enabled = rt.pointee.limiterEnabled
            let threshold = Self.limiterThreshold
            let release = rt.pointee.releaseCoef
            for i in 0..<n {
                let l = Double(left[i])
                let r = Double(right[i])
                gain = 1 - (1 - gain) * release
                if enabled {
                    let peak = max(abs(l), abs(r))
                    if peak > threshold {
                        let needed = threshold / peak
                        if needed < gain { gain = needed }
                    }
                }
                if gain < minGain { minGain = gain }
                left[i] = Float(l * gain)
                right[i] = Float(r * gain)
            }
            rt.pointee.limiterGain = gain
        }

        // 3. Hard clip, with a guard against non-finite samples.
        var outPeak: Float = 0
        var bad = false
        for i in 0..<n {
            let l = left[i]
            let r = right[i]
            if !(l.isFinite && r.isFinite) {
                bad = true
                break
            }
            let cl = min(max(l, -1), 1)
            let cr = min(max(r, -1), 1)
            left[i] = cl
            right[i] = cr
            let p = max(abs(cl), abs(cr))
            if p > outPeak { outPeak = p }
        }
        if bad {
            left.update(repeating: 0, count: n)
            right.update(repeating: 0, count: n)
            clearState(chains)
            clearState(chains + 1)
            rt.pointee.limiterGain = 1
            outPeak = 0
            minGain = 1
        }

        updateMeters(inPeak: inPeak, outPeak: outPeak, minGain: minGain, frames: n)

        if rt.pointee.fading {
            rt.pointee.fadePos += n
            if bad || rt.pointee.fadePos >= rt.pointee.fadeLen { finishFade() }
        }
    }

    /// Preamp then the biquad cascade for both channels, written to `outL`/`outR` as Double.
    private static func runChain(_ chain: UnsafeMutablePointer<Chain>, _ inL: UnsafePointer<Float>, _ inR: UnsafePointer<Float>,
                                 _ n: Int, _ outL: UnsafeMutablePointer<Double>, _ outR: UnsafeMutablePointer<Double>) {
        let c = chain.pointee
        runChannel(input: inL, output: outL, n: n, gain: c.gain, count: c.countL, idx: c.idxL, coef: c.coefL, state: c.stateL)
        runChannel(input: inR, output: outR, n: n, gain: c.gain, count: c.countR, idx: c.idxR, coef: c.coefR, state: c.stateR)
    }

    private static func runChannel(input: UnsafePointer<Float>, output: UnsafeMutablePointer<Double>, n: Int, gain: Double,
                                   count: Int, idx: UnsafePointer<Int32>, coef: UnsafePointer<Double>,
                                   state: UnsafeMutablePointer<Double>) {
        for i in 0..<n { output[i] = Double(input[i]) * gain }
        for k in 0..<count {
            let c = coef + k * 5
            let b0 = c[0], b1 = c[1], b2 = c[2], a1 = c[3], a2 = c[4]
            let st = state + Int(idx[k]) * 2
            var s1 = st[0]
            var s2 = st[1]
            // Transposed Direct Form II.
            for i in 0..<n {
                let x = output[i]
                let y = b0 * x + s1
                s1 = b1 * x - a1 * y + s2
                s2 = b2 * x - a2 * y
                output[i] = y
            }
            // Flush denormal-range residue so decaying tails never hit slow arithmetic.
            if abs(s1) < 1e-30 { s1 = 0 }
            if abs(s2) < 1e-30 { s2 = 0 }
            st[0] = s1
            st[1] = s2
        }
    }

    private func updateMeters(inPeak: Float, outPeak: Float, minGain: Double, frames: Int) {
        let rt = self.rt
        let decay = Self.meterDecayDBPerSecond * Float(Double(frames) / rt.pointee.sampleRate)
        rt.pointee.meterIn = max(Self.peakDB(inPeak), rt.pointee.meterIn - decay, Self.meterFloorDB)
        rt.pointee.meterOut = max(Self.peakDB(outPeak), rt.pointee.meterOut - decay, Self.meterFloorDB)
        let reduction = minGain < 1 ? Float(-20 * log10(max(minGain, 1e-6))) : 0
        rt.pointee.meterReduction = max(reduction, rt.pointee.meterReduction - decay, 0)
        meterInBits.store(rt.pointee.meterIn.bitPattern, ordering: .relaxed)
        meterOutBits.store(rt.pointee.meterOut.bitPattern, ordering: .relaxed)
        meterReductionBits.store(rt.pointee.meterReduction.bitPattern, ordering: .relaxed)
    }

    private static func peakDB(_ peak: Float) -> Float {
        peak > 1e-6 ? min(20 * log10(peak), 60) : meterFloorDB
    }
}
