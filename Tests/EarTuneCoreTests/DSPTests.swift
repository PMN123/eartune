import Foundation
import XCTest
@testable import EarTuneCore

final class DSPTests: XCTestCase {
    // MARK: Helpers

    private let bands = HearingProfile.standardBands
    private let zeros = [Double](repeating: 0, count: 10)
    private let syntheticRamp: [Double] = [18, 16, 14, 12, 10, 8, 6, 4, 2, 0]
    private let alternating: [Double] = [10, -10, 10, -10, 10, -10, 10, -10, 10, -10]

    private func config(sampleRate: Double = 48_000, left: [Double]? = nil, right: [Double]? = nil, preamp: Double = 0,
                        limiter: Bool = true, bypass: Bool = false) -> EQConfiguration {
        EQConfiguration(sampleRate: sampleRate, bands: bands, leftGainsDB: left ?? zeros, rightGainsDB: right ?? zeros,
                        preampDB: preamp, limiterEnabled: limiter, bypass: bypass)
    }

    private func sine(_ frequency: Double, amplitude: Double, sampleRate: Double = 48_000, frames: Int) -> [Float] {
        (0..<frames).map { Float(amplitude * sin(2 * Double.pi * frequency * Double($0) / sampleRate)) }
    }

    /// Runs the processor over the signal in blocks. `events` reconfigure the processor exactly before the
    /// given frame (blocks are split there).
    private func run(_ p: StereoEQProcessor, left: [Float], right: [Float], block: Int = 480,
                     events: [(frame: Int, config: EQConfiguration)] = []) -> (left: [Float], right: [Float]) {
        var l = left
        var r = right
        var pending = events.sorted { $0.frame < $1.frame }[...]
        var offset = 0
        while offset < l.count {
            while let e = pending.first, e.frame <= offset {
                p.configure(e.config)
                pending = pending.dropFirst()
            }
            var n = min(block, l.count - offset)
            if let e = pending.first { n = min(n, e.frame - offset) }
            l.withUnsafeMutableBufferPointer { lp in
                r.withUnsafeMutableBufferPointer { rp in
                    p.process(left: lp.baseAddress! + offset, right: rp.baseAddress! + offset, frameCount: n)
                }
            }
            offset += n
        }
        return (l, r)
    }

    private func rms(_ x: ArraySlice<Float>) -> Double {
        sqrt(x.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(x.count))
    }

    private func maxStep(_ x: [Float]) -> Double {
        var m = 0.0
        for i in 1..<x.count { m = max(m, abs(Double(x[i]) - Double(x[i - 1]))) }
        return m
    }

    private func maxDifference(_ a: [Float], _ b: [Float]) -> Double {
        zip(a, b).reduce(0.0) { max($0, abs(Double($1.0) - Double($1.1))) }
    }

    /// Largest deviation (dB) of the cascade from the targets at the band centres.
    private func centreError(_ targets: [Double], sampleRate: Double) -> Double {
        let cascade = EQDesigner.design(bandFrequencies: bands, targetGainsDB: targets, sampleRate: sampleRate)
        return zip(bands, targets).reduce(0.0) {
            max($0, abs(EQDesigner.responseDB(cascade, frequency: $1.0, sampleRate: sampleRate) - $1.1))
        }
    }

    // MARK: Design accuracy

    func testDesignAccuracyAtBandCentres() {
        var steep = zeros
        steep[4] = 15
        steep[5] = 15
        var worstOverall = 0.0
        for sampleRate in [44_100.0, 48_000, 96_000] {
            let profiles: [(String, [Double])] = [
                ("synthetic ramp", syntheticRamp), ("flat", zeros), ("alternating", alternating),
                ("alternating inverted", alternating.map { -$0 }), ("15 dB steps", steep),
                ("all +24", [Double](repeating: 24, count: 10)), ("all -24", [Double](repeating: -24, count: 10)),
            ]
            for (name, targets) in profiles {
                let error = centreError(targets, sampleRate: sampleRate)
                worstOverall = max(worstOverall, error)
                XCTAssertLessThan(error, 0.75, "\(name) at \(sampleRate) Hz")
            }
        }
        print("DSP design: worst band-centre error for named profiles = \(worstOverall) dB")
    }

