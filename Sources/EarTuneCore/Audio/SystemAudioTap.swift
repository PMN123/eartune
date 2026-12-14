import CoreAudio
import Foundation

/// Real-time stereo processing in place on planar buffers. Called on the HAL IO thread.
public protocol StereoRenderer: AnyObject {
    func process(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frameCount: Int)
}

public enum TapError: LocalizedError {
    case createTap(OSStatus)
    case createAggregate(OSStatus)
    case createIOProc(OSStatus)
    case startIO(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .createTap(let s): "Couldn't tap system audio (\(Self.describe(s)))."
        case .createAggregate(let s): "Couldn't create the processing device (\(Self.describe(s)))."
        case .createIOProc(let s): "Couldn't attach to the processing device (\(Self.describe(s)))."
        case .startIO(let s): "Couldn't start audio processing (\(Self.describe(s)))."
        }
    }

    static func describe(_ status: OSStatus) -> String {
        let n = UInt32(bitPattern: status)
        let chars = [24, 16, 8, 0].map { Character(UnicodeScalar(UInt8((n >> $0) & 0xFF))) }
        if chars.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == " " || $0 == "!") }) {
            return "'\(String(chars))'"
        }
        return "error \(status)"
    }
}

/// Captures what apps send to one output device (a Core Audio process tap scoped to that device),
/// mutes the originals while the tap is being read, runs the audio through `renderer`, and plays the
/// result on the same device. This process is excluded from the tap, so its own sound (test tones,
/// the processed output) is neither captured nor muted.
public final class SystemAudioTap {
    public struct Info: Sendable, Equatable {
        public var deviceUID: String
        public var deviceName: String
        public var sampleRate: Double
    }

    private let renderer: StereoRenderer
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?

    private static let scratchCapacity = 16384
    private let scratchL = UnsafeMutablePointer<Float>.allocate(capacity: scratchCapacity)
    private let scratchR = UnsafeMutablePointer<Float>.allocate(capacity: scratchCapacity)

    public private(set) var info: Info?
    public var isRunning: Bool { ioProcID != nil }

    public init(renderer: StereoRenderer) {
        self.renderer = renderer
        scratchL.initialize(repeating: 0, count: Self.scratchCapacity)
        scratchR.initialize(repeating: 0, count: Self.scratchCapacity)
    }

    deinit {
        stop()
        scratchL.deallocate()
        scratchR.deallocate()
    }

    /// Builds the tap and aggregate device, calls `prepare` with the processing sample rate (so the
    /// renderer can be configured before the first buffer), then starts IO.
    @discardableResult
    public func start(device: AudioOutputDevice, prepare: (Double) -> Void) throws -> Info {
        stop()
        do {
            try createTap(deviceUID: device.uid)
            try createAggregate(outputUID: device.uid)
            let rate: Float64 = AudioDevices.get(aggregateID, kAudioDevicePropertyNominalSampleRate)
                ?? device.nominalSampleRate
            prepare(rate)
            try startIO()
            let info = Info(deviceUID: device.uid, deviceName: device.name, sampleRate: rate)
            self.info = info
            return info
        } catch {
            stop()
            throw error
        }
    }

    public func stop() {
        if let ioProcID {
            AudioDeviceStop(aggregateID, ioProcID)
            AudioDeviceDestroyIOProcID(aggregateID, ioProcID)
            self.ioProcID = nil
        }
        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
        info = nil
    }

    // MARK: - Setup

    private var tapUUID = UUID()

    private func createTap(deviceUID: String) throws {
        let excluded = Self.ownProcessObject().map { [NSNumber(value: $0)] } ?? []
        let description = CATapDescription(__excludingProcesses: excluded, andDeviceUID: deviceUID, withStream: 0)
        description.name = "EarTune"
        description.isPrivate = true
        description.muteBehavior = .mutedWhenTapped
        tapUUID = description.uuid

        var tap = AudioObjectID(kAudioObjectUnknown)
        let status = AudioHardwareCreateProcessTap(description, &tap)
        guard status == noErr else { throw TapError.createTap(status) }
        tapID = tap
    }

