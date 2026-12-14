import CoreAudio
import Foundation

public enum RouterStatus: Equatable, Sendable {
    case off
    case waitingForDevice(String)
    /// Device connected but nothing is playing to it, so the tap is down (lets AirPods switch devices freely).
    case idle(String)
    case active(String, sampleRate: Double)
    /// Paused while a hearing test plays its own sound.
    case suspended
    case error(String)

    public var isActive: Bool {
        if case .active = self { return true }
        return false
    }
}

/// Decides when the tap should run: enabled, target device present, and some other app
/// is playing to that device. Rebuilds the tap when the device or its sample rate changes.
@MainActor
public final class AudioRouter {
    public var onStatusChange: ((RouterStatus) -> Void)?
    /// Called with the processing sample rate right before audio starts flowing.
    public var onPrepare: ((Double) -> Void)?

    public private(set) var status: RouterStatus = .off {
        didSet { if status != oldValue { onStatusChange?(status) } }
    }

    public var enabled = false { didSet { reevaluate() } }
    public var suspended = false { didSet { reevaluate() } }
    public var targetUID: String? { didSet { if targetUID != oldValue { tap.stop(); reevaluate() } } }
    public var targetName = ""

    /// Keep processing this long after playback stops, so gaps between tracks don't rebuild the tap.
    public var idleTimeout: TimeInterval = 15

    private let tap: SystemAudioTap
    private var timer: Timer?
    private var lastPlayback: Date?
    private var retryAfter: Date?
    private let ownProcess = SystemAudioTap.ownProcessObject()

    public init(renderer: StereoRenderer) {
        tap = SystemAudioTap(renderer: renderer)
    }

    public func startMonitoring() {
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.reevaluate() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        reevaluate()
    }

    public func shutdown() {
        timer?.invalidate()
        timer = nil
        tap.stop()
    }

    public func reevaluate() {
        guard enabled else { return halt(.off) }
        guard !suspended else { return halt(.suspended) }

        // Core Audio handles the system permission prompt when the tap is created.
        guard let uid = targetUID, let device = AudioDevices.device(uid: uid) else {
            return halt(.waitingForDevice(targetName))
        }

        if othersArePlaying(to: device.id) { lastPlayback = .now }
        let shouldRun = lastPlayback.map { Date.now.timeIntervalSince($0) < idleTimeout } ?? false
        guard shouldRun else { return halt(.idle(device.name)) }

        if let info = tap.info, tap.isRunning {
            // Rebuild if the device switched sample rate (AirPods drop to 16/24 kHz during calls).
            guard info.deviceUID != device.uid || abs(info.sampleRate - device.nominalSampleRate) > 1 else { return }
        }
        if let retryAfter, Date.now < retryAfter { return }

        do {
            let info = try tap.start(device: device) { [weak self] rate in self?.onPrepare?(rate) }
            retryAfter = nil
            status = .active(info.deviceName, sampleRate: info.sampleRate)
        } catch {
            retryAfter = Date.now.addingTimeInterval(5)
            status = .error(error.localizedDescription)
        }
    }

    private func halt(_ newStatus: RouterStatus) {
        if tap.isRunning { tap.stop() }
        status = newStatus
    }

    /// True if any process other than this one is running output IO on `deviceID`.
    private func othersArePlaying(to deviceID: AudioDeviceID) -> Bool {
        let processes: [AudioObjectID] = AudioDevices.getArray(AudioObjectID(kAudioObjectSystemObject),
                                                               kAudioHardwarePropertyProcessObjectList) ?? []
        for process in processes where process != ownProcess {
            let running: UInt32 = AudioDevices.get(process, kAudioProcessPropertyIsRunningOutput) ?? 0
            guard running != 0 else { continue }
            let devices: [AudioObjectID] = AudioDevices.getArray(process, kAudioProcessPropertyDevices,
                                                                 scope: kAudioObjectPropertyScopeOutput) ?? []
            if devices.isEmpty || devices.contains(deviceID) { return true }
        }
        return false
    }
}
