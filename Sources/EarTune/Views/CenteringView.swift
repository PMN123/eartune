import CoreAudio
import EarTuneCore
import SwiftUI

// MARK: - Model

@MainActor @Observable
final class CenteringModel {
    enum Phase: Equatable { case checklist, centering, done }

    static let balanceRange: ClosedRange<Double> = -30...30
    static let loudnessRange: ClosedRange<Double> = -60 ... -12
    static let defaultLoudness: Double = -30
    static let fineStep = 0.5
    static let coarseStep = 2.0

    @ObservationIgnored var bands: [Double] = HearingProfile.standardBands
    @ObservationIgnored var initialBalance: [Double] = []
    @ObservationIgnored var deviceID: AudioDeviceID?
    @ObservationIgnored var mode: ListeningMode?
    @ObservationIgnored var onActiveChange: (Bool) -> Void = { _ in }
    @ObservationIgnored var onSave: ([Double]) -> Void = { _ in }

    private(set) var phase: Phase = .checklist
    private(set) var bandIndex = 0
    private(set) var balances: [Double] = []
    private(set) var errorMessage: String?
    private(set) var loudness = CenteringModel.defaultLoudness

    @ObservationIgnored private let player = TestSignalPlayer()
    @ObservationIgnored private var active = false
    @ObservationIgnored private let keyMonitor = LocalKeyMonitor()

    init() {}

    deinit { player.stop() }

    // MARK: Derived

    var bandCount: Int { bands.count }
    var currentBand: Double { bands.indices.contains(bandIndex) ? bands[bandIndex] : 0 }
    var isLastBand: Bool { bandIndex >= bands.count - 1 }

    var balance: Double { balances.indices.contains(bandIndex) ? balances[bandIndex] : 0 }

    /// How far the balance can go before the boosted ear would pass the -12 dBFS output ceiling.
    var balanceLimit: Double {
        max(0, min(Self.balanceRange.upperBound, TestSignals.maxLevelDBFS - loudness))
    }

    var atOutputLimit: Bool { abs(balance) >= balanceLimit - 0.001 && balanceLimit < Self.balanceRange.upperBound }

    var leftBoostDB: Double { max(-balance, 0) }
    var rightBoostDB: Double { max(balance, 0) }

    // MARK: Setup

    func sync(bands: [Double], initialBalance: [Double], deviceID: AudioDeviceID?, mode: ListeningMode?,
              onActiveChange: @escaping (Bool) -> Void, onSave: @escaping ([Double]) -> Void) {
        self.bands = bands
        self.initialBalance = initialBalance
        self.deviceID = deviceID
        self.mode = mode
        self.onActiveChange = onActiveChange
        self.onSave = onSave
    }

    private func resetBalances() {
        balances = bands.indices.map { clamp(initialValue(for: $0)) }
        bandIndex = 0
    }

    private func initialValue(for index: Int) -> Double {
        initialBalance.indices.contains(index) ? initialBalance[index] : 0
    }

    private func clamp(_ s: Double) -> Double {
        let limit = balanceLimit
        guard s.isFinite else { return 0 }
        return min(max(s, -limit), limit)
    }

    // MARK: Flow

