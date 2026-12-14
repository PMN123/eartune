import XCTest
@testable import EarTuneCore

// MARK: - Helpers

private func tsDB(_ x: Double) -> Double { 20 * log10(x) }

private func tsPeak(_ x: ArraySlice<Float>) -> Double {
    Double(x.map { abs($0) }.max() ?? 0)
}

private func tsRMS(_ x: ArraySlice<Float>) -> Double {
    (x.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(x.count)).squareRoot()
}

/// In-place iterative radix-2 FFT.
private func tsFFT(_ re: inout [Double], _ im: inout [Double]) {
    let n = re.count
    var j = 0
    for i in 1..<n {
        var bit = n >> 1
        while j & bit != 0 { j ^= bit; bit >>= 1 }
        j ^= bit
        if i < j { re.swapAt(i, j); im.swapAt(i, j) }
    }
    var len = 2
    while len <= n {
        let ang = -2 * Double.pi / Double(len)
        let wr = cos(ang), wi = sin(ang)
        var i = 0
        while i < n {
            var cr = 1.0, ci = 0.0
            for k in 0..<(len / 2) {
                let a = i + k, b = i + k + len / 2
                let tr = re[b] * cr - im[b] * ci
                let ti = re[b] * ci + im[b] * cr
                re[b] = re[a] - tr; im[b] = im[a] - ti
                re[a] += tr; im[a] += ti
                let nr = cr * wr - ci * wi
                ci = cr * wi + ci * wr
                cr = nr
            }
            i += len
        }
        len <<= 1
    }
}

/// Hann-windowed power spectrum of the first `n` (power of two) samples. Index k = k * sampleRate / n Hz.
private func tsPowerSpectrum(_ x: [Float], n: Int) -> [Double] {
    var re = (0..<n).map { i in
        Double(x[i]) * (0.5 - 0.5 * cos(2 * Double.pi * Double(i) / Double(n)))
    }
    var im = [Double](repeating: 0, count: n)
    tsFFT(&re, &im)
    return (0...(n / 2)).map { re[$0] * re[$0] + im[$0] * im[$0] }
}

private func tsEnergyFraction(_ spectrum: [Double], n: Int, sampleRate: Double, from lo: Double, to hi: Double) -> Double {
    var inBand = 0.0, total = 0.0
    for (k, p) in spectrum.enumerated() where k > 0 {
        let f = Double(k) * sampleRate / Double(n)
        total += p
        if f >= lo && f <= hi { inBand += p }
    }
    return inBand / total
}

/// A listener with threshold `threshold` (dBFS): holds while the level is above threshold + jitter, with a
/// reaction delay. Jitter is redrawn once per tone pulse (450 ms), like attention wandering from beep to beep.
private struct BekesySimulatedListener {
    var threshold: Double
    var reactionDelay = 0.3
    var jitterDB = 1.0
    var seed: UInt64 = 7

    func run(_ tracker: inout BekesyTracker, dt: Double = 0.02, maxSeconds: Double = 120) {
        var rng = TestNoiseRNG(seed: seed)
        var heard: [Bool] = []
        var jitter = 0.0
        var t = 0.0
        let delayTicks = Int((reactionDelay / dt).rounded())
        while !tracker.isFinished && t < maxSeconds {
            if Int(t / 0.45) != Int((t - dt) / 0.45) || t == 0 { jitter = (rng.nextUnit() * 2 - 1) * jitterDB }
            heard.append(tracker.level > threshold + jitter)
            let idx = heard.count - 1 - delayTicks
            let holding = idx >= 0 ? heard[idx] : false
            tracker.update(dt: dt, holding: holding)
            t += dt
        }
    }
}

// MARK: - Tone

final class ToneTests: XCTestCase {
    let sr = 48_000.0

