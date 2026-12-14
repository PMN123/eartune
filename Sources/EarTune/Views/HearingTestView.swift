import AppKit
import CoreAudio
import EarTuneCore
import SwiftUI

// MARK: - Shared helpers (also used by CenteringView)

enum TestBand {
    /// "63 Hz", "1 kHz".
    static func frequencyLabel(_ f: Double) -> String {
        if f >= 1000 {
            let k = f / 1000
            return (k == k.rounded() ? "\(Int(k))" : String(format: "%g", k)) + " kHz"
        }
        return "\(Int(f)) Hz"
    }

    /// "63", "1k" for chart axes.
    static func shortLabel(_ f: Double) -> String {
        if f >= 1000 {
            let k = f / 1000
            return (k == k.rounded() ? "\(Int(k))" : String(format: "%g", k)) + "k"
        }
        return "\(Int(f))"
    }

    static func nickname(_ f: Double) -> String? {
        switch f {
        case ..<100: "deep bass"
        case ..<200: "low bass"
        case ..<400: "bass"
        case ..<800: "warmth"
        case ..<1500: "voice"
        case ..<2500: "clarity"
        case ..<3500: "speech detail"
        case ..<5000: "presence"
        case ..<7000: "sparkle"
        default: "air"
        }
    }

    /// "63 Hz · deep bass".
    static func name(_ f: Double) -> String {
        guard let n = nickname(f) else { return frequencyLabel(f) }
        return "\(frequencyLabel(f)) \u{00B7} \(n)"
    }
}

private extension Duration {
    var seconds: Double { Double(components.seconds) + Double(components.attoseconds) * 1e-18 }
}

private extension Ear {
    var title: String { self == .left ? "Left ear" : "Right ear" }
    var symbol: String { self == .left ? "l.circle.fill" : "r.circle.fill" }
}

/// Belt and braces for keyboard input. SwiftUI's `onKeyPress` only fires while the view holds focus, and a click
/// on some control can move focus away. A local event monitor sees key events for the app's key window
/// regardless of focus. It is only installed while a test is running, passes events through when a text field
/// is being edited, and consumes only the keys the handler claims (which also avoids the error beep).
@MainActor
final class LocalKeyMonitor {
    private var token: Any?

    func start(handler: @escaping @MainActor (NSEvent) -> Bool) {
        stop()
        token = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { event in
            let consumed = MainActor.assumeIsolated {
                if NSApp.keyWindow?.firstResponder is NSText { return false }
                return handler(event)
            }
            return consumed ? nil : event
        }
    }

    func stop() {
        if let token { NSEvent.removeMonitor(token) }
        token = nil
    }

    deinit { if let token { NSEvent.removeMonitor(token) } }
}

/// The pre-test checklist shared by both tests.
struct TestChecklistView: View {
    let title: String
    let subtitle: String
    let deviceName: String
    let mode: ListeningMode?
    var errorMessage: String?
    let onStart: () -> Void

    private struct Item: Identifiable {
        let id: Int
        let symbol: String
        let title: String
        let detail: String
    }

    private var items: [Item] {
        [
            Item(id: 0, symbol: "moon.zzz", title: "Find a quiet room",
                 detail: "Background noise hides the quietest sounds."),
            Item(id: 1, symbol: "headphones", title: "Turn Spatial Audio off",
                 detail: "Control Center \u{2192} Sound \u{2192} \(deviceName) \u{2192} Spatial Audio: Off. It leaks sound between your ears."),
            Item(id: 2, symbol: "headphones", title: "Make sure Mono Audio is off",
                 detail: "System Settings \u{2192} Accessibility \u{2192} Audio."),
            Item(id: 3, symbol: "slider.horizontal.3", title: "Centre the Sound balance slider",
                 detail: "System Settings \u{2192} Sound \u{2192} Output \u{2192} Balance, in the middle."),
            Item(id: 4, symbol: "speaker.wave.2", title: "Start at a low, comfortable volume",
                 detail: "Changing it during the test makes the results unreliable."),
        ]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.title2.bold())
                Text(subtitle).foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 2) {
                Label(deviceName, systemImage: "headphones")
                    .font(.headline)
                if let mode {
                    Text("Measuring for: \(mode.label)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 14) {
                ForEach(items) { item in
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: item.symbol)
                            .font(.title3)
                            .foregroundStyle(Color.accentColor)
                            .frame(width: 28)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title).font(.body.weight(.medium))
                            Text(item.detail).font(.callout).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))

            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button(action: onStart) {
                    Label("Start", systemImage: "play.fill").padding(.horizontal, 8)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
            }
        }
    }
}

