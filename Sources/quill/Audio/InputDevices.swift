import CoreAudio
import Foundation

/// Decides which microphone a session records.
///
/// Rule: record the Bluetooth headset microphone that another app is
/// capturing from; otherwise the system default input.
///
/// Why not simply the default input: on 2026-11-16 the default input stayed
/// "MacBook Pro Microphone" while Zoom opened the AirPods microphone itself
/// (coreaudiod: `BluetoothHALPlugIn_StartIO … zoom.us`, which is what switched
/// the AirPods to 24 kHz hands-free). The call's voice went through a device
/// macOS never reported as default. A headset microphone only runs when an app
/// deliberately uses it, so "in use by another process" identifies the call's
/// microphone without a picker. Why not always the headset when connected:
/// opening its microphone forces hands-free mode and degrades everything the
/// user hears, so quill only follows an app that already did that.
// ponytail: only Bluetooth inputs are followed; a non-default USB mic picked
// inside a call app is not detected. Extend `choose` if that setup appears.
enum InputDevices {
    struct Candidate: Equatable {
        let id: AudioDeviceID
        let isBluetooth: Bool
        let usedByOtherProcess: Bool
    }

    static func choose(defaultInput: AudioDeviceID?, candidates: [Candidate]) -> AudioDeviceID? {
        candidates.first { $0.isBluetooth && $0.usedByOtherProcess }?.id ?? defaultInput
    }

    static func preferred() -> AudioDeviceID? {
        choose(defaultInput: defaultInput(), candidates: candidates())
    }

    static func defaultInput() -> AudioDeviceID? {
        let device: AudioDeviceID? = value(
            AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice
        )
        return device == 0 ? nil : device
    }

    static func name(of device: AudioDeviceID) -> String? {
        let name: Unmanaged<CFString>? = value(device, kAudioObjectPropertyName)
        return name?.takeRetainedValue() as String?
    }

    /// Input devices other processes are capturing from right now.
    static func candidates() -> [Candidate] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var devices: Set<AudioDeviceID> = []
        for process in list(system, kAudioHardwarePropertyProcessObjectList) {
            let pid: pid_t? = value(process, kAudioProcessPropertyPID)
            let running: UInt32? = value(process, kAudioProcessPropertyIsRunningInput)
            guard pid != getpid(), running == 1 else { continue }
            devices.formUnion(list(process, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeInput))
        }
        return devices.sorted().map { device in
            let transport: UInt32? = value(device, kAudioDevicePropertyTransportType)
            return Candidate(
                id: device,
                isBluetooth: transport == kAudioDeviceTransportTypeBluetooth
                    || transport == kAudioDeviceTransportTypeBluetoothLE,
                usedByOtherProcess: true
            )
        }
    }

    private static func address(
        _ selector: AudioObjectPropertySelector,
        _ scope: AudioObjectPropertyScope
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain
        )
    }

    private static func value<T>(
        _ object: AudioObjectID,
        _ selector: AudioObjectPropertySelector
    ) -> T? {
        var address = address(selector, kAudioObjectPropertyScopeGlobal)
        var size = UInt32(MemoryLayout<T>.size)
        let pointer = UnsafeMutablePointer<T>.allocate(capacity: 1)
        defer { pointer.deallocate() }
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, pointer) == noErr,
              size == UInt32(MemoryLayout<T>.size) else { return nil }
        return pointer.pointee
    }

    private static func list(
        _ object: AudioObjectID,
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> [AudioObjectID] {
        var address = address(selector, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr, size > 0 else {
            return []
        }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return Array(ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }
}
