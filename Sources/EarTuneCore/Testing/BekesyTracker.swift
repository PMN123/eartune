import Foundation

// MARK: - Tracker

public struct BekesyConfiguration: Equatable, Sendable {
    public var startLevelDBFS: Double = -60
    public var minLevelDBFS: Double = -110
    public var maxLevelDBFS: Double = -15
    /// dB per second until the first reversal.
    public var initialRateDBPerSecond: Double = 5
    /// dB per second after the first reversal.
    public var rateDBPerSecond: Double = 2.5
    public var reversalsToFinish: Int = 8
    /// The threshold is the mean of this many of the most recent reversal levels.
    public var reversalsToAverage: Int = 6
    /// Seconds spent at the ceiling without a hold before the band counts as "no response".
    public var noResponseSeconds: Double = 3
    /// A track that has not converged by now ends with whatever it has.
    public var maxDurationSeconds: Double = 40
    /// Minimum reversals needed to accept a result when the time cap is hit.
    public var minReversalsOnTimeout: Int = 3

    public init() {}
    public static let standard = BekesyConfiguration()
}

/// Bekesy tracking for one ear at one frequency. The caller feeds it elapsed time and whether the listener is
/// holding the button (= hears the tone). The level falls while held and rises while released; a threshold
/// estimate is the mean of the last reversal levels.
///
/// Pure logic with no clock of its own, so it can be simulated faster than real time.
public struct BekesyTracker: Equatable, Sendable {
    public enum Outcome: Equatable, Sendable {
        case threshold(Double)
        case noResponse
    }

    public let configuration: BekesyConfiguration
    /// Current tone level, dBFS peak. Play this.
    public private(set) var level: Double
    /// Levels at which the direction changed, in order.
    public private(set) var reversals: [Double] = []
    public private(set) var elapsed: Double = 0
    public private(set) var outcome: Outcome?

    private var holdingBefore: Bool?
    private var timeAtCeiling: Double = 0

    public init(configuration: BekesyConfiguration = .standard) {
        self.configuration = configuration
        self.level = configuration.startLevelDBFS
    }

    public var isFinished: Bool { outcome != nil }

    /// Threshold in dBFS, or nil if there was no usable response (or the track is still running).
    public var thresholdDBFS: Double? {
        if case .threshold(let t)? = outcome { return t }
        return nil
    }

    /// 0...1, by reversals collected.
    public var progress: Double {
        isFinished ? 1 : min(1, Double(reversals.count) / Double(configuration.reversalsToFinish))
    }

    /// Advance by `dt` seconds. `holding` is the button state during that interval.
    public mutating func update(dt: Double, holding: Bool) {
        guard outcome == nil, dt > 0 else { return }
        let c = configuration
        elapsed += dt

        // A reversal is a change of direction. The first sample only establishes the direction.
        if let before = holdingBefore, before != holding {
            reversals.append(level)
        }
        holdingBefore = holding

        let rate = reversals.isEmpty ? c.initialRateDBPerSecond : c.rateDBPerSecond
        level += (holding ? -rate : rate) * dt
        level = min(max(level, c.minLevelDBFS), c.maxLevelDBFS)

        if !holding && level >= c.maxLevelDBFS {
            timeAtCeiling += dt
        } else {
            timeAtCeiling = 0
        }

        if timeAtCeiling >= c.noResponseSeconds {
            outcome = .noResponse
        } else if reversals.count >= c.reversalsToFinish {
            outcome = .threshold(mean(ofLast: c.reversalsToAverage))
        } else if elapsed >= c.maxDurationSeconds {
            outcome = reversals.count >= c.minReversalsOnTimeout
                ? .threshold(mean(ofLast: c.reversalsToAverage))
                : .noResponse
        }
    }

    private func mean(ofLast n: Int) -> Double {
        let tail = reversals.suffix(n)
        return tail.reduce(0, +) / Double(tail.count)
    }
}

// MARK: - Test plan

/// Order of the threshold test and how its results become an `Audiogram`.
public enum HearingTestPlan {
    /// Mid frequencies first (where hearing is most reliable), then bass.
    public static let bandOrder: [Double] = [1000, 2000, 3000, 4000, 6000, 8000, 500, 250, 125, 63]

    public struct Step: Equatable, Hashable, Sendable {
        public var band: Double
        public var ear: Ear
        public init(band: Double, ear: Ear) {
            self.band = band
            self.ear = ear
        }
    }

