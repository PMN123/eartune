import CoreAudio
import EarTuneCore
import ServiceManagement
import SwiftUI

extension StereoEQProcessor: StereoRenderer {}

/// App state: the profile, settings, and the live audio pipeline (router → tap → EQ processor).
@MainActor
final class AppModel: ObservableObject {
    @Published var profile: HearingProfile {
        didSet {
            ProfileStore.save(profile)
            applyEQ()
        }
    }
    @Published var settings: AppSettings {
        didSet {
            ProfileStore.save(settings)
            syncRouter()
            applyEQ()
        }
    }
    @Published private(set) var status: RouterStatus = .off
    @Published private(set) var devices: [AudioOutputDevice] = []
    /// While true, the EQ curve is removed (same level otherwise) for A/B comparison.
    @Published var comparingOriginal = false { didSet { applyEQ() } }
    @Published private(set) var testActive = false
    @Published var launchAtLogin: Bool {
        didSet {
            guard launchAtLogin != oldValue else { return }
            do {
                if launchAtLogin { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                NSLog("EarTune: launch at login: \(error)")
            }
        }
    }

    let processor = StereoEQProcessor()
    private let router: AudioRouter
    private var sampleRate: Double = 48_000
    private var deviceTimer: Timer?

    init() {
        profile = ProfileStore.loadProfile() ?? HearingProfile()
        self.settings = ProfileStore.loadSettings() ?? AppSettings()
        launchAtLogin = SMAppService.mainApp.status == .enabled
        router = AudioRouter(renderer: processor)

        router.onStatusChange = { [weak self] in self?.status = $0 }
        router.onPrepare = { [weak self] rate in
            guard let self else { return }
            if rate != sampleRate { processor.resetState() }
            sampleRate = rate
            applyEQ()
        }

        refreshDevices()
        syncRouter()
        applyEQ()
        router.startMonitoring()

        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshDevices() }
        }
        RunLoop.main.add(timer, forMode: .common)
        deviceTimer = timer
        ProfileStore.save(settings)
    }

    // MARK: - Derived state

    var targetDevice: AudioOutputDevice? {
        settings.targetDeviceUID.flatMap { uid in devices.first { $0.uid == uid } }
    }

    /// The listening mode whose balance is applied right now.
    var effectiveMode: ListeningMode? { settings.manualMode }

    /// Which saved balance is in use, for display.
    var balanceSourceDescription: String {
        guard let mode = effectiveMode else { return "Using your default balance." }
        if profile.hasMeasurement(for: mode) { return "Using the balance you measured in \(mode.label)." }
        return "No balance measured in \(mode.label) yet, so your default balance is used."
    }

    var hasAnyMeasurement: Bool {
        profile.balanceDB.contains { $0 != 0 } || !profile.modeBalanceDB.isEmpty
    }

    // MARK: - Actions

    func selectDevice(_ device: AudioOutputDevice) {
        settings.targetDeviceUID = device.uid
        settings.targetDeviceName = device.name
    }

    /// Selects the saved balance for this mode without changing the headphones.
    func chooseMode(_ mode: ListeningMode?) {
        settings.manualMode = mode
    }

    func setTestActive(_ active: Bool) {
        testActive = active
        router.suspended = active
    }

    func saveAudiogram(_ audiogram: Audiogram) {
        profile.audiogram = audiogram
        profile.updatedAt = .now
    }

    /// Stores a centering result for one listening mode, or as the default when `mode` is nil.
    /// The first result also becomes the default so every mode gets a correction.
    func saveCentering(_ balance: [Double], for mode: ListeningMode?) {
        var updated = profile
        if let mode {
            updated.modeBalanceDB[mode] = balance
            if updated.balanceDB.allSatisfy({ $0 == 0 }) { updated.balanceDB = balance }
        } else {
            updated.balanceDB = balance
        }
        updated.updatedAt = .now
        profile = updated
    }

    /// Where the centering sliders start for `mode`.
    func initialBalance(for mode: ListeningMode?) -> [Double] {
        if let mode, let saved = profile.modeBalanceDB[mode] { return saved }
        if profile.balanceDB.contains(where: { $0 != 0 }) { return profile.balanceDB }
        if let audiogram = profile.audiogram, audiogram.bands == profile.bands {
            return audiogram.suggestedBalanceDB().map { ($0 * 2).rounded() / 2 }
        }
        return Array(repeating: 0, count: profile.bands.count)
    }

    func refreshDevices() {
        let list = AudioDevices.outputDevices()
        if list != devices { devices = list }
    }

    func shutdown() {
        router.shutdown()
    }

    // MARK: - Pipeline

    private func syncRouter() {
        router.targetName = settings.targetDeviceName ?? "your earphones"
        router.targetUID = settings.targetDeviceUID
        router.enabled = settings.enabled
    }

    func applyEQ() {
        let mode = effectiveMode
        let gains = profile.earGains(for: mode)
        let preamp = settings.autoHeadroom ? -profile.maxGainDB(for: mode) : settings.manualPreampDB
        let flat = Array(repeating: 0.0, count: profile.bands.count)
        processor.configure(EQConfiguration(
            sampleRate: sampleRate,
            bands: profile.bands,
            leftGainsDB: comparingOriginal ? flat : gains.left,
            rightGainsDB: comparingOriginal ? flat : gains.right,
            preampDB: preamp,
            limiterEnabled: settings.limiterEnabled,
            bypass: false
        ))
    }
}

extension RouterStatus {
    var title: String {
        switch self {
        case .off: "Off"
        case .waitingForDevice(let name): "Waiting for \(name)"
        case .idle(let name): "Ready · \(name)"
        case .active(let name, _): "Balancing · \(name)"
        case .suspended: "Paused for test"
        case .error: "Problem"
        }
    }

    var detail: String {
        switch self {
        case .off: "Turn it on to balance the audio going to your earphones."
        case .waitingForDevice: "Connect your earphones and select them in Overview."
        case .idle: "Nothing is playing. EarTune kicks in as soon as audio starts."
        case .active(_, let rate): "Processing system audio (\(Int(rate / 1000)) kHz)."
        case .suspended: "Hearing test in progress; correction is paused so the test tones are pure."
        case .error(let message): message
        }
    }

    var color: Color {
        switch self {
        case .active: .green
        case .idle: .blue
        case .off, .suspended: .secondary
        case .waitingForDevice: .orange
        case .error: .red
        }
    }
}