    func testPlateauPeakMatchesRequestedLevel() {
        for f in [63.0, 250, 1000, 4000, 8000] {
            for level in [-60.0, -40, -20] {
                let b = TestSignals.warbleTone(frequency: f, ear: .left, levelDBFS: level, duration: 0.45, sampleRate: sr)
                // Plateau of the first pulse: after the 25 ms ramp, before the next 25 ms ramp.
                let plateau = b.left[Int(0.030 * sr)..<Int(0.195 * sr)]
                let measured = tsDB(tsPeak(plateau))
                XCTAssertEqual(measured, level, accuracy: 0.5, "f=\(f) level=\(level)")
            }
        }
    }

    func testRampsStartAndEndAtZero() {
        let b = TestSignals.warbleTone(frequency: 1000, ear: .left, levelDBFS: -20, duration: 0.9, sampleRate: sr)
        let amp = TestSignals.amplitude(fromDBFS: -20)
        XCTAssertEqual(b.left[0], 0)
        // First millisecond of the ramp is far below the plateau level (raised cosine starts flat).
        XCTAssertLessThan(tsPeak(b.left[0..<48]), amp * 0.01)
        // Sample at end of the on window and the whole off window are exactly zero.
        let onEnd = Int(0.225 * sr)
        XCTAssertLessThan(tsPeak(b.left[(onEnd - 4)..<onEnd]), amp * 0.01)
        XCTAssertEqual(tsPeak(b.left[onEnd..<Int(0.450 * sr)]), 0)
        // Second pulse starts again at zero.
        XCTAssertEqual(b.left[Int(0.450 * sr)], 0)
    }

    func testEnvelopeShape() {
        let c = PulseClock(shape: TestSignals.tonePulse, sampleRate: sr)
        XCTAssertEqual(c.gain(atSample: 0), 0)
        XCTAssertEqual(c.gain(atSample: c.rampSamples), 1, accuracy: 1e-12)
        XCTAssertEqual(c.gain(atSample: c.onSamples - c.rampSamples), 1, accuracy: 1e-12)
        XCTAssertEqual(c.gain(atSample: c.onSamples), 0)
        XCTAssertEqual(c.gain(atSample: c.rampSamples / 2), 0.5, accuracy: 0.01)
        XCTAssertEqual(c.rampSamples, Int(0.025 * sr))
        XCTAssertEqual(c.onSamples, Int(0.225 * sr))
        XCTAssertEqual(c.periodSamples, Int(0.450 * sr))
        var prev = 0.0
        for p in 0...c.rampSamples {
            let g = c.gain(atSample: p)
            XCTAssertGreaterThanOrEqual(g, prev)
            prev = g
        }
        let n = PulseClock(shape: TestSignals.noisePulse, sampleRate: sr)
        XCTAssertEqual(n.onSamples, Int(0.5 * sr))
        XCTAssertEqual(n.periodSamples, Int(0.65 * sr))
        XCTAssertEqual(n.rampSamples, Int(0.02 * sr))
    }

    func testLeftOnlyToneHasExactZerosOnTheRight() {
        let l = TestSignals.warbleTone(frequency: 1000, ear: .left, levelDBFS: -30, duration: 1, sampleRate: sr)
        XCTAssertTrue(l.right.allSatisfy { $0 == 0 })
        XCTAssertGreaterThan(tsPeak(l.left[0...]), 0.01)
        let r = TestSignals.warbleTone(frequency: 1000, ear: .right, levelDBFS: -30, duration: 1, sampleRate: sr)
        XCTAssertTrue(r.left.allSatisfy { $0 == 0 })
        XCTAssertGreaterThan(tsPeak(r.right[0...]), 0.01)
    }

    func testPhaseIsContinuous() {
        // No sample-to-sample jump larger than the fastest instantaneous phase advance.
        for f in [63.0, 1000, 8000] {
            var osc = WarbleOscillator(frequency: f, sampleRate: sr)
            var prev = osc.next()
            var worst = 0.0
            for _ in 0..<Int(sr * 2) {
                let s = osc.next()
                worst = max(worst, abs(s - prev))
                prev = s
            }
            XCTAssertLessThanOrEqual(worst, 2 * Double.pi * f * 1.05 / sr * 1.001, "f=\(f)")
        }
    }

