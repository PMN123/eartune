import Foundation

/// Manually selected EQ presets. They never change the device configuration.
public enum ListeningMode: String, Codable, CaseIterable, Identifiable, CodingKeyRepresentable, Sendable {
    case off
    case noiseCancellation
    case transparency
    case adaptive

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .off: "Off"
        case .noiseCancellation: "Noise Cancellation"
        case .transparency: "Transparency"
        case .adaptive: "Adaptive"
        }
    }

    public var shortLabel: String {
        switch self {
        case .noiseCancellation: "Noise Canc."
        default: label
        }
    }
}

public enum Ear: String, Codable, CaseIterable, Sendable {
    case left, right
}

/// Raw result of the threshold test. Levels are dBFS of the test tone's peak amplitude, so they are only
/// comparable between ears and between tests run at the same system volume on the same earphones.
public struct Audiogram: Codable, Equatable, Sendable {
    public var bands: [Double]
    public var leftDBFS: [Double?]
    public var rightDBFS: [Double?]
    public var date: Date
    public var mode: ListeningMode?
    /// System output volume (0...1) when the test ran, if known.
    public var systemVolume: Float?

    public init(bands: [Double], leftDBFS: [Double?], rightDBFS: [Double?], date: Date = .now,
                mode: ListeningMode? = nil, systemVolume: Float? = nil) {
        self.bands = bands
        self.leftDBFS = leftDBFS
        self.rightDBFS = rightDBFS
        self.date = date
        self.mode = mode
        self.systemVolume = systemVolume
    }

    /// Right-minus-left threshold difference per band (positive = right ear is less sensitive).
    public var interauralDifferenceDB: [Double?] {
        zip(leftDBFS, rightDBFS).map { l, r in
            guard let l, let r else { return nil }
            return r - l
        }
    }

    /// Scale the difference to get a starting point for the manual balance sliders.
    public func suggestedBalanceDB(factor: Double = 0.5) -> [Double] {
        interauralDifferenceDB.map { ($0 ?? 0) * factor }
    }
}

/// Positive balance boosts the right channel. Negative balance boosts the left.
public struct HearingProfile: Codable, Equatable, Sendable {
    public static let standardBands: [Double] = [63, 125, 250, 500, 1000, 2000, 3000, 4000, 6000, 8000]
    public static let maxBoostDB: Double = 24

    public var bands: [Double]
    /// Balance used when no measurement exists for the current listening mode.
    public var balanceDB: [Double]
    /// Balance measured in a specific listening mode.
    public var modeBalanceDB: [ListeningMode: [Double]]
    /// Common EQ applied to both ears (manual tone shaping), dB per band.
    public var toneDB: [Double]
    /// Multiplier on balance, 0...1.5.
    public var strength: Double
    public var audiogram: Audiogram?
    public var updatedAt: Date

    public init(bands: [Double] = HearingProfile.standardBands) {
        self.bands = bands
        self.balanceDB = Array(repeating: 0, count: bands.count)
        self.modeBalanceDB = [:]
        self.toneDB = Array(repeating: 0, count: bands.count)
        self.strength = 1
        self.audiogram = nil
        self.updatedAt = .now
    }

    public var isFlat: Bool {
        balanceDB.allSatisfy { $0 == 0 } && toneDB.allSatisfy { $0 == 0 }
            && modeBalanceDB.values.allSatisfy { $0.allSatisfy { $0 == 0 } }
    }

    /// The balance that applies in `mode`, falling back to the default balance.
    public func balance(for mode: ListeningMode?) -> [Double] {
        if let mode, let b = modeBalanceDB[mode], b.count == bands.count { return b }
        return balanceDB
    }

    public func hasMeasurement(for mode: ListeningMode) -> Bool {
        modeBalanceDB[mode] != nil
    }

    /// Per-ear EQ gains (dB per band) to apply in `mode`.
    public func earGains(for mode: ListeningMode?) -> (left: [Double], right: [Double]) {
        let b = balance(for: mode)
        var left: [Double] = []
        var right: [Double] = []
        for i in bands.indices {
            let s = b[i] * strength
            let tone = toneDB[i]
            left.append(min(tone + max(-s, 0), Self.maxBoostDB))
            right.append(min(tone + max(s, 0), Self.maxBoostDB))
        }
        return (left, right)
    }

    /// Largest boost either ear gets in `mode`; used for automatic headroom.
    public func maxGainDB(for mode: ListeningMode?) -> Double {
        let g = earGains(for: mode)
        return max(0, (g.left + g.right).max() ?? 0)
    }
}

public struct AppSettings: Codable, Equatable, Sendable {
    /// Apply the profile to system audio.
    public var enabled: Bool = false
    /// UID of the output device the profile applies to (the earphones).
    public var targetDeviceUID: String?
    public var targetDeviceName: String?
    /// Pre-attenuate by the largest boost so the EQ can't clip.
    public var autoHeadroom: Bool = true
    /// Pre-gain in dB when `autoHeadroom` is off.
    public var manualPreampDB: Double = 0
    public var limiterEnabled: Bool = true
    /// Last selected balance preset.
    public var manualMode: ListeningMode? = nil

    public init() {}
}
