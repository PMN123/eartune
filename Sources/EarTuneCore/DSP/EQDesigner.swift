import Foundation

/// One second-order section, normalised so that a0 == 1:
/// `H(z) = (b0 + b1 z^-1 + b2 z^-2) / (1 + a1 z^-1 + a2 z^-2)`.
public struct BiquadCoefficients: Equatable, Sendable {
    public var b0, b1, b2, a1, a2: Double

    public init(b0: Double = 1, b1: Double = 0, b2: Double = 0, a1: Double = 0, a2: Double = 0) {
        self.b0 = b0
        self.b1 = b1
        self.b2 = b2
        self.a1 = a1
        self.a2 = a2
    }

    /// Pass-through section.
    public static let identity = BiquadCoefficients()

    /// All coefficients are finite and both poles are strictly inside the unit circle
    /// (the Schur-Cohn triangle: |a2| < 1 and |a1| < 1 + a2).
    public var isStable: Bool {
        b0.isFinite && b1.isFinite && b2.isFinite && a1.isFinite && a2.isFinite
            && abs(a2) < 1 && abs(a1) < 1 + a2
    }
}

/// Designs a cascade of RBJ-cookbook biquads whose combined magnitude response passes through a set of
/// per-band target gains.
///
/// Layout: the lowest band becomes a low shelf (so content below it is boosted as well), the highest a high
/// shelf, everything in between a peaking filter whose Q follows the spacing to its neighbours. Because the
/// bands overlap, setting each filter's gain to its own band's target would not hit the targets. Instead
/// the filter gains are fitted: the response (in dB) of a cascade is the sum of the sections' responses, so
/// the gains solve a (nearly) linear system `J g = target`, where `J[m][k]` is the response of filter `k`
/// at band centre `m`. The system is solved by regularised least squares, then refined a few times against
/// the true (slightly nonlinear) response.
public enum EQDesigner {
    // MARK: Tunables

    /// Individual filter gains are clamped to this magnitude (dB).
    static let maxFilterGainDB = 30.0
    /// Filters whose fitted gain is smaller than this (dB) are left out of the cascade.
    static let skipThresholdDB = 0.01
    /// Centre frequencies are clamped to this fraction of the sampling rate.
    static let nyquistFraction = 0.45
    /// Lowest centre frequency that is ever designed (Hz); keeps `w0` away from zero.
    static let minimumFrequency = 10.0
    /// Peaking-filter bandwidth as a multiple of the mean octave spacing to the two neighbours. Slightly
    /// wider than the spacing so adjacent filters blend; the fit compensates for the extra overlap.
    static let bandwidthScale = 1.15
    /// Low-shelf Q (0.7071 is the RBJ slope S = 1: the steepest shelf without overshoot, so the boost
    /// extends flat below the lowest band).
    static let lowShelfQ = 0.7071
    /// High-shelf Q. A bit steeper than S = 1 so the top band can be reached with less than the gain clamp.
    static let highShelfQ = 1.0
    /// The shelf midpoints sit this many octaves inside the outermost band centres (above the lowest band,
    /// below the highest). An RBJ shelf only reaches half of its gain at its midpoint, so a shelf centred
    /// exactly on the band would need roughly twice the gain (and hit the clamp) to fit that band.
    static let shelfInsetOctaves = 1.0
    /// Bands closer than this frequency ratio to the previous band share its filter (this only happens
    /// when several bands are clamped to the same frequency at low sampling rates).
    static let mergeRatio = 1.05
    /// Refinement iterations after the initial linear solve.
    static let refinementIterations = 4

    // MARK: Public API

    /// Cascade whose magnitude response matches `targetGainsDB` at `bandFrequencies`.
    ///
    /// Only the first `min(bandFrequencies.count, targetGainsDB.count)` entries are used. The result is in
    /// ascending frequency order and only contains filters with a significant gain, so it may be shorter
    /// than the band list (and is empty for a flat target).
    public static func design(bandFrequencies: [Double], targetGainsDB: [Double], sampleRate: Double) -> [BiquadCoefficients] {
        designSections(bandFrequencies: bandFrequencies, targetGainsDB: targetGainsDB, sampleRate: sampleRate)
            .map(\.coefficients)
    }

    /// Magnitude response of the cascade in dB at `frequency`.
    public static func responseDB(_ cascade: [BiquadCoefficients], frequency: Double, sampleRate: Double) -> Double {
        guard sampleRate > 0, frequency.isFinite else { return 0 }
        let s = sin(Double.pi * frequency / sampleRate)
        let phi = s * s
        var total = 0.0
        for c in cascade { total += sectionResponseDB(c, phi: phi) }
        return total
    }

    // MARK: Internal API (used by StereoEQProcessor)

    /// A designed section together with the position of its band in the frequency-sorted list of valid
    /// bands. The processor uses the index to keep filter state aligned across configuration changes.
    struct Section {
        var bandIndex: Int
        var coefficients: BiquadCoefficients
    }

    enum Kind {
        case lowShelf, peaking, highShelf
    }