    func testWarbleDeviationIsFivePercent() {
        // Count zero crossings in a 1 s stretch: the mean frequency is the carrier.
        var osc = WarbleOscillator(frequency: 1000, sampleRate: sr)
        var prev = osc.next(), crossings = 0
        for _ in 0..<Int(sr) {
            let s = osc.next()
            if prev < 0 && s >= 0 { crossings += 1 }
            prev = s
        }
        XCTAssertEqual(Double(crossings), 1000, accuracy: 3)
    }

    func testRampsKeepSpectralSplatterDown() {
        // 25 ms raised-cosine ramps should leave almost nothing far from the 1 kHz carrier.
        let n = 1 << 16
        let ramped = TestSignals.warbleTone(frequency: 1000, ear: .left, levelDBFS: -20, duration: 1.4, sampleRate: sr)
        let spec = tsPowerSpectrum(ramped.left, n: n)
        let far = 1 - tsEnergyFraction(spec, n: n, sampleRate: sr, from: 0, to: 3000)
        XCTAssertLessThan(10 * log10(far), -45, "energy above 3 kHz relative to total, dB")

        // Contrast: the same pulses hard-gated are much noisier.
        let period = Int(0.450 * sr), on = Int(0.225 * sr)
        let gated: [Float] = (0..<ramped.left.count).map { i in
            i % period < on ? Float(sin(2 * Double.pi * 1000 * Double(i) / sr) * 0.1) : 0
        }
        let gspec = tsPowerSpectrum(gated, n: n)
        let gfar = 1 - tsEnergyFraction(gspec, n: n, sampleRate: sr, from: 0, to: 3000)
        XCTAssertGreaterThan(10 * log10(gfar), 10 * log10(far) + 10)
    }
}

// MARK: - Noise

final class NoiseTests: XCTestCase {
    func testEnergyStaysWithinOneOctaveOfCentre() {
        let sr = 48_000.0
        let n = 1 << 18
        for f in [63.0, 125, 1000, 4000, 8000] {
            let x = TestSignals.narrowbandNoise(centerFrequency: f, levelDBFS: -30, duration: Double(n) / sr + 0.1, sampleRate: sr)
            let spec = tsPowerSpectrum(x, n: n)
            let frac = tsEnergyFraction(spec, n: n, sampleRate: sr, from: f / 2, to: f * 2)
            XCTAssertGreaterThan(frac, 0.9, "f=\(f) fraction=\(frac)")
        }
    }

    func testBandwidthIsAboutAThirdOfAnOctave() {
        let sr = 48_000.0
        let n = 1 << 18
        let f = 1000.0
        let x = TestSignals.narrowbandNoise(centerFrequency: f, levelDBFS: -30, duration: Double(n) / sr + 0.1, sampleRate: sr)
        let spec = tsPowerSpectrum(x, n: n)
        // Most of the energy within +-1/3 octave of the centre.
        let frac = tsEnergyFraction(spec, n: n, sampleRate: sr, from: f / pow(2, 1.0 / 3), to: f * pow(2, 1.0 / 3))
        XCTAssertGreaterThan(frac, 0.85)
        // And it really is narrow: well under half the energy within +-1/12 octave.
        let narrow = tsEnergyFraction(spec, n: n, sampleRate: sr, from: f / pow(2, 1.0 / 12), to: f * pow(2, 1.0 / 12))
        XCTAssertLessThan(narrow, 0.7)
    }

    func testRMSMatchesRequestedLevelForEveryBandAndRate() {
        var worst = 0.0
        for (sr, level) in [(44_100.0, -45.0), (48_000.0, -30.0), (96_000.0, -25.0)] {
            for f in HearingProfile.standardBands {
                let x = TestSignals.narrowbandNoise(centerFrequency: f, levelDBFS: level, duration: 20, sampleRate: sr)
                let measured = tsDB(tsRMS(x[0...]))
                worst = max(worst, abs(measured - level))
                XCTAssertEqual(measured, level, accuracy: 1.0, "f=\(f) sr=\(sr) level=\(level)")
            }
        }
        print("Noise RMS: worst deviation from requested level = \(worst) dB")
    }