    func begin() {
        errorMessage = nil
        guard !bands.isEmpty else { return }
        do {
            try player.start(deviceID: deviceID)
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        player.onUnexpectedStop = { [weak self] in
            Task { @MainActor in self?.handleUnexpectedStop() }
        }
        resetBalances()
        setActive(true)
        phase = .centering
        startKeyMonitor()
        applySound()
    }

    private func startKeyMonitor() {
        keyMonitor.start { [weak self] event in
            // Left / right arrow (key codes 123 / 124). Shift = coarse step. Other modifiers pass through.
            guard let self, self.phase == .centering, event.type == .keyDown,
                  event.keyCode == 123 || event.keyCode == 124,
                  event.modifierFlags.intersection([.command, .option, .control]).isEmpty else { return false }
            let step = event.modifierFlags.contains(.shift) ? Self.coarseStep : Self.fineStep
            self.nudge(by: event.keyCode == 123 ? -step : step)
            return true
        }
    }

    func setBalance(_ value: Double) {
        guard balances.indices.contains(bandIndex) else { return }
        let rounded = (value / Self.fineStep).rounded() * Self.fineStep
        let next = clamp(rounded)
        guard next != balances[bandIndex] else { return }
        balances[bandIndex] = next
        applySound()
    }

    func nudge(by delta: Double) {
        setBalance(balance + delta)
    }

    func setLoudness(_ value: Double) {
        let next = min(max(value.rounded(), Self.loudnessRange.lowerBound), Self.loudnessRange.upperBound)
        guard next != loudness else { return }
        loudness = next
        // Keep "boost = balance" honest: the louder ear may not pass the ceiling.
        if balances.indices.contains(bandIndex) { balances[bandIndex] = clamp(balances[bandIndex]) }
        applySound()
    }

    func next() {
        if isLastBand {
            finish()
        } else {
            bandIndex += 1
            applySound()
        }
    }

    func back() {
        guard bandIndex > 0 else { return }
        bandIndex -= 1
        applySound()
    }

    /// Puts this band back to its starting value and replays the sound from the beginning.
    func redo() {
        guard balances.indices.contains(bandIndex) else { return }
        balances[bandIndex] = clamp(initialValue(for: bandIndex))
        player.silence()
        applySound()
    }

    func cancel() {
        player.stop()
        keyMonitor.stop()
        phase = .checklist
        bandIndex = 0
        setActive(false)
    }

    func shutdown() {
        player.stop()
        keyMonitor.stop()
        setActive(false)
    }

    func startOver() {
        phase = .checklist
        bandIndex = 0
        resetBalances()
    }

    private func finish() {
        player.stop()
        keyMonitor.stop()
        phase = .done
        setActive(false)
        onSave(balances)
    }

    private func applySound() {
        guard phase == .centering, bands.indices.contains(bandIndex) else { return }
        let s = balance
        // Positive s boosts the RIGHT ear above the base level, negative s boosts the LEFT; the other ear stays
        // at base. Same convention as HearingProfile.earGains.
        player.setNoise(centerFrequency: bands[bandIndex],
                        leftDBFS: loudness + max(-s, 0),
                        rightDBFS: loudness + max(s, 0))
    }

    private func handleUnexpectedStop() {
        guard phase == .centering else { return }
        cancel()
        errorMessage = "The audio output stopped (the earphones may have disconnected). Reconnect them and start again."
    }

    private func setActive(_ value: Bool) {
        guard value != active else { return }
        active = value
        onActiveChange(value)
    }
}

// MARK: - View

struct CenteringView: View {
    let bands: [Double]
    let initialBalance: [Double]
    let deviceID: AudioDeviceID?
    let deviceName: String
    let mode: ListeningMode?
    var onActiveChange: (Bool) -> Void
    var onSave: ([Double]) -> Void

    @State private var model = CenteringModel()
    @FocusState private var focused: Bool

    init(bands: [Double], initialBalance: [Double], deviceID: AudioDeviceID?, deviceName: String,
         mode: ListeningMode?, onActiveChange: @escaping (Bool) -> Void, onSave: @escaping ([Double]) -> Void) {
        self.bands = bands
        self.initialBalance = initialBalance
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.mode = mode
        self.onActiveChange = onActiveChange
        self.onSave = onSave
    }

    var body: some View {
        // Keep the model's configuration current without touching observed state.
        let _ = model.sync(bands: bands, initialBalance: initialBalance, deviceID: deviceID, mode: mode,
                           onActiveChange: onActiveChange, onSave: onSave)
        VStack(alignment: .leading, spacing: 0) {
            switch model.phase {
            case .checklist:
                TestChecklistView(title: "Centre the sound",
                                  subtitle: "For each pitch, you balance the two ears until the sound sits in the middle of your head.",
                                  deviceName: deviceName, mode: mode,
                                  errorMessage: model.errorMessage,
                                  onStart: { model.begin() })
            case .centering:
                centering
            case .done:
                done
            }
        }
        .padding(24)
        .frame(minWidth: 520, minHeight: 560, alignment: .top)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onKeyPress(keys: [.leftArrow, .rightArrow], phases: [.down, .repeat]) { press in
            guard model.phase == .centering else { return .ignored }
            let step = press.modifiers.contains(.shift) ? CenteringModel.coarseStep : CenteringModel.fineStep
            model.nudge(by: press.key == .leftArrow ? -step : step)
            return .handled
        }
        .onAppear { focused = true }
        .onChange(of: model.phase) { _, _ in focused = true }
        .onChange(of: deviceID) { _, _ in
            if model.phase == .centering { model.cancel() }
        }
        .onDisappear { model.shutdown() }
    }