// MARK: - Model

@MainActor @Observable
final class HearingTestModel {
    enum Phase: Equatable {
        case checklist
        case familiarize(Ear)
        case ready
        case tracking
        case finished
    }

    enum TrackState: Equatable { case gap, running, paused }

    @ObservationIgnored var deviceID: AudioDeviceID?
    @ObservationIgnored var mode: ListeningMode?
    @ObservationIgnored var onActiveChange: (Bool) -> Void = { _ in }
    @ObservationIgnored var onComplete: (Audiogram) -> Void = { _ in }

    private(set) var phase: Phase = .checklist
    private(set) var trackState: TrackState = .gap
    private(set) var stepIndex = 0
    private(set) var trackProgress = 0.0
    private(set) var waitingForRelease = false
    private(set) var cannotHearHint = false
    private(set) var errorMessage: String?
    private(set) var volumeAtStart: Float?
    private(set) var currentVolume: Float?
    private(set) var volumeChanged = false
    private(set) var audiogram: Audiogram?
    private(set) var saved = false

    var keyHeld = false
    var buttonHeld = false
    var isHolding: Bool { keyHeld || buttonHeld }

    let steps = HearingTestPlan.steps()

    @ObservationIgnored private let player = TestSignalPlayer()
    @ObservationIgnored private var tracker = BekesyTracker()
    @ObservationIgnored private var trackStarted = false
    @ObservationIgnored private var gapRemaining = 0.0
    @ObservationIgnored private var tickTask: Task<Void, Never>?
    @ObservationIgnored private var lastTick = ContinuousClock.now
    @ObservationIgnored private var volumeTimer = 0.0
    @ObservationIgnored private var leftResults: [Double: Double] = [:]
    @ObservationIgnored private var rightResults: [Double: Double] = [:]
    @ObservationIgnored private var active = false
    @ObservationIgnored private var resolvedDevice: AudioDeviceID?
    @ObservationIgnored private let keyMonitor = LocalKeyMonitor()

    init() {}

    deinit {
        tickTask?.cancel()
        player.stop()
    }

    // MARK: Derived state for the UI

    var currentStep: HearingTestPlan.Step { steps[min(stepIndex, steps.count - 1)] }
    var nextStep: HearingTestPlan.Step? { stepIndex + 1 < steps.count ? steps[stepIndex + 1] : nil }

    var overallProgress: Double {
        guard phase != .finished else { return 1 }
        return (Double(stepIndex) + (trackState == .running ? trackProgress : 0)) / Double(steps.count)
    }

    /// Bands with no usable response, as "Left 63 Hz" style strings.
    var missingResults: [String] {
        guard let a = audiogram else { return [] }
        var out: [String] = []
        for (i, band) in a.bands.enumerated() {
            if a.leftDBFS[i] == nil { out.append("Left \(TestBand.frequencyLabel(band))") }
            if a.rightDBFS[i] == nil { out.append("Right \(TestBand.frequencyLabel(band))") }
        }
        return out
    }

    // MARK: Flow