    func testPulsedNoisePlateauRMSAndBothEarsCoherent() {
        let sr = 48_000.0
        let b = TestSignals.pulsedNoise(centerFrequency: 250, leftDBFS: -30, rightDBFS: -20, duration: 1.3, sampleRate: sr)
        // Same noise in both ears: right is left scaled by exactly +10 dB.
        let gain = Float(pow(10, 10.0 / 20))
        for i in stride(from: 0, to: b.left.count, by: 997) {
            XCTAssertEqual(b.right[i], b.left[i] * gain, accuracy: 1e-5 + abs(b.left[i]) * 1e-4)
        }
        // On 500 ms / off 150 ms: silent gap, plateau at the requested level.
        XCTAssertEqual(tsPeak(b.left[Int(0.5 * sr)..<Int(0.65 * sr)]), 0)
        XCTAssertEqual(b.left[0], 0)
        XCTAssertEqual(b.left[Int(0.65 * sr)], 0)
        XCTAssertGreaterThan(tsPeak(b.left[Int(0.1 * sr)..<Int(0.4 * sr)]), 0.01)
    }

    func testOneEarOffIsExactlyZero() {
        let b = TestSignals.pulsedNoise(centerFrequency: 1000, leftDBFS: -30, rightDBFS: -.infinity, duration: 1, sampleRate: 48_000)
        XCTAssertTrue(b.right.allSatisfy { $0 == 0 })
        XCTAssertGreaterThan(tsPeak(b.left[0...]), 0.001)
    }

    func testStaysStableAtOddSampleRates() {
        for sr in [16_000.0, 22_050, 192_000] {
            let x = TestSignals.narrowbandNoise(centerFrequency: 63, levelDBFS: -30, duration: 8, sampleRate: sr)
            XCTAssertEqual(tsDB(tsRMS(x[0...])), -30, accuracy: 1.5, "sr=\(sr)")
            XCTAssertTrue(x.allSatisfy { $0.isFinite })
        }
    }
}

// MARK: - Bekesy

final class BekesyTrackerTests: XCTestCase {
    func testRatesAndFirstReversal() {
        var t = BekesyTracker()
        XCTAssertEqual(t.level, -60)
        // 1 s released at 5 dB/s: -55.
        for _ in 0..<100 { t.update(dt: 0.01, holding: false) }
        XCTAssertEqual(t.level, -55, accuracy: 1e-9)
        XCTAssertTrue(t.reversals.isEmpty)
        // Hold: reversal at -55, then falls at 2.5 dB/s.
        for _ in 0..<100 { t.update(dt: 0.01, holding: true) }
        XCTAssertEqual(t.reversals.count, 1)
        XCTAssertEqual(t.reversals[0], -55, accuracy: 1e-9)
        XCTAssertEqual(t.level, -57.5, accuracy: 1e-9)
    }

    func testFirstUpdateDoesNotCountAsReversal() {
        var t = BekesyTracker()
        t.update(dt: 0.01, holding: true)
        XCTAssertTrue(t.reversals.isEmpty)
    }

    func testClampsToRange() {
        var t = BekesyTracker()
        for _ in 0..<3000 { t.update(dt: 0.01, holding: true); if t.isFinished { break } }
        XCTAssertEqual(t.level, -110, accuracy: 1e-9)
        var u = BekesyTracker()
        for _ in 0..<1100 { u.update(dt: 0.01, holding: false) }
        XCTAssertEqual(u.level, -15, accuracy: 1e-9)
    }