    // MARK: Centering step

    private var centering: some View {
        VStack(spacing: 16) {
            VStack(spacing: 6) {
                HStack {
                    Text("Band \(model.bandIndex + 1) of \(model.bandCount)")
                        .font(.subheadline).foregroundStyle(.secondary)
                    Spacer()
                    if let mode {
                        Text("Measuring for: \(mode.label)").font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                progressDots
            }

            Text(TestBand.name(model.currentBand))
                .font(.title.bold())

            HeadBalanceView(balance: model.balance, range: CenteringModel.balanceRange)
                .frame(height: 170)

            Text("Drag the slider until the sound sits in the middle of your head.")
                .font(.headline)
                .multilineTextAlignment(.center)

            balanceControl

            loudnessControl

            Spacer(minLength: 0)

            HStack {
                Button("Cancel", role: .cancel) { model.cancel() }
                    .focusable(false)
                Spacer()
                Button { model.back() } label: { Label("Back", systemImage: "chevron.left") }
                    .disabled(model.bandIndex == 0)
                    .focusable(false)
                Button { model.redo() } label: { Label("Redo", systemImage: "arrow.counterclockwise") }
                    .help("Put this band back to its starting value and replay the sound")
                    .focusable(false)
                Button { model.next() } label: {
                    Label(model.isLastBand ? "Finish" : "Next", systemImage: model.isLastBand ? "checkmark" : "chevron.right")
                        .labelStyle(.titleAndIcon)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .focusable(false)
            }
        }
    }

    private var progressDots: some View {
        HStack(spacing: 8) {
            ForEach(0..<model.bandCount, id: \.self) { i in
                Circle()
                    .fill(i <= model.bandIndex ? Color.accentColor : Color.secondary.opacity(0.3))
                    .frame(width: i == model.bandIndex ? 12 : 9, height: i == model.bandIndex ? 12 : 9)
                    .overlay {
                        if i == model.bandIndex {
                            Circle().strokeBorder(Color.accentColor.opacity(0.35), lineWidth: 4).frame(width: 18, height: 18)
                        }
                    }
                    .frame(width: 18, height: 18)
                    .accessibilityLabel("Band \(i + 1)")
            }
        }
        .animation(.easeOut(duration: 0.15), value: model.bandIndex)
    }

    private var balanceBinding: Binding<Double> {
        Binding(get: { model.balance }, set: { model.setBalance($0) })
    }

    private var loudnessBinding: Binding<Double> {
        Binding(get: { model.loudness }, set: { model.setLoudness($0) })
    }

    private var balanceControl: some View {
        VStack(spacing: 4) {
            HStack {
                Text("Boost left").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Text(balanceDescription).font(.subheadline.monospacedDigit().weight(.semibold))
                Spacer()
                Text("Boost right").font(.caption).foregroundStyle(.secondary)
            }
            Slider(value: balanceBinding, in: CenteringModel.balanceRange) { Text("Balance") }
                .labelsHidden()
                .focusable(false)
            HStack {
                Text("\u{2190} \u{2192} nudge 0.5 dB \u{00B7} hold \u{21E7} for 2 dB")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                if model.atOutputLimit {
                    Label("At the output limit. Lower the loudness to go further.", systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
        }
    }

    private var balanceDescription: String {
        let b = model.balance
        if abs(b) < 0.05 { return "Balanced (0 dB)" }
        return String(format: "%@ ear +%.1f dB", b > 0 ? "Right" : "Left", abs(b))
    }

    private var loudnessControl: some View {
        VStack(spacing: 2) {
            HStack {
                Label("Loudness", systemImage: "speaker.wave.2").font(.subheadline)
                Spacer()
                Text("\(Int(model.loudness)) dBFS").font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
            }
            Slider(value: loudnessBinding, in: CenteringModel.loudnessRange) { Text("Loudness") }
                .labelsHidden()
                .focusable(false)
            Text("Set this to how loud you normally listen.")
                .font(.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: Done

    private var done: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Balance saved", systemImage: "checkmark.circle.fill")
                .font(.title2.bold())
                .foregroundStyle(.green)
            if let mode {
                Text("Measured for: \(mode.label)").foregroundStyle(.secondary)
            }
            VStack(spacing: 0) {
                ForEach(Array(model.bands.enumerated()), id: \.offset) { i, band in
                    HStack {
                        Text(TestBand.name(band))
                        Spacer()
                        Text(summary(model.balances.indices.contains(i) ? model.balances[i] : 0))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 6)
                    if i < model.bands.count - 1 { Divider() }
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 6)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
            Spacer(minLength: 0)
            HStack {
                Spacer()
                Button("Measure again") { model.startOver() }
            }
        }
    }

    private func summary(_ b: Double) -> String {
        if abs(b) < 0.05 { return "balanced" }
        return String(format: "%@ ear +%.1f dB", b > 0 ? "right" : "left", abs(b))
    }
}

// MARK: - Head visual

/// Top-down head with an ear on each side. The ear that is being boosted glows, and the marker moves toward
/// it. A dashed line marks the middle, which is where the sound should end up.
private struct HeadBalanceView: View {
    let balance: Double
    let range: ClosedRange<Double>

    private var fraction: Double { max(-1, min(1, balance / range.upperBound)) }
    private var leftGlow: Double { max(-fraction, 0) }
    private var rightGlow: Double { max(fraction, 0) }

    var body: some View {
        GeometryReader { geo in
            let w = min(geo.size.width, 260)
            let headW = w * 0.52
            let headH = geo.size.height * 0.92
            let cx = geo.size.width / 2
            let cy = geo.size.height / 2
            ZStack {
                // Ears
                ear(glow: leftGlow, label: "L")
                    .position(x: cx - headW / 2 - 8, y: cy)
                ear(glow: rightGlow, label: "R")
                    .position(x: cx + headW / 2 + 8, y: cy)

                // Head and nose
                Ellipse()
                    .fill(.quaternary.opacity(0.6))
                    .overlay(Ellipse().strokeBorder(Color.secondary.opacity(0.5), lineWidth: 1.5))
                    .frame(width: headW, height: headH)
                    .position(x: cx, y: cy)
                Image(systemName: "triangle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(Color.secondary.opacity(0.5))
                    .position(x: cx, y: cy - headH / 2 - 2)

                // Middle line
                Path { p in
                    p.move(to: CGPoint(x: cx, y: cy - headH / 2 + 10))
                    p.addLine(to: CGPoint(x: cx, y: cy + headH / 2 - 10))
                }
                .stroke(Color.secondary.opacity(0.6), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))

                // Sound marker
                let travel = headW / 2 - 22
                ZStack {
                    Circle().fill(Color.accentColor.opacity(0.22)).frame(width: 40, height: 40)
                    Circle().fill(Color.accentColor).frame(width: 16, height: 16)
                }
                .position(x: cx + CGFloat(fraction) * travel, y: cy)
                .animation(.easeOut(duration: 0.12), value: balance)
            }
        }
        .accessibilityElement()
        .accessibilityLabel("Sound position")
        .accessibilityValue(balance == 0 ? "Centred" : (balance > 0 ? "Boosting right ear" : "Boosting left ear"))
    }

    private func ear(glow: Double, label: String) -> some View {
        VStack(spacing: 4) {
            Capsule()
                .fill(Color.accentColor.opacity(0.18 + 0.82 * glow))
                .overlay(Capsule().strokeBorder(Color.secondary.opacity(0.5), lineWidth: 1.5))
                .frame(width: 18, height: 54)
            Text(label).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
        }
        .animation(.easeOut(duration: 0.12), value: glow)
    }
}
