import Combine
import CoreAudio
import Foundation

/// Small wrappers around the Core Audio HAL property API.
enum AudioDevices {
    static let unknown = AudioObjectID(kAudioObjectUnknown)
    static let system = AudioObjectID(kAudioObjectSystemObject)

    static func propertyAddress(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    static func defaultOutputDevice() -> AudioDeviceID? {
        var address = propertyAddress(kAudioHardwarePropertyDefaultOutputDevice)
        var device = unknown
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(system, &address, 0, nil, &size, &device)
        return status == 0 && device != unknown ? device : nil
    }

    /// Devices that can play sound, in the HAL's order. Leaves out VYNL's own private EQ and
    /// listening devices.
    static func outputDevices() -> [AudioDeviceID] {
        var address = propertyAddress(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == 0 else { return [] }
        var devices = [AudioDeviceID](repeating: unknown, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &devices) == 0 else { return [] }
        return devices.filter { device in
            var streams = propertyAddress(kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput)
            var streamsSize: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(device, &streams, 0, nil, &streamsSize) == 0,
                  streamsSize > 0
            else { return false }
            let uid = self.uid(of: device) ?? ""
            return !uid.hasPrefix("com.spencermarchant.")
        }
    }

    /// Makes a device the Mac's sound output, like picking it in Control Center.
    @discardableResult
    static func setDefaultOutputDevice(_ device: AudioDeviceID) -> Bool {
        var address = propertyAddress(kAudioHardwarePropertyDefaultOutputDevice)
        var device = device
        let status = AudioObjectSetPropertyData(
            system, &address, 0, nil, UInt32(MemoryLayout<AudioDeviceID>.size), &device
        )
        return status == 0
    }

    static func name(of object: AudioObjectID) -> String? {
        stringProperty(kAudioObjectPropertyName, of: object)
    }

    static func uid(of device: AudioDeviceID) -> String? {
        stringProperty(kAudioDevicePropertyDeviceUID, of: device)
    }

    static func nominalSampleRate(of device: AudioObjectID) -> Double? {
        var address = propertyAddress(kAudioDevicePropertyNominalSampleRate)
        var rate = Float64(0)
        var size = UInt32(MemoryLayout<Float64>.size)
        let status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &rate)
        return status == 0 && rate > 0 ? rate : nil
    }

    /// The HAL's object for a process, needed to exclude DevDock from its own tap.
    static func processObject(for pid: pid_t) -> AudioObjectID? {
        var address = propertyAddress(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var pid = pid
        var object = unknown
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            system, &address, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object
        )
        return status == 0 && object != unknown ? object : nil
    }

    /// Whether any process other than VYNL is running audio output right now. A second opinion
    /// for the EQ watchdog when Now Playing knows nothing. Walks the HAL's process list, so call it
    /// rarely (the watchdog asks once a second at most).
    static func anyOtherProcessRunningOutput() -> Bool {
        var address = propertyAddress(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == 0, size > 0 else { return false }
        var processes = [AudioObjectID](repeating: unknown, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &processes) == 0 else { return false }
        let ownPID = getpid()
        for process in processes {
            var pidAddress = propertyAddress(kAudioProcessPropertyPID)
            var pid: pid_t = 0
            var pidSize = UInt32(MemoryLayout<pid_t>.size)
            guard AudioObjectGetPropertyData(process, &pidAddress, 0, nil, &pidSize, &pid) == 0,
                  pid != ownPID
            else { continue }
            var runningAddress = propertyAddress(kAudioProcessPropertyIsRunningOutput)
            var running: UInt32 = 0
            var runningSize = UInt32(MemoryLayout<UInt32>.size)
            if AudioObjectGetPropertyData(process, &runningAddress, 0, nil, &runningSize, &running) == 0,
               running != 0 {
                return true
            }
        }
        return false
    }

    /// How many input streams a device has (a headset's mic, an interface's inputs). In an
    /// aggregate built on the device, those buffers come before a tap's.
    static func inputStreamCount(of device: AudioDeviceID) -> Int {
        var address = propertyAddress(kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == 0 else { return 0 }
        return Int(size) / MemoryLayout<AudioStreamID>.size
    }

    /// Whether a device is still there (false once it's unplugged or switched off).
    static func isAlive(_ device: AudioDeviceID) -> Bool {
        var address = propertyAddress(kAudioDevicePropertyDeviceIsAlive)
        var alive: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(device, &address, 0, nil, &size, &alive) == 0 && alive != 0
    }

    static func tapFormat(of tap: AudioObjectID) -> AudioStreamBasicDescription? {
        var address = propertyAddress(kAudioTapPropertyFormat)
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = AudioObjectGetPropertyData(tap, &address, 0, nil, &size, &format)
        return status == 0 ? format : nil
    }

    private static func stringProperty(_ selector: AudioObjectPropertySelector, of object: AudioObjectID) -> String? {
        var address = propertyAddress(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value)
        guard status == 0, let value else { return nil }
        return value.takeRetainedValue() as String
    }
}

/// Publishes the current default output device ("JBL Tune 720BT", "MacBook Air Speakers").
/// Main thread only.
final class OutputDeviceMonitor: ObservableObject {
    @Published private(set) var deviceID: AudioDeviceID?
    @Published private(set) var deviceName = ""

    private var listener: AudioObjectPropertyListenerBlock?

    func start() {
        refresh()
        guard listener == nil else { return }
        var address = AudioDevices.propertyAddress(kAudioHardwarePropertyDefaultOutputDevice)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.refresh()
        }
        let status = AudioObjectAddPropertyListenerBlock(AudioDevices.system, &address, DispatchQueue.main, block)
        if status == 0 {
            listener = block
        }
    }

    private func refresh() {
        let id = AudioDevices.defaultOutputDevice()
        let name = id.flatMap { AudioDevices.name(of: $0) } ?? "No output"
        if name != deviceName {
            deviceName = name
        }
        if id != deviceID {
            deviceID = id
        }
    }
}