    func testDesignAccuracyForRandomProfiles() {
        // Targets in -24...+24 with adjacent steps up to 15 dB (seeded, so deterministic).
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        func next() -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(state >> 11) / Double(1 << 53)
        }
        var worst = 0.0
        for _ in 0..<60 {
            var targets: [Double] = []
            var current = next() * 48 - 24
            for _ in 0..<10 {
                targets.append(current)
                current = min(max(current + next() * 30 - 15, -24), 24)
            }
            for sampleRate in [44_100.0, 48_000, 96_000] {
                let error = centreError(targets, sampleRate: sampleRate)
                worst = max(worst, error)
                XCTAssertLessThan(error, 0.75, "targets \(targets) at \(sampleRate) Hz")
            }
        }
        print("DSP design: worst band-centre error over 180 random designs = \(worst) dB")
    }

    func testFlatTargetNeedsNoFilters() {
        XCTAssertTrue(EQDesigner.design(bandFrequencies: bands, targetGainsDB: zeros, sampleRate: 48_000).isEmpty)
        XCTAssertEqual(EQDesigner.responseDB([], frequency: 1000, sampleRate: 48_000), 0)
    }

    func testLowestBandIsAShelfSoBassBelowItIsBoosted() {
        let cascade = EQDesigner.design(bandFrequencies: bands, targetGainsDB: syntheticRamp, sampleRate: 48_000)
        for f in [20.0, 30, 45] {
            let response = EQDesigner.responseDB(cascade, frequency: f, sampleRate: 48_000)
            XCTAssertGreaterThan(response, 15, "response at \(f) Hz")
        }
    }

    func testLowSampleRatesAreFiniteAndStable() {
        for sampleRate in [8_000.0, 11_025, 16_000, 24_000, 22_050] {
            for targets in [syntheticRamp, zeros, alternating, alternating.map { -$0 }, [Double](repeating: 24, count: 10)] {
                let cascade = EQDesigner.design(bandFrequencies: bands, targetGainsDB: targets, sampleRate: sampleRate)
                for section in cascade {
                    XCTAssertTrue(section.isStable, "unstable section \(section) at \(sampleRate) Hz")
                }
                var f = 20.0
                while f < sampleRate / 2 {
                    XCTAssertTrue(EQDesigner.responseDB(cascade, frequency: f, sampleRate: sampleRate).isFinite)
                    f *= 1.1
                }
            }
        }
        // At 16 kHz and 24 kHz the bands that are representable should still be close.
        XCTAssertLessThan(centreError(syntheticRamp, sampleRate: 24_000), 0.75)
        let cascade16 = EQDesigner.design(bandFrequencies: bands, targetGainsDB: syntheticRamp, sampleRate: 16_000)
        for (f, t) in zip(bands, syntheticRamp) where f <= 6_000 {
            XCTAssertEqual(EQDesigner.responseDB(cascade16, frequency: f, sampleRate: 16_000), t, accuracy: 0.75)
        }
    }

    func testProcessorStaysSaneAtLowSampleRates() {
        for sampleRate in [16_000.0, 24_000] {
            let p = StereoEQProcessor()
            p.configure(config(sampleRate: sampleRate, left: alternating, right: syntheticRamp, preamp: -12))
            var state: UInt64 = 42
            let noise: [Float] = (0..<Int(sampleRate)).map { _ in
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                return Float(Double(state >> 11) / Double(1 << 53) - 0.5)
            }
            let out = run(p, left: noise, right: noise.reversed())
            XCTAssertTrue(out.left.allSatisfy { $0.isFinite && abs($0) <= 1 })
            XCTAssertTrue(out.right.allSatisfy { $0.isFinite && abs($0) <= 1 })
            XCTAssertGreaterThan(rms(out.right[8000...]), 0)
        }
    }


    func testDesignerToleratesUnsortedAndInvalidInput() {
        // Unsorted bands are fitted just like sorted ones.
        let order = [9, 2, 5, 0, 7, 1, 8, 3, 6, 4]
        let shuffledBands = order.map { bands[$0] }
        let shuffledTargets = order.map { syntheticRamp[$0] }
        let cascade = EQDesigner.design(bandFrequencies: shuffledBands, targetGainsDB: shuffledTargets, sampleRate: 48_000)
        for (f, t) in zip(shuffledBands, shuffledTargets) {
            XCTAssertEqual(EQDesigner.responseDB(cascade, frequency: f, sampleRate: 48_000), t, accuracy: 0.75)
        }

        // Garbage never produces NaN or unstable sections.
        let cases: [([Double], [Double], Double)] = [
            ([], [], 48_000),
            ([1000], [12], 48_000),
            ([250, 4000], [-9, 20], 44_100),
            ([0, -5, .nan, .infinity, 1000, 1000, 1000.5], [5, 5, 5, 5, .nan, 10, -10], 48_000),
            (bands, [Double](repeating: 100, count: 10), 48_000),
            (bands, [Double](repeating: -100, count: 10), 96_000),
            (bands, syntheticRamp, 0),
            (bands, syntheticRamp, .nan),
            (bands, syntheticRamp, 1_000),
        ]
        for (f, g, sr) in cases {
            let cascade = EQDesigner.design(bandFrequencies: f, targetGainsDB: g, sampleRate: sr)
            XCTAssertTrue(cascade.allSatisfy { $0.isStable }, "\(f) \(g) \(sr)")
            if sr > 0, sr.isFinite {
                XCTAssertTrue(EQDesigner.responseDB(cascade, frequency: 500, sampleRate: sr).isFinite)
            }
        }
        let single = EQDesigner.design(bandFrequencies: [1000], targetGainsDB: [12], sampleRate: 48_000)
        XCTAssertEqual(EQDesigner.responseDB(single, frequency: 1000, sampleRate: 48_000), 12, accuracy: 0.1)
    }

    func testProcessorToleratesOddConfigurations() {
        let p = StereoEQProcessor(maxFramesPerBuffer: 256)
        let input = sine(440, amplitude: 0.2, frames: 4800)
        let many = (0..<40).map { 30 * pow(2, Double($0) / 4) }
        let configs: [EQConfiguration] = [
            EQConfiguration(sampleRate: 48_000, bands: bands, leftGainsDB: [1, 2], rightGainsDB: [], preampDB: 0, limiterEnabled: true, bypass: false),
            EQConfiguration(sampleRate: .nan, bands: bands, leftGainsDB: syntheticRamp, rightGainsDB: syntheticRamp, preampDB: .nan, limiterEnabled: true, bypass: false),
            EQConfiguration(sampleRate: 48_000, bands: many, leftGainsDB: many.map { _ in 6 }, rightGainsDB: many.map { _ in -6 }, preampDB: 500, limiterEnabled: true, bypass: false),
            EQConfiguration(sampleRate: 192_000, bands: [], leftGainsDB: [], rightGainsDB: [], preampDB: -500, limiterEnabled: false, bypass: false),
        ]
        for c in configs {
            p.configure(c)
            let out = run(p, left: input, right: input)
            XCTAssertTrue(out.left.allSatisfy { $0.isFinite && abs($0) <= 1 })
            XCTAssertTrue(out.right.allSatisfy { $0.isFinite && abs($0) <= 1 })
        }
        // frameCount of zero or less is ignored.
        var x: Float = 0.25
        var y: Float = -0.25
        p.process(left: &x, right: &y, frameCount: 0)
        p.process(left: &x, right: &y, frameCount: -4)
        XCTAssertEqual(x, 0.25)
        XCTAssertEqual(y, -0.25)
    }

    // MARK: Processor

    func testPassesThroughUntilConfigured() {
        let p = StereoEQProcessor()
        let l = sine(440, amplitude: 1.5, frames: 2000)
        let r = sine(1000, amplitude: 0.3, frames: 2000)
        let out = run(p, left: l, right: r)
        XCTAssertEqual(out.left, l)
        XCTAssertEqual(out.right, r)
    }

    func testFlatConfigWithLimiterPassesLowLevelSignalUnchanged() {
        let p = StereoEQProcessor()
        p.configure(config(limiter: true))
        var state: UInt64 = 7
        let noise: [Float] = (0..<48_000).map { _ in
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Float(Double(state >> 11) / Double(1 << 53) - 0.5) * 0.2
        }
        let l = zip(sine(220, amplitude: 0.2, frames: 48_000), noise).map { $0 + $1 }
        let r = zip(sine(3500, amplitude: 0.1, frames: 48_000), noise.reversed()).map { $0 + $1 }
        let out = run(p, left: l, right: r)
        XCTAssertLessThan(maxDifference(out.left, l), 1e-5)
        XCTAssertLessThan(maxDifference(out.right, r), 1e-5)
    }

    func testRightOnlyBoostAffectsOnlyRightChannel() {
        let p = StereoEQProcessor()
        p.configure(config(right: syntheticRamp))
        let input = sine(250, amplitude: 0.05, frames: 48_000)
        let out = run(p, left: input, right: input)
        let measured = 20 * log10(rms(out.right[24_000...]) / rms(input[24_000...]))
        print("DSP processor: measured right-ear gain at 250 Hz = \(measured) dB (target 14)")
        XCTAssertEqual(measured, 14, accuracy: 1)
        XCTAssertLessThan(maxDifference(out.left, input), 1e-5)
    }

    func testBoostedBassAndTrebleMatchTargets() {
        for (frequency, target) in [(63.0, 18.0), (1000, 10), (8000, 0)] {
            let p = StereoEQProcessor()
            p.configure(config(left: syntheticRamp, right: syntheticRamp))
            let input = sine(frequency, amplitude: 0.05, frames: 48_000 * 2)
            let out = run(p, left: input, right: input)
            let measured = 20 * log10(rms(out.left[48_000...]) / rms(input[48_000...]))
            XCTAssertEqual(measured, target, accuracy: 1, "\(frequency) Hz")
        }
    }

    func testLimiterNeverExceedsFullScale() {
        let tone = sine(250, amplitude: 1.0, frames: 48_000)
        let flatBoost = [Double](repeating: 12, count: 10)
        let setups: [(String, EQConfiguration)] = [
            ("preamp +12", config(preamp: 12)),
            ("bands +12", config(left: flatBoost, right: flatBoost)),
            ("bands +12, no limiter", config(left: flatBoost, right: flatBoost, limiter: false)),
        ]
        for (name, setup) in setups {
            let p = StereoEQProcessor()
            p.configure(setup)
            let out = run(p, left: tone, right: tone, block: 512)
            let peak = (out.left + out.right).reduce(0.0) { max($0, abs(Double($1))) }
            XCTAssertLessThanOrEqual(peak, 1.0, name)
            if setup.limiterEnabled {
                XCTAssertLessThanOrEqual(peak, StereoEQProcessor.limiterThreshold + 1e-6, name)
                XCTAssertGreaterThan(p.meters.limiterReductionDB, 0, name)
            }
        }
    }

    func testLimiterCatchesASuddenBurst() {
        let p = StereoEQProcessor()
        p.configure(config(preamp: 12))
        var l = [Float](repeating: 0, count: 4800)
        l += sine(1000, amplitude: 1.0, frames: 4800)
        l += [Float](repeating: 0, count: 9600)
        let out = run(p, left: l, right: l, block: 256)
        XCTAssertLessThanOrEqual(out.left.reduce(0.0) { max($0, abs(Double($1))) }, StereoEQProcessor.limiterThreshold + 1e-6)
    }

    func testLimiterReleasesBackToUnity() {
        let p = StereoEQProcessor()
        p.configure(config(preamp: 12))
        let loud = sine(500, amplitude: 1.0, frames: 4800)
        let quiet = sine(500, amplitude: 0.01, frames: 24_000)
        let out = run(p, left: loud + quiet, right: loud + quiet)
        // +12 dB preamp, limiter fully released after ~0.5 s.
        let tail = out.left[(4800 + 20_000)...]
        let gain = 20 * log10(rms(tail) / rms((loud + quiet)[(4800 + 20_000)...]))
        XCTAssertEqual(gain, 12, accuracy: 0.1)
        XCTAssertEqual(p.meters.limiterReductionDB, 0, accuracy: 0.5)
    }

    // MARK: Click-free updates

    func testConfigChangeMidStreamHasNoDiscontinuity() {
        let sr = 48_000.0
        let amplitude = 0.1
        let input = sine(100, amplitude: amplitude, frames: 48_000 * 2)
        let bassBoost: [Double] = [12, 12, 12, 12, 12, 12, 12, 12, 12, 12]
        let sequence: [(Int, EQConfiguration)] = [
            (10_001, config(left: bassBoost, right: bassBoost)),           // flat -> +12 dB
            (30_517, config(left: bassBoost, right: bassBoost, bypass: true)), // bypass on
            (45_000, config(left: syntheticRamp, right: syntheticRamp)),              // bypass off, different curve
            (60_003, config(left: syntheticRamp, right: syntheticRamp, preamp: -6)),  // preamp only
            (70_000, config(left: syntheticRamp, right: syntheticRamp, preamp: -6, limiter: false)), // limiter toggle
            (80_000, config(left: zeros, right: bassBoost, preamp: 3)),     // asymmetric
        ]
        let p = StereoEQProcessor()
        p.configure(config())
        let out = run(p, left: input, right: input, block: 480, events: sequence.map { (frame: $0.0, config: $0.1) })
        // The largest legitimate step belongs to the loudest steady state (about +18 dB at 100 Hz).
        let natural = amplitude * 8 * 2 * Double.pi * 100 / sr
        let stepL = maxStep(out.left)
        let stepR = maxStep(out.right)
        print("DSP crossfade: max step L \(stepL) R \(stepR), natural bound \(natural)")
        XCTAssertLessThan(stepL, natural * 1.25)
        XCTAssertLessThan(stepR, natural * 1.25)
    }

    func testStepMetricWouldCatchAHardSwitch() {
        // Control for the test above: hard-switching between two processors produces a clearly larger step.
        let input = sine(100, amplitude: 0.1, frames: 4800)
        let a = StereoEQProcessor()
        a.configure(config())
        let b = StereoEQProcessor()
        b.configure(config(left: [Double](repeating: 12, count: 10), right: [Double](repeating: 12, count: 10)))
        let outA = run(a, left: input, right: input)
        let outB = run(b, left: input, right: input)
        let natural = 0.1 * 4 * 2 * Double.pi * 100 / 48_000
        let spliced = Array(outA.left[..<2410]) + Array(outB.left[2410...])
        XCTAssertGreaterThan(maxStep(spliced), natural * 2)
    }

    func testSliderDragStyleUpdatesAreSmooth() {
        // ~60 configure calls per second while a band gain sweeps.
        let amplitude = 0.1
        let input = sine(100, amplitude: amplitude, frames: 48_000)
        let events: [(frame: Int, config: EQConfiguration)] = (0..<60).map { i in
            let gain = Double(i) * 0.4
            return (frame: 800 * i + 100, config: config(left: [gain] + [Double](repeating: 0, count: 9),
                                                         right: [gain, gain] + [Double](repeating: 0, count: 8)))
        }
        let p = StereoEQProcessor()
        let out = run(p, left: input, right: input, block: 256, events: events)
        let natural = amplitude * pow(10, 24.0 / 20) * 2 * Double.pi * 100 / 48_000
        XCTAssertLessThan(maxStep(out.left), natural * 1.25)
        XCTAssertLessThan(maxStep(out.right), natural * 1.25)
        XCTAssertTrue(out.left.allSatisfy { $0.isFinite })
    }

    func testBypassEqualsInputAfterTheFade() {
        let p = StereoEQProcessor()
        p.configure(config(left: syntheticRamp, right: syntheticRamp, preamp: -12))
        // Isolate the 20 ms bypass fade from the longer release of the linked limiter.
        let input = sine(330, amplitude: 0.5, frames: 24_000)
        let bypassed = config(left: syntheticRamp, right: syntheticRamp, preamp: -12, bypass: true)
        let out = run(p, left: input, right: input, events: [(frame: 4800, config: bypassed)])
        // Fade is 20 ms (960 frames); allow the same again for the block alignment.
        XCTAssertLessThan(maxDifference(Array(out.left[6000...]), Array(input[6000...])), 1e-6)
        XCTAssertLessThan(maxDifference(Array(out.right[6000...]), Array(input[6000...])), 1e-6)
        XCTAssertEqual(p.meters.inputPeakDB, 20 * log10(0.5), accuracy: 0.5)
        XCTAssertEqual(p.meters.outputPeakDB, 20 * log10(0.5), accuracy: 0.5)
    }

    // MARK: Robustness

    func testBuffersLargerThanMaxFramesAreChunkedIdentically() {
        let setup = config(left: alternating, right: syntheticRamp, preamp: -3)
        let input = sine(200, amplitude: 0.3, frames: 5000)
        let small = StereoEQProcessor(maxFramesPerBuffer: 64)
        small.configure(setup)
        let big = StereoEQProcessor(maxFramesPerBuffer: 64)
        big.configure(setup)
        let oneCall = run(small, left: input, right: input, block: 5000)
        let manyCalls = run(big, left: input, right: input, block: 37)
        XCTAssertLessThan(maxDifference(oneCall.left, manyCalls.left), 1e-6)
        XCTAssertLessThan(maxDifference(oneCall.right, manyCalls.right), 1e-6)
    }

    func testNonFiniteInputProducesSilenceThenRecovers() {
        let p = StereoEQProcessor()
        p.configure(config(left: syntheticRamp, right: syntheticRamp))
        let good = sine(500, amplitude: 0.1, frames: 4800)
        _ = run(p, left: good, right: good)
        var poisoned = good
        poisoned[100] = .nan
        poisoned[200] = .infinity
        let bad = run(p, left: poisoned, right: good, block: 480)
        // The block containing the NaN is silenced; later blocks are processed normally again.
        XCTAssertTrue(bad.left[0..<480].allSatisfy { $0 == 0 })
        XCTAssertTrue(bad.left.allSatisfy { $0.isFinite })
        XCTAssertTrue(bad.right.allSatisfy { $0.isFinite })
        let after = run(p, left: good, right: good)
        XCTAssertTrue(after.left.allSatisfy { $0.isFinite })
        XCTAssertGreaterThan(rms(after.left[2400...]), 0.1)
    }

    func testMetersTrackPeaksAndDecay() {
        let p = StereoEQProcessor()
        p.configure(config())
        XCTAssertEqual(p.meters.inputPeakDB, -120)
        _ = run(p, left: sine(1000, amplitude: 0.5, frames: 4800), right: sine(1000, amplitude: 0.25, frames: 4800))
        XCTAssertEqual(p.meters.inputPeakDB, -6.02, accuracy: 0.3)
        XCTAssertEqual(p.meters.outputPeakDB, -6.02, accuracy: 0.3)
        let silence = [Float](repeating: 0, count: 48_000)
        _ = run(p, left: silence, right: silence)
        XCTAssertLessThan(p.meters.inputPeakDB, -40)
        _ = run(p, left: silence + silence + silence + silence, right: silence + silence + silence + silence)
        XCTAssertEqual(p.meters.inputPeakDB, -120)
        p.resetState()
        XCTAssertEqual(p.meters.outputPeakDB, -120)
    }

    func testResetStateClearsFilterMemory() {
        let p = StereoEQProcessor()
        p.configure(config(left: syntheticRamp, right: syntheticRamp))
        let burst = sine(63, amplitude: 0.3, frames: 4800)
        _ = run(p, left: burst, right: burst)
        p.resetState()
        let silence = [Float](repeating: 0, count: 2400)
        let out = run(p, left: silence, right: silence)
        XCTAssertTrue(out.left.allSatisfy { $0 == 0 })
        XCTAssertTrue(out.right.allSatisfy { $0 == 0 })
    }

    func testConfigureWhileProcessingConcurrently() {
        let p = StereoEQProcessor(maxFramesPerBuffer: 1024)
        p.configure(config(left: syntheticRamp, right: syntheticRamp))
        final class Flag: @unchecked Sendable {
            let lock = NSLock()
            var done = false
            var finite = true
            var inRange = true
        }
        let flag = Flag()
        let finished = expectation(description: "audio thread finished")
        let input = sine(180, amplitude: 0.4, frames: 1024)
        DispatchQueue.global(qos: .userInteractive).async {
            var l = input
            var r = input
            for _ in 0..<800 {
                l = input
                r = input
                l.withUnsafeMutableBufferPointer { lp in
                    r.withUnsafeMutableBufferPointer { rp in
                        p.process(left: lp.baseAddress!, right: rp.baseAddress!, frameCount: 1024)
                    }
                }
                if !l.allSatisfy({ $0.isFinite }) || !r.allSatisfy({ $0.isFinite }) {
                    flag.lock.lock(); flag.finite = false; flag.lock.unlock()
                }
                if !l.allSatisfy({ abs($0) <= 1 }) || !r.allSatisfy({ abs($0) <= 1 }) {
                    flag.lock.lock(); flag.inRange = false; flag.lock.unlock()
                }
            }
            flag.lock.lock(); flag.done = true; flag.lock.unlock()
            finished.fulfill()
        }
        var i = 0
        while true {
            flag.lock.lock()
            let done = flag.done
            flag.lock.unlock()
            if done { break }
            let g = Double(i % 25)
            p.configure(config(left: [g, g / 2] + [Double](repeating: 0, count: 8), right: syntheticRamp.map { min($0 + g / 2, 24) },
                               preamp: -Double(i % 7), limiter: i % 5 != 0, bypass: i % 11 == 0))
            i += 1
        }
        wait(for: [finished], timeout: 30)
        XCTAssertTrue(flag.finite)
        XCTAssertTrue(flag.inRange)
        XCTAssertGreaterThan(i, 10)
    }

    // MARK: Performance

    func testProcessingTenSecondsOfStereoIsFasterThanRealTime() {
        let seconds = 10
        let frames = 48_000 * seconds
        let p = StereoEQProcessor()
        p.configure(config(left: syntheticRamp, right: alternating, preamp: -12))
        let l = sine(300, amplitude: 0.3, frames: frames)
        let r = sine(1700, amplitude: 0.3, frames: frames)
        let start = ContinuousClock.now
        let out = run(p, left: l, right: r, block: 512)
        let elapsed = start.duration(to: .now)
        let elapsedSeconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        print("DSP performance: \(seconds) s of 48 kHz stereo processed in \(elapsedSeconds) s (\(Double(seconds) / elapsedSeconds)x real time)")
        XCTAssertTrue(out.left.allSatisfy { $0.isFinite })
        // Deliberately generous: debug builds are tens of times slower than release but still well inside this.
        XCTAssertLessThan(elapsedSeconds, Double(seconds))
    }
}