    /// Left then right for each band, in `bandOrder`. Bands not mentioned there follow in ascending order.
    public static func steps(bands: [Double] = HearingProfile.standardBands) -> [Step] {
        let ordered = bandOrder.filter { bands.contains($0) }
        let rest = bands.filter { !bandOrder.contains($0) }.sorted()
        return (ordered + rest).flatMap { [Step(band: $0, ear: .left), Step(band: $0, ear: .right)] }
    }

    /// Assembles results (keyed by band frequency; a missing key means no response) into an audiogram whose
    /// arrays follow `bands` order, not test order.
    public static func audiogram(bands: [Double] = HearingProfile.standardBands,
                                 left: [Double: Double], right: [Double: Double],
                                 mode: ListeningMode?, systemVolume: Float?,
                                 date: Date = .now) -> Audiogram {
        Audiogram(bands: bands,
                  leftDBFS: bands.map { left[$0] },
                  rightDBFS: bands.map { right[$0] },
                  date: date, mode: mode, systemVolume: systemVolume)
    }
}

// MARK: - Audiogram analysis

public enum AudiogramAnalysis {
    /// Thresholds as "dB above your best threshold" (0 = best hearing found in either ear, larger = worse).
    public static func dBAboveBest(_ a: Audiogram) -> (left: [Double?], right: [Double?]) {
        let all = (a.leftDBFS + a.rightDBFS).compactMap { $0 }
        guard let best = all.min() else {
            return (a.leftDBFS.map { _ in nil }, a.rightDBFS.map { _ in nil })
        }
        return (a.leftDBFS.map { $0.map { $0 - best } }, a.rightDBFS.map { $0.map { $0 - best } })
    }

    public struct BandGroup: Equatable, Sendable {
        public var name: String
        public var bands: [Double]
        /// Mean interaural difference (right minus left, dB), nil if no band had both ears.
        public var meanDifferenceDB: Double?
    }

    /// Bass (up to 250 Hz), mids (500 Hz - 2 kHz), treble (3 kHz and up).
    public static func groups(_ a: Audiogram) -> [BandGroup] {
        let diffs = a.interauralDifferenceDB
        func group(_ name: String, _ test: (Double) -> Bool) -> BandGroup {
            let idx = a.bands.indices.filter { test(a.bands[$0]) }
            let values = idx.compactMap { diffs[$0] }
            return BandGroup(name: name, bands: idx.map { a.bands[$0] },
                             meanDifferenceDB: values.isEmpty ? nil : values.reduce(0, +) / Double(values.count))
        }
        return [group("bass") { $0 <= 250 },
                group("mids") { $0 > 250 && $0 <= 2000 },
                group("treble") { $0 > 2000 }]
    }

    /// Describe the relative test levels without prescribing a gain.
    public static func summary(_ a: Audiogram) -> String {
        let groups = groups(a).filter { $0.meanDifferenceDB != nil }
        guard !groups.isEmpty else { return "Not enough data from both ears to compare them." }

        let overall = groups.compactMap(\.meanDifferenceDB).reduce(0, +) / Double(groups.count)
        let rightIsHigher = overall >= 0
        let sign: Double = rightIsHigher ? 1 : -1
        let largest = groups.compactMap { $0.meanDifferenceDB }.map { abs($0) }.max() ?? 0
        if largest < 2 {
            return "Average test levels in each band group differ by less than 2 dB."
        }

        let parts = groups.map { g -> String in
            let v = (g.meanDifferenceDB ?? 0) * sign
            var label = "\(signed(v)) dB in \(g.name)"
            if g.name == "bass", let lo = g.bands.min(), let hi = g.bands.max() {
                label += " (\(rangeLabel(lo, hi)))"
            }
            return label
        }
        let side = rightIsHigher ? "Right" : "Left"
        let other = rightIsHigher ? "left" : "right"
        return "\(side) test level averaged \(parts.joined(separator: ", ")) vs \(other)."
    }

    static func signed(_ v: Double) -> String {
        let r = Int(v.rounded())
        if r == 0 { return "0" }
        return r > 0 ? "+\(r)" : "\u{2212}\(-r)"
    }

    static func rangeLabel(_ lo: Double, _ hi: Double) -> String {
        func n(_ f: Double) -> String { f >= 1000 ? "\(trim(f / 1000)) kHz" : "\(trim(f)) Hz" }
        func trim(_ x: Double) -> String { x == x.rounded() ? String(Int(x)) : String(format: "%g", x) }
        if hi < 1000 { return "\(trim(lo))\u{2013}\(trim(hi)) Hz" }
        if lo >= 1000 { return "\(trim(lo / 1000))\u{2013}\(trim(hi / 1000)) kHz" }
        return "\(n(lo))\u{2013}\(n(hi))"
    }
}