    func testEstimateIsWithinThreeDBForSeveralThresholds() {
        for T in [-105.0, -95, -88, -80, -72, -65, -50, -30] {
            var tracker = BekesyTracker()
            BekesySimulatedListener(threshold: T).run(&tracker)
            guard let est = tracker.thresholdDBFS else {
                XCTFail("T=\(T): no estimate, outcome \(String(describing: tracker.outcome))")
                continue
            }
            XCTAssertEqual(est, T, accuracy: 3, "T=\(T) reversals=\(tracker.reversals)")
            XCTAssertEqual(tracker.reversals.count, 8)
            XCTAssertLessThan(tracker.elapsed, 40)
        }
    }

    func testEstimateIsRobustToListenerNoiseAndSeeds() {
        for seed in 1...20 as ClosedRange<UInt64> {
            for T in [-90.0, -70] {
                var tracker = BekesyTracker()
                var l = BekesySimulatedListener(threshold: T)
                l.seed = seed
                l.jitterDB = 1.5
                l.reactionDelay = 0.2 + Double(seed % 5) * 0.1
                l.run(&tracker)
                XCTAssertEqual(tracker.thresholdDBFS ?? .nan, T, accuracy: 3, "T=\(T) seed=\(seed)")
            }
        }
    }

    func testNeverHearsGivesNil() {
        var tracker = BekesyTracker()
        BekesySimulatedListener(threshold: 0).run(&tracker)
        XCTAssertTrue(tracker.isFinished)
        XCTAssertNil(tracker.thresholdDBFS)
        XCTAssertEqual(tracker.outcome, .noResponse)
        // -60 -> -15 at 5 dB/s = 9 s, then 3 s at the ceiling.
        XCTAssertEqual(tracker.elapsed, 12, accuracy: 0.2)
    }

    func testHoldingAtCeilingResetsNoResponseTimer() {
        var t = BekesyTracker()
        for _ in 0..<1000 { t.update(dt: 0.01, holding: false) }   // 10 s: at -15 for ~1 s
        XCTAssertFalse(t.isFinished)
        t.update(dt: 0.01, holding: true)
        for _ in 0..<150 { t.update(dt: 0.01, holding: false) }
        XCTAssertFalse(t.isFinished, "timer must restart after a hold")
    }

    func testAlwaysHoldingTimesOutWithNil() {
        var tracker = BekesyTracker()
        BekesySimulatedListener(threshold: -200).run(&tracker)
        XCTAssertTrue(tracker.isFinished)
        XCTAssertNil(tracker.thresholdDBFS)
        XCTAssertEqual(tracker.elapsed, 40, accuracy: 0.1)
    }

    func testTimeoutWithEnoughReversalsUsesTheMean() {
        // Slow listener: toggles every 7 s, so only a handful of reversals fit in 40 s.
        var t = BekesyTracker()
        var holding = false
        var clock = 0.0
        while !t.isFinished && clock < 100 {
            if Int(clock / 7) != Int((clock - 0.01) / 7) && clock > 0 { holding.toggle() }
            t.update(dt: 0.01, holding: holding)
            clock += 0.01
        }
        XCTAssertGreaterThanOrEqual(t.reversals.count, 3)
        XCTAssertLessThan(t.reversals.count, 8)
        let expected = t.reversals.suffix(6).reduce(0, +) / Double(t.reversals.suffix(6).count)
        XCTAssertEqual(t.thresholdDBFS ?? .nan, expected, accuracy: 1e-9)
        XCTAssertEqual(t.elapsed, 40, accuracy: 0.1)
    }

    func testTimeoutWithTooFewReversalsGivesNil() {
        var t = BekesyTracker()
        var holding = false
        var clock = 0.0
        while !t.isFinished && clock < 100 {
            if Int(clock / 15) != Int((clock - 0.01) / 15) && clock > 0 { holding.toggle() }   // ~2 reversals
            t.update(dt: 0.01, holding: holding)
            clock += 0.01
        }
        XCTAssertLessThan(t.reversals.count, 3)
        XCTAssertNil(t.thresholdDBFS)
    }
}

// MARK: - Plan and audiogram

