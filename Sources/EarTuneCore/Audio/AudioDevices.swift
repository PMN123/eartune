import CoreAudio
import Foundation

public struct AudioOutputDevice: Identifiable, Hashable, Sendable {
    public var id: AudioDeviceID
    public var uid: String
    public var name: String
    public var transportType: UInt32
    public var nominalSampleRate: Double

    public var isBluetooth: Bool {
        transportType == kAudioDeviceTransportTypeBluetooth || transportType == kAudioDeviceTransportTypeBluetoothLE
    }
    public var isVirtualOrAggregate: Bool {
        transportType == kAudioDeviceTransportTypeVirtual || transportType == kAudioDeviceTransportTypeAggregate
    }
}

/// Thin wrappers over the HAL property API.
public enum AudioDevices {
    public static func outputDevices() -> [AudioOutputDevice] {
        let ids: [AudioDeviceID] = getArray(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices) ?? []
        return ids.compactMap(device(id:)).filter { !$0.isVirtualOrAggregate }
    }

    public static func defaultOutputDevice() -> AudioOutputDevice? {
        guard let id: AudioDeviceID = get(AudioObjectID(kAudioObjectSystemObject),
                                          kAudioHardwarePropertyDefaultOutputDevice) else { return nil }
        return device(id: id)
    }

    public static func device(uid: String) -> AudioOutputDevice? {
        outputDevices().first { $0.uid == uid }
    }

    public static func device(id: AudioDeviceID) -> AudioOutputDevice? {
        guard outputChannelCount(id) > 0,
              let uid = getString(id, kAudioDevicePropertyDeviceUID) else { return nil }
        let name = getString(id, kAudioObjectPropertyName) ?? uid
        let transport: UInt32 = get(id, kAudioDevicePropertyTransportType) ?? 0
        let rate: Float64 = get(id, kAudioDevicePropertyNominalSampleRate) ?? 0
        return AudioOutputDevice(id: id, uid: uid, name: name, transportType: transport, nominalSampleRate: rate)
    }

    /// Main output volume (0...1), if the device exposes one.
    public static func volume(deviceID: AudioDeviceID) -> Float? {
        for element in [kAudioObjectPropertyElementMain, 1] {
            if let v: Float32 = get(deviceID, kAudioDevicePropertyVolumeScalar,
                                    scope: kAudioDevicePropertyScopeOutput, element: element) {
                return v
            }
        }
        return nil
    }

    public static func outputChannelCount(_ id: AudioDeviceID) -> Int {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration,
                                                 mScope: kAudioDevicePropertyScopeOutput,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    // MARK: - Property helpers

    public static func get<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                              scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                              element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> T? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
        guard AudioObjectHasProperty(object, &address) else { return nil }
        var size = UInt32(MemoryLayout<T>.size)
        let value = UnsafeMutablePointer<T>.allocate(capacity: 1)
        defer { value.deallocate() }
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, value) == noErr else { return nil }
        return value.pointee
    }

    public static func getArray<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                                   scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [T]? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr else { return nil }
        let count = Int(size) / MemoryLayout<T>.stride
        guard count > 0 else { return [] }
        let buffer = UnsafeMutablePointer<T>.allocate(capacity: count)
        defer { buffer.deallocate() }
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, buffer) == noErr else { return nil }
        return Array(UnsafeBufferPointer(start: buffer, count: count))
    }

    public static func getString(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<CFString?>.size)
        var value: Unmanaged<CFString>?
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr,
              let value else { return nil }
        return value.takeRetainedValue() as String
    }
}