    func begin() {
        errorMessage = nil
        resolvedDevice = deviceID ?? AudioDevices.defaultOutputDevice()?.id
        do {
            try player.start(deviceID: deviceID)
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        player.onUnexpectedStop = { [weak self] in
            Task { @MainActor in self?.handleUnexpectedStop() }
        }
        leftResults = [:]
        rightResults = [:]
        audiogram = nil
        saved = false
        volumeChanged = false
        volumeAtStart = resolvedDevice.flatMap { AudioDevices.volume(deviceID: $0) }
        currentVolume = volumeAtStart
        setActive(true)
        startTicking()
        startKeyMonitor()
        enterFamiliarization(.left)
    }

    private func enterFamiliarization(_ ear: Ear) {
        cannotHearHint = false
        phase = .familiarize(ear)
        player.setTone(frequency: 1000, ear: ear, levelDBFS: -40)
    }

    func heardFamiliarTone() {
        guard case .familiarize(let ear) = phase else { return }
        if ear == .left {
            player.silence()
            enterFamiliarization(.right)
        } else {
            player.silence()
            phase = .ready
        }
    }

    func cannotHearFamiliarTone() {
        cannotHearHint = true
        guard case .familiarize(let ear) = phase else { return }
        player.silence()
        player.setTone(frequency: 1000, ear: ear, levelDBFS: -40)   // play again from the start
    }

    func startMeasuring() {
        phase = .tracking
        beginStep(0, gap: 1.0)
    }

    private func beginStep(_ index: Int, gap: Double) {
        stepIndex = index
        trackStarted = false
        trackProgress = 0
        tracker = BekesyTracker()
        gapRemaining = gap
        trackState = .gap
        player.silence()
    }

    func pause() {
        guard phase == .tracking, trackState != .paused else { return }
        player.silence()
        trackState = .paused
        keyHeld = false
        buttonHeld = false
    }

    func resume() {
        guard phase == .tracking, trackState == .paused else { return }
        gapRemaining = 1.0
        trackState = .gap
    }

    /// Throws away both ears' results for the current band and starts it again from the left ear.
    func redoBand() {
        guard phase == .tracking else { return }
        let band = currentStep.band
        leftResults[band] = nil
        rightResults[band] = nil
        let first = steps.firstIndex { $0.band == band } ?? stepIndex
        beginStep(first, gap: 1.0)
    }

    func cancel() {
        player.stop()
        tickTask?.cancel()
        tickTask = nil
        keyHeld = false
        buttonHeld = false
        keyMonitor.stop()
        phase = .checklist
        trackState = .gap
        stepIndex = 0
        trackProgress = 0
        audiogram = nil
        setActive(false)
    }

    func shutdown() {
        player.stop()
        tickTask?.cancel()
        tickTask = nil
        keyMonitor.stop()
        setActive(false)
    }

    func save() {
        guard let audiogram, !saved else { return }
        saved = true
        onComplete(audiogram)
    }

    private func startKeyMonitor() {
        keyMonitor.start { [weak self] event in
            // Space (key code 49), no modifiers; ignore auto-repeat.
            guard let self, self.phase == .tracking, event.keyCode == 49,
                  event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty else { return false }
            switch event.type {
            case .keyDown: if !event.isARepeat { self.keyHeld = true }
            case .keyUp: self.keyHeld = false
            default: return false
            }
            return true
        }
    }

    func releaseHolds() {
        keyHeld = false
        buttonHeld = false
    }

    private func handleUnexpectedStop() {
        guard phase != .checklist, phase != .finished else { return }
        cancel()
        errorMessage = "The audio output stopped (the earphones may have disconnected). Reconnect them and start again."
    }

    private func setActive(_ value: Bool) {
        guard value != active else { return }
        active = value
        onActiveChange(value)
    }

    private func finishAll() {
        player.stop()
        let a = HearingTestPlan.audiogram(bands: HearingProfile.standardBands,
                                          left: leftResults, right: rightResults,
                                          mode: mode, systemVolume: volumeAtStart)
        audiogram = a
        phase = .finished
        keyHeld = false
        buttonHeld = false
        keyMonitor.stop()
        setActive(false)
    }

    // MARK: Ticking

    private func startTicking() {
        tickTask?.cancel()
        lastTick = .now
        tickTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(16))
                guard let self else { return }
                self.tick()
            }
        }
    }

    private func tick() {
        let now = ContinuousClock.now
        let dt = min(0.1, (now - lastTick).seconds)
        lastTick = now

        volumeTimer += dt
        if volumeTimer >= 0.5 {
            volumeTimer = 0
            pollVolume()
        }

        guard phase == .tracking else { return }
        switch trackState {
        case .paused:
            break
        case .gap:
            gapRemaining -= dt
            // Wait for the listener to let go before a new track starts, or the first tone would count as heard.
            let waiting = gapRemaining <= 0 && isHolding
            if waiting != waitingForRelease { waitingForRelease = waiting }
            if gapRemaining <= 0 && !isHolding { startRunning() }
        case .running:
            let step = currentStep
            tracker.update(dt: dt, holding: isHolding)
            let progress = tracker.progress
            if progress != trackProgress { trackProgress = progress }
            if tracker.isFinished {
                record(tracker.thresholdDBFS, for: step)
                advance()
            } else {
                player.setTone(frequency: step.band, ear: step.ear, levelDBFS: tracker.level)
            }
        }
    }

    private func startRunning() {
        if !trackStarted {
            tracker = BekesyTracker()
            trackStarted = true
        }
        waitingForRelease = false
        trackState = .running
        let step = currentStep
        player.setTone(frequency: step.band, ear: step.ear, levelDBFS: tracker.level)
    }

    private func record(_ threshold: Double?, for step: HearingTestPlan.Step) {
        if step.ear == .left { leftResults[step.band] = threshold } else { rightResults[step.band] = threshold }
    }

    private func advance() {
        player.silence()
        if stepIndex + 1 < steps.count {
            beginStep(stepIndex + 1, gap: 1.2)
        } else {
            finishAll()
        }
    }

    private func pollVolume() {
        guard let id = resolvedDevice, let v = AudioDevices.volume(deviceID: id) else { return }
        if v != currentVolume { currentVolume = v }
        if let start = volumeAtStart, abs(v - start) > 0.02, !volumeChanged { volumeChanged = true }
    }
}