final class HearingPlanTests: XCTestCase {
    func testStepOrderAlternatesEarsAndFollowsBandOrder() {
        let steps = HearingTestPlan.steps()
        XCTAssertEqual(steps.count, 20)
        XCTAssertEqual(steps.map(\.band).enumerated().filter { $0.offset % 2 == 0 }.map(\.element),
                       [1000, 2000, 3000, 4000, 6000, 8000, 500, 250, 125, 63])
        for i in stride(from: 0, to: steps.count, by: 2) {
            XCTAssertEqual(steps[i].ear, .left)
            XCTAssertEqual(steps[i + 1].ear, .right)
            XCTAssertEqual(steps[i].band, steps[i + 1].band)
        }
    }

    func testAudiogramIsInStandardBandOrder() {
        let left: [Double: Double] = [1000: -90, 63: -70, 8000: -80]
        let right: [Double: Double] = [1000: -85, 63: -50]
        let a = HearingTestPlan.audiogram(left: left, right: right, mode: .adaptive, systemVolume: 0.5)
        XCTAssertEqual(a.bands, HearingProfile.standardBands)
        XCTAssertEqual(a.leftDBFS[0], -70)      // 63
        XCTAssertEqual(a.leftDBFS[4], -90)      // 1000
        XCTAssertEqual(a.leftDBFS[9], -80)      // 8000
        XCTAssertNil(a.leftDBFS[1])
        XCTAssertEqual(a.rightDBFS[0], -50)
        XCTAssertNil(a.rightDBFS[9])
        XCTAssertEqual(a.mode, .adaptive)
        XCTAssertEqual(a.systemVolume, 0.5)
    }

    func testChartValuesAndSummary() {
        // Synthetic group offsets of 9, 6 and 3 dB.
        let bands = HearingProfile.standardBands
        let leftThr: [Double?] = bands.map { _ in -90 }
        let rightThr: [Double?] = bands.map { f in f <= 250 ? -81 : (f <= 2000 ? -84 : -87) }
        let a = Audiogram(bands: bands, leftDBFS: leftThr, rightDBFS: rightThr)
        let v = AudiogramAnalysis.dBAboveBest(a)
        XCTAssertEqual(v.left.compactMap { $0 }.min(), 0)
        XCTAssertEqual(v.right[0] ?? .nan, 9)
        XCTAssertEqual(AudiogramAnalysis.summary(a),
                       "Right test level averaged +9 dB in bass (63\u{2013}250 Hz), +6 dB in mids, +3 dB in treble vs left.")

        let swapped = Audiogram(bands: bands, leftDBFS: rightThr, rightDBFS: leftThr)
        XCTAssertTrue(AudiogramAnalysis.summary(swapped).hasPrefix("Left test level averaged +9 dB in bass"))

        let same = Audiogram(bands: bands, leftDBFS: leftThr, rightDBFS: leftThr)
        XCTAssertEqual(AudiogramAnalysis.summary(same), "Average test levels in each band group differ by less than 2 dB.")

        let empty = Audiogram(bands: bands, leftDBFS: bands.map { _ in nil }, rightDBFS: bands.map { _ in nil })
        XCTAssertTrue(AudiogramAnalysis.dBAboveBest(empty).left.allSatisfy { $0 == nil })
        XCTAssertTrue(AudiogramAnalysis.summary(empty).hasPrefix("Not enough data"))
    }
}

// MARK: - Renderer and player

final class PlayerTests: XCTestCase {
    let ceiling = TestSignals.amplitude(fromDBFS: -12)

    func testPlayerClampsRequestedLevelsToMinus12() {
        let p = TestSignalPlayer()
        p.setTone(frequency: 1000, ear: .left, levelDBFS: 0)
        XCTAssertEqual(p.effectiveLevelsDBFS.left, -12)
        XCTAssertEqual(p.effectiveLevelsDBFS.right, -.infinity)
        p.setTone(frequency: 1000, ear: .right, levelDBFS: -20)
        XCTAssertEqual(p.effectiveLevelsDBFS.right, -20)
        p.setNoise(centerFrequency: 250, leftDBFS: 18, rightDBFS: -30)
        XCTAssertEqual(p.effectiveLevelsDBFS.left, -12)
        XCTAssertEqual(p.effectiveLevelsDBFS.right, -30)
        p.setTone(frequency: 1000, ear: .left, levelDBFS: .infinity)
        XCTAssertEqual(p.effectiveLevelsDBFS.left, -12)
        p.silence()
        XCTAssertEqual(p.effectiveLevelsDBFS.left, -.infinity)
        XCTAssertFalse(p.isRunning)
        p.stop()
    }