    struct Spec {
        var kind: Kind
        var frequency: Double
        var q: Double
    }

    static func designSections(bandFrequencies: [Double], targetGainsDB: [Double], sampleRate: Double) -> [Section] {
        guard sampleRate.isFinite, sampleRate > 0 else { return [] }
        let maxFrequency = nyquistFraction * sampleRate
        let minFrequency = min(minimumFrequency, maxFrequency)

        // Valid bands, sorted by frequency (ties keep input order so left and right agree).
        var bands: [(order: Int, freq: Double, target: Double)] = []
        for i in 0..<min(bandFrequencies.count, targetGainsDB.count) {
            let f = bandFrequencies[i]
            guard f.isFinite, f > 0 else { continue }
            let g = targetGainsDB[i]
            bands.append((i, min(max(f, minFrequency), maxFrequency), g.isFinite ? g : 0))
        }
        bands.sort { $0.freq != $1.freq ? $0.freq < $1.freq : $0.order < $1.order }
        guard !bands.isEmpty else { return [] }

        // Bands that get their own filter; the rest are fitted by their neighbours.
        var filterBands: [Int] = []
        for (i, b) in bands.enumerated() {
            if let last = filterBands.last, b.freq < bands[last].freq * mergeRatio { continue }
            filterBands.append(i)
        }
        let k = filterBands.count

        let shelfInset = pow(2, shelfInsetOctaves)
        var specs: [Spec] = []
        specs.reserveCapacity(k)
        for (j, bi) in filterBands.enumerated() {
            let f = bands[bi].freq
            if k == 1 {
                specs.append(Spec(kind: .peaking, frequency: f, q: peakingQ(octaves: 1)))
            } else if j == 0 {
                specs.append(Spec(kind: .lowShelf, frequency: min(f * shelfInset, maxFrequency), q: lowShelfQ))
            } else if j == k - 1 {
                specs.append(Spec(kind: .highShelf, frequency: f / shelfInset, q: highShelfQ))
            } else {
                let lower = log2(f / bands[filterBands[j - 1]].freq)
                let upper = log2(bands[filterBands[j + 1]].freq / f)
                specs.append(Spec(kind: .peaking, frequency: f, q: peakingQ(octaves: bandwidthScale * 0.5 * (lower + upper))))
            }
        }

        let freqs = bands.map(\.freq)
        let targets = bands.map(\.target)
        let gains = fitGains(specs: specs, freqs: freqs, targets: targets, sampleRate: sampleRate)

        var sections: [Section] = []
        for j in 0..<k where abs(gains[j]) >= skipThresholdDB {
            let c = biquad(specs[j], gainDB: gains[j], sampleRate: sampleRate)
            if c.isStable { sections.append(Section(bandIndex: filterBands[j], coefficients: c)) }
        }
        return sections
    }

    // MARK: Filter prototypes

    /// Q of a peaking filter whose bandwidth is `octaves` wide.
    static func peakingQ(octaves bw: Double) -> Double {
        let p = pow(2, max(bw, 0.05))
        return min(max(sqrt(p) / (p - 1), 0.25), 20)
    }

    /// RBJ audio-EQ-cookbook biquad.
    static func biquad(_ spec: Spec, gainDB: Double, sampleRate: Double) -> BiquadCoefficients {
        let a = pow(10, gainDB / 40)
        let w0 = 2 * Double.pi * spec.frequency / sampleRate
        let cw = cos(w0)
        let alpha = sin(w0) / (2 * spec.q)
        let b0, b1, b2, a0, a1, a2: Double
        switch spec.kind {
        case .peaking:
            b0 = 1 + alpha * a
            b1 = -2 * cw
            b2 = 1 - alpha * a
            a0 = 1 + alpha / a
            a1 = -2 * cw
            a2 = 1 - alpha / a
        case .lowShelf:
            let t = 2 * a.squareRoot() * alpha
            b0 = a * ((a + 1) - (a - 1) * cw + t)
            b1 = 2 * a * ((a - 1) - (a + 1) * cw)
            b2 = a * ((a + 1) - (a - 1) * cw - t)
            a0 = (a + 1) + (a - 1) * cw + t
            a1 = -2 * ((a - 1) + (a + 1) * cw)
            a2 = (a + 1) + (a - 1) * cw - t
        case .highShelf:
            let t = 2 * a.squareRoot() * alpha
            b0 = a * ((a + 1) + (a - 1) * cw + t)
            b1 = -2 * a * ((a - 1) + (a + 1) * cw)
            b2 = a * ((a + 1) + (a - 1) * cw - t)
            a0 = (a + 1) - (a - 1) * cw + t
            a1 = 2 * ((a - 1) - (a + 1) * cw)
            a2 = (a + 1) - (a - 1) * cw - t
        }
        return BiquadCoefficients(b0: b0 / a0, b1: b1 / a0, b2: b2 / a0, a1: a1 / a0, a2: a2 / a0)
    }