// MARK: - View

struct HearingTestView: View {
    let deviceID: AudioDeviceID?
    let deviceName: String
    let mode: ListeningMode?
    var onActiveChange: (Bool) -> Void
    var onComplete: (Audiogram) -> Void

    @State private var model = HearingTestModel()
    @FocusState private var focused: Bool

    init(deviceID: AudioDeviceID?, deviceName: String, mode: ListeningMode?,
         onActiveChange: @escaping (Bool) -> Void, onComplete: @escaping (Audiogram) -> Void) {
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.mode = mode
        self.onActiveChange = onActiveChange
        self.onComplete = onComplete
    }

    var body: some View {
        // Keep the model's callbacks current without touching observed state.
        let _ = model.sync(deviceID: deviceID, mode: mode, onActiveChange: onActiveChange, onComplete: onComplete)
        VStack(alignment: .leading, spacing: 0) {
            content
        }
        .padding(24)
        .frame(minWidth: 520, minHeight: 520, alignment: .top)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onKeyPress(.space, phases: [.down, .repeat, .up]) { press in
            guard model.phase == .tracking else { return .ignored }
            switch press.phase {
            case .down: model.keyHeld = true
            case .up: model.keyHeld = false
            default: break   // key repeat: already held
            }
            return .handled
        }
        .onAppear { focused = true }
        .onChange(of: model.phase) { _, _ in focused = true }
        .onChange(of: focused) { _, isFocused in
            // A key-up that arrives after focus left would be lost, leaving the key "stuck".
            if !isFocused { model.keyHeld = false }
        }
        .onChange(of: deviceID) { _, _ in
            if model.phase != .checklist && model.phase != .finished { model.cancel() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            model.releaseHolds()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            model.releaseHolds()
        }
        .onDisappear { model.shutdown() }
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .checklist:
            TestChecklistView(title: "Hearing test",
                              subtitle: "About 5 minutes. It finds the quietest sound each ear can hear at every pitch.",
                              deviceName: deviceName, mode: mode,
                              errorMessage: model.errorMessage,
                              onStart: { model.begin() })
        case .familiarize(let ear):
            familiarization(ear)
        case .ready:
            ready
        case .tracking:
            tracking
        case .finished:
            finished
        }
    }