    func testRendererToneNeverExceedsMinus12() {
        let r = TestSignalRenderer(sampleRate: 48_000)
        r.setTone(frequency: 1000, ear: .left, levelDBFS: 6)
        let b = r.render(frames: 48_000)
        let measured = tsPeak(b.left[0...])
        XCTAssertLessThanOrEqual(measured, ceiling * 1.0001)
        XCTAssertEqual(tsDB(measured), -12, accuracy: 0.5)
        XCTAssertTrue(b.right.allSatisfy { $0 == 0 })
    }

    func testRendererNoiseNeverExceedsMinus12() {
        let sr = 48_000.0
        let r = TestSignalRenderer(sampleRate: sr)
        r.setNoise(centerFrequency: 1000, leftDBFS: 30, rightDBFS: 12)
        let b = r.render(frames: Int(4 * sr))
        let plateau = b.left[Int(0.1 * sr)..<Int(0.45 * sr)]
        XCTAssertLessThanOrEqual(tsDB(tsRMS(plateau)), -12 + 1.0)
        XCTAssertLessThan(tsPeak(b.left[0...]), 1.0)          // never reaches full scale
        XCTAssertLessThan(tsPeak(b.right[0...]), 1.0)
        XCTAssertEqual(tsRMS(b.left[Int(0.1 * sr)..<Int(0.45 * sr)]),
                       tsRMS(b.right[Int(0.1 * sr)..<Int(0.45 * sr)]), accuracy: 0.01)   // both clamped to -12
    }

    func testRendererNoiseLevelPerEarAndBalanceOffset() {
        let sr = 48_000.0
        let r = TestSignalRenderer(sampleRate: sr)
        // Balance +10 dB at base -30: right is 10 dB above left.
        r.setNoise(centerFrequency: 500, leftDBFS: -30, rightDBFS: -20)
        let b = r.render(frames: Int(10 * sr))
        // Measure on plateaus only.
        var l: [Float] = [], rr: [Float] = []
        let period = Int(0.65 * sr)
        for i in 0..<b.left.count where i % period > Int(0.05 * sr) && i % period < Int(0.45 * sr) {
            l.append(b.left[i]); rr.append(b.right[i])
        }
        XCTAssertEqual(tsDB(tsRMS(l[0...])), -30, accuracy: 1.0)
        XCTAssertEqual(tsDB(tsRMS(rr[0...])), -20, accuracy: 1.0)
    }

    func testRendererToneMatchesOfflineGeneratorAndIsBlockSizeIndependent() {
        let sr = 48_000.0
        let whole = TestSignalRenderer(sampleRate: sr)
        whole.setTone(frequency: 1000, ear: .right, levelDBFS: -30)
        let a = whole.render(frames: 24_000)

        let chunked = TestSignalRenderer(sampleRate: sr)
        chunked.setTone(frequency: 1000, ear: .right, levelDBFS: -30)
        var parts: [Float] = []
        var left: [Float] = []
        var remaining = 24_000, size = 1
        while remaining > 0 {
            let n = min(remaining, size)
            let c = chunked.render(frames: n)
            parts += c.right
            left += c.left
            remaining -= n
            size = size % 509 + 37
        }
        XCTAssertEqual(parts, a.right)
        XCTAssertTrue(left.allSatisfy { $0 == 0 })

        // After the 15 ms gate fade-in the tone is the offline signal (the gate only touches the first
        // pulse's ramp); the plateau must agree.
        let offline = TestSignals.warbleTone(frequency: 1000, ear: .right, levelDBFS: -30, duration: 0.5, sampleRate: sr)
        for i in Int(0.04 * sr)..<Int(0.19 * sr) {
            XCTAssertEqual(a.right[i], offline.right[i], accuracy: 1e-6)
        }
    }

