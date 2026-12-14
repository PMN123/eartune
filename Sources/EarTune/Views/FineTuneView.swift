import Charts
import EarTuneCore
import SwiftUI

struct FineTuneView: View {
    @EnvironmentObject private var model: AppModel
    @State private var slot: ListeningMode?
    @State private var initialized = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    Text("Play some music; changes apply live.")
                        .foregroundStyle(.secondary)
                    Spacer()
                    CompareButton(title: "Hold to compare", systemImage: "ear.badge.waveform",
                               isPressed: $model.comparingOriginal)
                        .disabled(!model.status.isActive)
                        .opacity(model.status.isActive ? 1 : 0.5)
                }

                Picker("Balance for", selection: $slot) {
                    Text("Default").tag(ListeningMode?.none)
                    ForEach(ListeningMode.allCases) { mode in
                        Text(mode.label).tag(ListeningMode?.some(mode))
                    }
                }
                .pickerStyle(.segmented)

                GroupBox {
                    EarCurvesChart(profile: model.profile, mode: slot)
                        .frame(height: 210)
                        .padding(6)
                }

                bandGrid

                outputBox
            }
            .padding(24)
            .frame(maxWidth: 820, alignment: .leading)
        }
        .navigationTitle("Fine-Tune")
        .onAppear {
            guard !initialized else { return }
            initialized = true
            if let mode = model.effectiveMode, model.profile.hasMeasurement(for: mode) { slot = mode }
        }
    }

    private var bandGrid: some View {
        GroupBox {
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 8) {
                GridRow {
                    Text("Band").font(.caption).foregroundStyle(.secondary)
                    Text("Balance  (← left ear louder · right ear louder →)").font(.caption).foregroundStyle(.secondary)
                    Text("").gridCellUnsizedAxes(.horizontal)
                    Text("Tone (both ears)").font(.caption).foregroundStyle(.secondary)
                    Text("").gridCellUnsizedAxes(.horizontal)
                }
                ForEach(model.profile.bands.indices, id: \.self) { i in
                    GridRow {
                        Text(Self.bandLabel(model.profile.bands[i]))
                            .monospacedDigit()
                            .frame(width: 60, alignment: .leading)
                        Slider(value: balanceBinding(i), in: -30...30, step: 0.5)
                            .frame(minWidth: 260)
                        Text(Self.balanceText(model.profile.balance(for: slot)[i]))
                            .monospacedDigit()
                            .frame(width: 64, alignment: .trailing)
                        Slider(value: toneBinding(i), in: -12...12, step: 0.5)
                            .frame(minWidth: 140)
                        Text(String(format: "%+.1f", model.profile.toneDB[i]))
                            .monospacedDigit()
                            .frame(width: 44, alignment: .trailing)
                    }
                }
            }
            .padding(8)

            HStack {
                Text("Strength")
                Slider(value: $model.profile.strength, in: 0...1.5, step: 0.05)
                    .frame(maxWidth: 260)
                Text("\(Int((model.profile.strength * 100).rounded()))%").monospacedDigit().frame(width: 44)
                Spacer()
                Button("Reset balance") { resetBalance() }
                Button("Reset tone") {
                    model.profile.toneDB = Array(repeating: 0, count: model.profile.bands.count)
                }
            }
            .padding([.horizontal, .bottom], 8)
        }
    }

    private var outputBox: some View {
        GroupBox("Loudness & safety") {
            VStack(alignment: .leading, spacing: 10) {
                Toggle("Automatic headroom (lowers overall level by the biggest boost so nothing distorts)",
                       isOn: $model.settings.autoHeadroom)
                if !model.settings.autoHeadroom {
                    HStack {
                        Text("Pre-gain")
                        Slider(value: $model.settings.manualPreampDB, in: -24...0, step: 0.5)
                            .frame(maxWidth: 260)
                        Text(String(format: "%.1f dB", model.settings.manualPreampDB)).monospacedDigit()
                    }
                    Text("Less negative = louder, but the limiter works harder on bass-heavy music.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text(String(format: "Current headroom: %.1f dB. This reduces the level before applying the EQ.",
                                -model.profile.maxGainDB(for: model.effectiveMode)))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Toggle("Stereo peak limiter", isOn: $model.settings.limiterEnabled)
                Text("Start at low volume. Gain changes can raise the output level. Stop if the sound feels uncomfortable.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Bindings

    private func balanceBinding(_ i: Int) -> Binding<Double> {
        Binding(
            get: { model.profile.balance(for: slot)[i] },
            set: { value in
                var profile = model.profile
                if let slot {
                    var balance = profile.balance(for: slot)
                    balance[i] = value
                    profile.modeBalanceDB[slot] = balance
                } else {
                    profile.balanceDB[i] = value
                }
                profile.updatedAt = .now
                model.profile = profile
            }
        )
    }

    private func toneBinding(_ i: Int) -> Binding<Double> {
        Binding(get: { model.profile.toneDB[i] }, set: { model.profile.toneDB[i] = $0 })
    }

    private func resetBalance() {
        var profile = model.profile
        if let slot {
            profile.modeBalanceDB[slot] = nil
        } else {
            profile.balanceDB = Array(repeating: 0, count: profile.bands.count)
        }
        model.profile = profile
    }

    static func bandLabel(_ hz: Double) -> String {
        hz >= 1000 ? String(format: hz.truncatingRemainder(dividingBy: 1000) == 0 ? "%.0f kHz" : "%.1f kHz", hz / 1000)
                   : String(format: "%.0f Hz", hz)
    }

    static func balanceText(_ db: Double) -> String {
        if abs(db) < 0.05 { return "centre" }
        return db > 0 ? String(format: "R +%.1f", db) : String(format: "L +%.1f", -db)
    }
}

/// Each ear's actual EQ curve (what the filters do), with the target points.
struct EarCurvesChart: View {
    let profile: HearingProfile
    let mode: ListeningMode?

    private struct Point: Identifiable {
        let ear: String
        let frequency: Double
        let gain: Double
        var id: String { "\(ear)-\(frequency)" }
    }

    var body: some View {
        let (curves, targets) = compute()
        Chart {
            ForEach(curves) { p in
                LineMark(x: .value("Hz", p.frequency), y: .value("dB", p.gain))
                    .foregroundStyle(by: .value("Ear", p.ear))
                    .interpolationMethod(.monotone)
            }
            ForEach(targets) { p in
                PointMark(x: .value("Hz", p.frequency), y: .value("dB", p.gain))
                    .foregroundStyle(by: .value("Ear", p.ear))
                    .symbolSize(28)
            }
            RuleMark(y: .value("0", 0)).foregroundStyle(.secondary.opacity(0.4))
        }
        .chartForegroundStyleScale(["Left": Color.blue, "Right": Color.red])
        .chartXScale(domain: 30...16_000, type: .log)
        .chartXAxis {
            AxisMarks(values: [63, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]) { value in
                AxisGridLine()
                AxisValueLabel {
                    if let hz = value.as(Double.self) {
                        Text(hz >= 1000 ? "\(Int(hz / 1000))k" : "\(Int(hz))")
                    }
                }
            }
        }
        .chartYAxisLabel("Boost (dB)")
    }

    private func compute() -> ([Point], [Point]) {
        let gains = profile.earGains(for: mode)
        let rate = 48_000.0
        let left = EQDesigner.design(bandFrequencies: profile.bands, targetGainsDB: gains.left, sampleRate: rate)
        let right = EQDesigner.design(bandFrequencies: profile.bands, targetGainsDB: gains.right, sampleRate: rate)
        var curves: [Point] = []
        let steps = 90
        for k in 0...steps {
            let f = 30 * pow(16_000.0 / 30, Double(k) / Double(steps))
            curves.append(Point(ear: "Left", frequency: f, gain: EQDesigner.responseDB(left, frequency: f, sampleRate: rate)))
            curves.append(Point(ear: "Right", frequency: f, gain: EQDesigner.responseDB(right, frequency: f, sampleRate: rate)))
        }
        var targets: [Point] = []
        for (i, f) in profile.bands.enumerated() {
            targets.append(Point(ear: "Left", frequency: f, gain: gains.left[i]))
            targets.append(Point(ear: "Right", frequency: f, gain: gains.right[i]))
        }
        return (curves, targets)
    }
}