    // MARK: Familiarization

    private func familiarization(_ ear: Ear) -> some View {
        VStack(spacing: 18) {
            Spacer(minLength: 0)
            Image(systemName: "ear").font(.system(size: 54)).foregroundStyle(Color.accentColor)
            Text(ear.title).font(.title3.weight(.semibold)).foregroundStyle(.secondary)
            Text("Can you hear this?").font(.largeTitle.bold())
            Text("You should hear a soft, warbling beep in your \(ear == .left ? "left" : "right") ear only.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if model.cannotHearHint {
                Label("Check the selected headphones and keep the volume low. Stop if the sound feels uncomfortable.",
                      systemImage: "questionmark.circle")
                    .font(.callout)
                    .padding(12)
                    .background(.orange.opacity(0.15), in: RoundedRectangle(cornerRadius: 10))
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 12) {
                Button(model.cannotHearHint ? "Play again" : "I can't hear it") { model.cannotHearFamiliarTone() }
                    .controlSize(.large)
                Button("Yes, I hear it") { model.heardFamiliarTone() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
            }
            Button("Cancel", role: .cancel) { model.cancel() }
                .buttonStyle(.link)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity)
    }

    private var ready: some View {
        VStack(spacing: 18) {
            Spacer(minLength: 0)
            Image(systemName: "hand.tap").font(.system(size: 54)).foregroundStyle(Color.accentColor)
            Text("How the test works").font(.title.bold())
            VStack(alignment: .leading, spacing: 10) {
                Label("Hold the Space bar, or the big button, while you can hear the beeping.", systemImage: "1.circle")
                Label("The sound gets quieter while you hold. Let go when it disappears.", systemImage: "2.circle")
                Label("It gets louder while you are not holding. Hold again as soon as you hear it.", systemImage: "3.circle")
                Label("Keep going until the screen moves on. It is normal to hold and let go many times.", systemImage: "4.circle")
            }
            .frame(maxWidth: 420, alignment: .leading)
            Text("Each ear is measured at 10 pitches, 20 short runs in all.")
                .font(.callout).foregroundStyle(.secondary)
            Button("Begin test") { model.startMeasuring() }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
            Button("Cancel", role: .cancel) { model.cancel() }.buttonStyle(.link)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: Tracking

    private var tracking: some View {
        let step = model.currentStep
        return VStack(spacing: 14) {
            VStack(spacing: 6) {
                HStack {
                    Text("Step \(model.stepIndex + 1) of \(model.steps.count)")
                        .font(.subheadline).foregroundStyle(.secondary)
                    Spacer()
                    if let mode {
                        Text("Measuring for: \(mode.label)").font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                ProgressView(value: model.overallProgress)
            }

            if model.volumeChanged { volumeWarning }

            Spacer(minLength: 0)

            VStack(spacing: 4) {
                Label(step.ear.title, systemImage: step.ear.symbol)
                    .font(.title2.bold())
                    .foregroundStyle(step.ear == .left ? Color.blue : Color.red)
                Text(TestBand.name(step.band)).font(.title3).foregroundStyle(.secondary)
            }

            HoldButton(isHolding: model.isHolding, state: model.trackState) { held in
                model.buttonHeld = held
            }
            .frame(width: 200, height: 200)

            statusLine

            Spacer(minLength: 0)

            HStack(spacing: 12) {
                if model.trackState == .paused {
                    Button { model.resume() } label: { Label("Resume", systemImage: "play.fill") }
                        .focusable(false)
                } else {
                    Button { model.pause() } label: { Label("Pause", systemImage: "pause.fill") }
                        .focusable(false)
                }
                Button { model.redoBand() } label: { Label("Redo this band", systemImage: "arrow.counterclockwise") }
                    .focusable(false)
                Spacer()
                Button("Cancel", role: .cancel) { model.cancel() }
                    .focusable(false)
            }
        }
    }

    @ViewBuilder private var statusLine: some View {
        switch model.trackState {
        case .paused:
            Text("Paused. Press Resume when you are ready.").foregroundStyle(.secondary)
        case .gap:
            if model.waitingForRelease {
                Text("Let go to continue.").foregroundStyle(.orange)
            } else {
                Text("Get ready\u{2026}").foregroundStyle(.secondary)
            }
        case .running:
            Text("Hold while you can hear the beeping. Let go when it fades away.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
    }

    private var volumeWarning: some View {
        let start = model.volumeAtStart.map { "\(Int(($0 * 100).rounded()))%" } ?? "its starting level"
        let now = model.currentVolume.map { "\(Int(($0 * 100).rounded()))%" } ?? "a different level"
        return Label("The system volume changed from \(start) to \(now) during the test. Set it back, or cancel and start again, or the results will be off.",
                     systemImage: "exclamationmark.triangle.fill")
            .font(.callout)
            .foregroundStyle(.orange)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Results

    private var finished: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("Test complete", systemImage: "checkmark.circle.fill")
                    .font(.title2.bold())
                    .foregroundStyle(.green)
                Spacer()
                if let mode {
                    Text("Measured for: \(mode.label)").font(.subheadline).foregroundStyle(.secondary)
                }
            }
            if model.volumeChanged { volumeWarning }
            if let a = model.audiogram {
                AudiogramChart(audiogram: a)
            }
            if !model.missingResults.isEmpty {
                Text("No clear response: \(model.missingResults.joined(separator: ", ")). You can run the test again if that looks wrong.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            HStack {
                Button("Run again") { model.cancel() }
                Spacer()
                if model.saved {
                    Label("Saved", systemImage: "checkmark").foregroundStyle(.secondary)
                } else {
                    Button("Save results") { model.save() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
    }
}

extension HearingTestModel {
    /// Refreshes configuration from the view. Writes only `@ObservationIgnored` fields, so it is safe in `body`.
    func sync(deviceID: AudioDeviceID?, mode: ListeningMode?,
              onActiveChange: @escaping (Bool) -> Void, onComplete: @escaping (Audiogram) -> Void) {
        self.deviceID = deviceID
        self.mode = mode
        self.onActiveChange = onActiveChange
        self.onComplete = onComplete
    }
}

// MARK: - Hold button

/// Press-and-hold target. Tracks press and release through a zero-distance drag, so it works with mouse and
/// trackpad and is not a `Button` (which would steal Space when focused).
private struct HoldButton: View {
    let isHolding: Bool
    let state: HearingTestModel.TrackState
    let onChange: (Bool) -> Void

    var body: some View {
        ZStack {
            Circle()
                .fill(isHolding ? Color.accentColor : Color(nsColor: .controlBackgroundColor))
                .shadow(color: .black.opacity(isHolding ? 0.0 : 0.18), radius: 8, y: 3)
            Circle()
                .strokeBorder(isHolding ? Color.accentColor.opacity(0.4) : Color.secondary.opacity(0.35), lineWidth: 3)
            VStack(spacing: 8) {
                Image(systemName: isHolding ? "hand.tap.fill" : "hand.tap")
                    .font(.system(size: 44))
                Text(isHolding ? "I hear it" : "Hold when you hear it")
                    .font(.headline)
                    .multilineTextAlignment(.center)
                Text("or hold Space").font(.caption).opacity(0.7)
            }
            .foregroundStyle(isHolding ? Color.white : Color.primary)
            .padding(24)
        }
        .contentShape(Circle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in onChange(true) }
                .onEnded { _ in onChange(false) }
        )
        .opacity(state == .paused ? 0.4 : 1)
        .animation(.easeOut(duration: 0.08), value: isHolding)
        .accessibilityElement()
        .accessibilityLabel("Hold while you hear the tone")
        .accessibilityAddTraits(.isButton)
    }
}