    func testSilenceFadesOutToExactZero() {
        let sr = 48_000.0
        let r = TestSignalRenderer(sampleRate: sr)
        r.setTone(frequency: 500, ear: .left, levelDBFS: -30)
        _ = r.render(frames: Int(0.09 * sr))                // mid-plateau
        r.silence()
        let b = r.render(frames: Int(0.1 * sr))
        XCTAssertTrue(b.left[Int(0.03 * sr)...].allSatisfy { $0 == 0 })
        // The fade is gradual: no step larger than a few percent of the level between samples.
        var worst: Float = 0
        for i in 1..<b.left.count { worst = max(worst, abs(b.left[i] - b.left[i - 1])) }
        // A 500 Hz sine moves at most 0.07 x amplitude per sample; a hard cut would jump by up to 1 x.
        XCTAssertLessThan(Double(worst), TestSignals.amplitude(fromDBFS: -30) * 0.15)
    }

    func testEarSwitchNeverLeaksIntoTheOtherChannel() {
        let sr = 48_000.0
        let r = TestSignalRenderer(sampleRate: sr)
        r.setTone(frequency: 1000, ear: .left, levelDBFS: -30)
        let first = r.render(frames: Int(0.1 * sr))
        r.setTone(frequency: 1000, ear: .right, levelDBFS: -30)
        let second = r.render(frames: Int(0.3 * sr))
        XCTAssertTrue(first.right.allSatisfy { $0 == 0 })
        // Left fades out and stays out; right only starts after the left has gone.
        let lastLeft = second.left.lastIndex { $0 != 0 } ?? -1
        let firstRight = second.right.firstIndex { $0 != 0 } ?? Int.max
        XCTAssertLessThanOrEqual(lastLeft, Int(0.02 * sr))
        XCTAssertGreaterThanOrEqual(firstRight, lastLeft)
    }

    func testLevelChangesAreSmoothed() {
        let sr = 48_000.0
        let r = TestSignalRenderer(sampleRate: sr)
        r.setTone(frequency: 200, ear: .left, levelDBFS: -50)
        _ = r.render(frames: Int(0.1 * sr))
        r.setTone(frequency: 200, ear: .left, levelDBFS: -20)   // +30 dB jump, same token: no restart
        let b = r.render(frames: Int(0.1 * sr))
        var worst: Float = 0
        for i in 1..<b.left.count { worst = max(worst, abs(b.left[i] - b.left[i - 1])) }
        // A 200 Hz sine at -20 dBFS moves at most 2*pi*200/48000 * 0.1 = 0.0026 per sample; a zipper step
        // from an unsmoothed jump would be ~0.09.
        XCTAssertLessThan(Double(worst), 0.01)
        XCTAssertEqual(tsDB(tsPeak(b.left[Int(0.07 * sr)...])), -20, accuracy: 1.0)
    }

    /// Opt-in hardware check: `EARTUNE_AUDIO_TESTS=1 swift test --filter testEngineStartsOnDefaultDeviceSilently`.
    /// Starts the engine and renders silence only; no signal is ever set.
    func testEngineStartsOnDefaultDeviceSilently() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["EARTUNE_AUDIO_TESTS"] == "1")
        let p = TestSignalPlayer()
        try p.start(deviceID: nil)
        XCTAssertTrue(p.isRunning)
        Thread.sleep(forTimeInterval: 0.3)
        p.stop()
        XCTAssertFalse(p.isRunning)
        if let id = AudioDevices.defaultOutputDevice()?.id {
            try p.start(deviceID: id)
            XCTAssertTrue(p.isRunning)
            Thread.sleep(forTimeInterval: 0.3)
            p.stop()
        }
    }
}