    private func createAggregate(outputUID: String) throws {
        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "EarTune",
            kAudioAggregateDeviceUIDKey: "local.eartune.desktop.aggregate.\(UUID().uuidString)",
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [
                [kAudioSubDeviceUIDKey: outputUID],
            ],
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: tapUUID.uuidString,
                    kAudioSubTapDriftCompensationKey: true,
                ],
            ],
        ]
        var aggregate = AudioObjectID(kAudioObjectUnknown)
        let status = AudioHardwareCreateAggregateDevice(description as CFDictionary, &aggregate)
        guard status == noErr else { throw TapError.createAggregate(status) }
        aggregateID = aggregate
    }

    private func startIO() throws {
        var procID: AudioDeviceIOProcID?
        // nil queue: the block runs directly on the device's real-time IO thread.
        let status = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, nil) {
            [unowned(unsafe) self] _, input, _, output, _ in
            self.render(input: input, output: output)
        }
        guard status == noErr, let procID else { throw TapError.createIOProc(status) }
        ioProcID = procID
        let startStatus = AudioDeviceStart(aggregateID, procID)
        guard startStatus == noErr else { throw TapError.startIO(startStatus) }
    }

    // MARK: - Real-time render

    private func render(input: UnsafePointer<AudioBufferList>, output: UnsafeMutablePointer<AudioBufferList>) {
        let outs = UnsafeMutableAudioBufferListPointer(output)
        let ins = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard outs.count > 0, outs[0].mNumberChannels > 0 else { return }

        var frames = min(Int(outs[0].mDataByteSize) / (Int(outs[0].mNumberChannels) * 4), Self.scratchCapacity)
        let gotInput = readTap(ins, frames: &frames)
        if !gotInput {
            scratchL.update(repeating: 0, count: frames)
            scratchR.update(repeating: 0, count: frames)
        }

        renderer.process(left: scratchL, right: scratchR, frameCount: frames)

        var totalChannels = 0
        for buffer in outs { totalChannels += Int(buffer.mNumberChannels) }
        var channelBase = 0
        for buffer in outs {
            let channels = Int(buffer.mNumberChannels)
            guard channels > 0, let data = buffer.mData else { continue }
            let samples = data.assumingMemoryBound(to: Float.self)
            let bufferFrames = Int(buffer.mDataByteSize) / (channels * 4)
            for frame in 0..<bufferFrames {
                for c in 0..<channels {
                    var value: Float = 0
                    if frame < frames {
                        switch channelBase + c {
                        case 0: value = totalChannels == 1 ? 0.5 * (scratchL[frame] + scratchR[frame]) : scratchL[frame]
                        case 1: value = scratchR[frame]
                        default: value = 0
                        }
                    }
                    samples[frame * channels + c] = value
                }
            }
            channelBase += channels
        }
    }

    /// Copies the tap's audio (the last input stream(s) of the aggregate) into the scratch buffers.
    private func readTap(_ ins: UnsafeMutableAudioBufferListPointer, frames: inout Int) -> Bool {
        guard ins.count > 0 else { return false }
        let last = ins[ins.count - 1]
        let channels = Int(last.mNumberChannels)
        guard channels > 0, let data = last.mData, last.mDataByteSize > 0 else { return false }
        let samples = data.assumingMemoryBound(to: Float.self)
        frames = min(frames, Int(last.mDataByteSize) / (channels * 4))

        if channels >= 2 {
            for i in 0..<frames {
                scratchL[i] = samples[i * channels]
                scratchR[i] = samples[i * channels + 1]
            }
        } else if ins.count >= 2, ins[ins.count - 2].mNumberChannels == 1, let leftData = ins[ins.count - 2].mData {
            let leftSamples = leftData.assumingMemoryBound(to: Float.self)
            frames = min(frames, Int(ins[ins.count - 2].mDataByteSize) / 4)
            scratchL.update(from: leftSamples, count: frames)
            scratchR.update(from: samples, count: frames)
        } else {
            scratchL.update(from: samples, count: frames)
            scratchR.update(from: samples, count: frames)
        }
        return true
    }

    // MARK: - Helpers

    static func ownProcessObject() -> AudioObjectID? {
        var pid = getpid()
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                                UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object)
        return status == noErr && object != kAudioObjectUnknown ? object : nil
    }
}