    /// dB magnitude of one section at `phi = sin^2(w/2)`. This form has no catastrophic cancellation at
    /// low frequencies (unlike evaluating the complex polynomial directly).
    static func sectionResponseDB(_ c: BiquadCoefficients, phi: Double) -> Double {
        let bs = c.b0 + c.b1 + c.b2
        let num = bs * bs - 4 * (c.b0 * c.b1 + 4 * c.b0 * c.b2 + c.b1 * c.b2) * phi + 16 * c.b0 * c.b2 * phi * phi
        let ass = 1 + c.a1 + c.a2
        let den = ass * ass - 4 * (c.a1 + 4 * c.a2 + c.a1 * c.a2) * phi + 16 * c.a2 * phi * phi
        return 10 * log10(max(num, 1e-300) / max(den, 1e-300))
    }

    // MARK: Gain fitting

    /// Response (dB) of one filter at every band centre.
    private static func filterResponses(_ spec: Spec, gainDB: Double, freqs: [Double], sampleRate: Double) -> [Double] {
        let c = biquad(spec, gainDB: gainDB, sampleRate: sampleRate)
        return freqs.map { f in
            let s = sin(Double.pi * f / sampleRate)
            return sectionResponseDB(c, phi: s * s)
        }
    }

    /// Finds one gain per filter such that the cascade passes through `targets` at `freqs`
    /// (least squares when there are more bands than filters).
    private static func fitGains(specs: [Spec], freqs: [Double], targets: [Double], sampleRate: Double) -> [Double] {
        let k = specs.count
        let m = freqs.count

        // Interaction matrix from unit-gain (1 dB) responses; column j is filter j at every band centre.
        var jacobian = [Double](repeating: 0, count: m * k)
        for j in 0..<k {
            let r = filterResponses(specs[j], gainDB: 1, freqs: freqs, sampleRate: sampleRate)
            for i in 0..<m { jacobian[i * k + j] = r[i] }
        }

        func cascadeResponse(_ x: [Double]) -> [Double] {
            var total = [Double](repeating: 0, count: m)
            for j in 0..<k where x[j] != 0 {
                let r = filterResponses(specs[j], gainDB: x[j], freqs: freqs, sampleRate: sampleRate)
                for i in 0..<m { total[i] += r[i] }
            }
            return total
        }
        func maxError(_ e: [Double]) -> Double { e.reduce(0) { max($0, abs($1)) } }

        var x = [Double](repeating: 0, count: k)
        var best = x
        var bestError = Double.infinity
        for iteration in 0...refinementIterations {
            let response = cascadeResponse(x)
            let residual = (0..<m).map { targets[$0] - response[$0] }
            let err = maxError(residual)
            if err < bestError {
                bestError = err
                best = x
            }
            if err < 0.002 { break }
            let step = solveLeastSquares(jacobian, rows: m, cols: k, rhs: residual)
            for j in 0..<k {
                x[j] = min(max(x[j] + step[j], -maxFilterGainDB), maxFilterGainDB)
            }
            if iteration == refinementIterations {
                let finalResidual = zip(targets, cascadeResponse(x)).map { $0 - $1 }
                if maxError(finalResidual) < bestError { best = x }
            }
        }
        return best
    }

    /// Minimises |J x - rhs|^2 + lambda |x|^2 via the normal equations and Gaussian elimination with
    /// partial pivoting. The tiny ridge keeps the system solvable when two filters nearly coincide.
    private static func solveLeastSquares(_ j: [Double], rows m: Int, cols k: Int, rhs: [Double]) -> [Double] {
        var a = [Double](repeating: 0, count: k * k)
        var b = [Double](repeating: 0, count: k)
        for r in 0..<m {
            for c1 in 0..<k {
                let v = j[r * k + c1]
                b[c1] += v * rhs[r]
                for c2 in 0..<k { a[c1 * k + c2] += v * j[r * k + c2] }
            }
        }
        var trace = 0.0
        for i in 0..<k { trace += a[i * k + i] }
        let ridge = 1e-9 * max(trace / Double(max(k, 1)), 1e-12)
        for i in 0..<k { a[i * k + i] += ridge }

        for col in 0..<k {
            var pivot = col
            for r in (col + 1)..<k where abs(a[r * k + col]) > abs(a[pivot * k + col]) { pivot = r }
            if pivot != col {
                for c in 0..<k { a.swapAt(col * k + c, pivot * k + c) }
                b.swapAt(col, pivot)
            }
            let d = a[col * k + col]
            guard abs(d) > 1e-300 else { continue }
            for r in (col + 1)..<k {
                let f = a[r * k + col] / d
                if f == 0 { continue }
                for c in col..<k { a[r * k + c] -= f * a[col * k + c] }
                b[r] -= f * b[col]
            }
        }
        var x = [Double](repeating: 0, count: k)
        for r in stride(from: k - 1, through: 0, by: -1) {
            var s = b[r]
            for c in (r + 1)..<k { s -= a[r * k + c] * x[c] }
            let d = a[r * k + r]
            x[r] = abs(d) > 1e-300 ? s / d : 0
        }
        return x
    }
}
