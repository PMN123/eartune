import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation

public enum TestSignalPlayerError: Error, LocalizedError {
    case noOutputAudioUnit
    case couldNotSelectDevice(OSStatus)
    case badFormat(sampleRate: Double)

    public var errorDescription: String? {
        switch self {
        case .noOutputAudioUnit:
            "The audio engine has no output unit to route to the chosen device."
        case .couldNotSelectDevice(let status):
            "Could not send test sound to the chosen output device (CoreAudio error \(status))."
        case .badFormat(let rate):
            "The output device reported an unusable sample rate (\(rate) Hz)."
        }
    }
}

/// Plays the test signals through one output device with AVAudioEngine (stereo, non-interleaved Float32 at the
/// device's own sample rate). Signal generation lives in `TestSignalRenderer`; this class only owns the engine.
///
/// Nothing above -12 dBFS is ever emitted: levels are clamped when requested (peak for tones, RMS for noise)
/// and again inside the render path.
public final class TestSignalPlayer {
    private enum Request {
        case silence
        case tone(frequency: Double, ear: Ear, levelDBFS: Double)
        case noise(center: Double, left: Double, right: Double)
    }

    private let lock = NSRecursiveLock()
    private var engine: AVAudioEngine?
    private var sourceNode: AVAudioSourceNode?
    private var renderer: TestSignalRenderer?
    private var configObserver: NSObjectProtocol?
    private var requestedDevice: AudioDeviceID?
    private var request: Request = .silence

    /// Called on the main queue if the engine stops by itself and could not be restarted
    /// (for example the earphones disconnected).
    public var onUnexpectedStop: (() -> Void)?

    public init() {}

    deinit { stop() }

    public var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return engine?.isRunning ?? false
    }

    /// The levels (dBFS) that will actually be played, after the -12 dBFS ceiling. -infinity = ear off.
    public var effectiveLevelsDBFS: (left: Double, right: Double) {
        lock.lock(); defer { lock.unlock() }
        switch request {
        case .silence: return (-.infinity, -.infinity)
        case .tone(_, let ear, let level):
            return (ear == .left ? level : -.infinity, ear == .right ? level : -.infinity)
        case .noise(_, let l, let r): return (l, r)
        }
    }

    /// Starts the engine on `deviceID`, or on the system default output when nil. Silent until a signal is set.
    public func start(deviceID: AudioDeviceID?) throws {
        lock.lock(); defer { lock.unlock() }
        teardownLocked(fade: false)
        requestedDevice = deviceID
        try startEngineLocked()
        applyRequestLocked()
    }

    public func stop() {
        lock.lock(); defer { lock.unlock() }
        teardownLocked(fade: true)
    }

    /// Pulsed warble tone in one ear; the other channel is exactly zero. `levelDBFS` is peak amplitude.
    public func setTone(frequency: Double, ear: Ear, levelDBFS: Double) {
        lock.lock(); defer { lock.unlock() }
        let level = TestSignals.clampedLevel(levelDBFS)
        request = .tone(frequency: frequency, ear: ear, levelDBFS: level)
        renderer?.setTone(frequency: frequency, ear: ear, levelDBFS: level)
    }

    /// Pulsed narrowband noise, identical samples in both ears, with a level per ear (RMS dBFS).
    public func setNoise(centerFrequency: Double, leftDBFS: Double, rightDBFS: Double) {
        lock.lock(); defer { lock.unlock() }
        let l = TestSignals.clampedLevel(leftDBFS)
        let r = TestSignals.clampedLevel(rightDBFS)
        request = .noise(center: centerFrequency, left: l, right: r)
        renderer?.setNoise(centerFrequency: centerFrequency, leftDBFS: l, rightDBFS: r)
    }

    public func silence() {
        lock.lock(); defer { lock.unlock() }
        request = .silence
        renderer?.silence()
    }

    // MARK: - Engine

    private func startEngineLocked() throws {
        let engine = AVAudioEngine()
        let output = engine.outputNode

        // Route to the chosen device before the graph is initialised.
        if let id = requestedDevice {
            guard let unit = output.audioUnit else { throw TestSignalPlayerError.noOutputAudioUnit }
            var device = id
            let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice,
                                              kAudioUnitScope_Global, 0, &device,
                                              UInt32(MemoryLayout<AudioDeviceID>.size))
            guard status == noErr else { throw TestSignalPlayerError.couldNotSelectDevice(status) }
        }

        var sampleRate = output.outputFormat(forBus: 0).sampleRate
        if !(sampleRate > 0) {
            let id = requestedDevice ?? AudioDevices.defaultOutputDevice()?.id
            sampleRate = id.flatMap { AudioDevices.device(id: $0)?.nominalSampleRate } ?? 48_000
        }
        guard sampleRate >= 8_000, sampleRate <= 384_000,
              let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                         channels: 2, interleaved: false) else {
            throw TestSignalPlayerError.badFormat(sampleRate: sampleRate)
        }

        let renderer = TestSignalRenderer(sampleRate: sampleRate)
        let node = AVAudioSourceNode(format: format) { _, _, frameCount, bufferList -> OSStatus in
            let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
            guard buffers.count >= 2,
                  let left = buffers[0].mData?.assumingMemoryBound(to: Float.self),
                  let right = buffers[1].mData?.assumingMemoryBound(to: Float.self) else {
                for b in buffers { if let data = b.mData { memset(data, 0, Int(b.mDataByteSize)) } }
                return noErr
            }
            renderer.render(frameCount: Int(frameCount), left: left, right: right)
            return noErr
        }

        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.outputVolume = 1
        engine.prepare()
        try engine.start()

        self.engine = engine
        self.sourceNode = node
        self.renderer = renderer
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in self?.handleConfigurationChange() }
    }

    private func applyRequestLocked() {
        guard let renderer else { return }
        switch request {
        case .silence: renderer.silence()
        case .tone(let f, let ear, let level): renderer.setTone(frequency: f, ear: ear, levelDBFS: level)
        case .noise(let c, let l, let r): renderer.setNoise(centerFrequency: c, leftDBFS: l, rightDBFS: r)
        }
    }

    private func teardownLocked(fade: Bool) {
        if let configObserver {
            NotificationCenter.default.removeObserver(configObserver)
            self.configObserver = nil
        }
        guard let engine else { return }
        if fade, engine.isRunning {
            // Let the 15 ms fade-out finish so the cut is not audible as a click.
            renderer?.silence()
            Thread.sleep(forTimeInterval: 0.04)
        }
        engine.stop()
        if let sourceNode { engine.detach(sourceNode) }
        self.engine = nil
        self.sourceNode = nil
        self.renderer = nil
    }

    /// The device or its format changed (the engine has already stopped). Rebuild on the same target.
    private func handleConfigurationChange() {
        lock.lock()
        let wasActive = engine != nil
        guard wasActive else { lock.unlock(); return }
        teardownLocked(fade: false)
        var recovered = false
        do {
            try startEngineLocked()
            applyRequestLocked()
            recovered = true
        } catch {
            recovered = false
        }
        lock.unlock()
        if !recovered { onUnexpectedStop?() }
    }
}
