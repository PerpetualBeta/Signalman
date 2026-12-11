import CoreAudio
import Foundation
import Observation

/// Property selectors that Swift's CoreAudio module does not re-export. Packed from their
/// FourCC so we do not depend on which framework header the module map happens to expose.
/// - `vmvc` is kAudioHardwareServiceDeviceProperty_VirtualMainVolume from AudioToolbox's
///   AudioHardwareService.h: the user-facing main volume of the default output device.
/// - `mute` is kAudioDevicePropertyMute: the device's mute flag.
private func fourCC(_ s: String) -> AudioObjectPropertySelector {
    var v: UInt32 = 0
    for b in s.utf8 { v = (v << 8) | UInt32(b) }
    return v
}
private let kVirtualMainVolume = fourCC("vmvc")
private let kDeviceMute = fourCC("mute")

/// One audio output device the system currently offers, as shown in the menu.
struct OutputDevice: Identifiable, Equatable {
    let id: AudioObjectID
    let name: String
    /// Nominal sample rate in Hz, or nil when the device will not say (some offline or
    /// AirPlay devices refuse the read).
    let sampleRateHz: Double?
    let channelCount: Int

    /// The second line under the device name, e.g. "48 kHz · 2 ch".
    var detail: String {
        var parts: [String] = []
        if let rate = sampleRateHz, rate > 0 {
            parts.append(Self.format(rate))
        }
        if channelCount > 0 {
            parts.append("\(channelCount) ch")
        }
        return parts.joined(separator: " · ")
    }

    /// 44100 -> "44.1 kHz"; 48000 -> "48 kHz".
    static func format(_ hz: Double) -> String {
        let kHz = hz / 1000
        if kHz == Double(Int(kHz)) {
            return "\(Int(kHz)) kHz"
        }
        return String(format: "%.1f kHz", kHz)
    }
}

/// Owns every Core Audio interaction: the device list, the default-output selection,
/// volume and mute. All published state changes on the main actor.
@Observable
final class AudioEngine {
    private(set) var devices: [OutputDevice] = []
    private(set) var defaultDeviceID: AudioObjectID?

    /// Current output volume, 0...1, or nil when the selected device has no volume control.
    private(set) var volume: Double?
    private(set) var isMuted = false
    private(set) var supportsMute = false

    // Listeners are registered once per device and never removed. When a device goes
    // away its listener dies with it; a reconnecting device gets a new ID and a fresh
    // listener on the next refresh. For a menu-bar utility this bounded leak is the
    // simple correct trade against torn-down-and-rebuilt listener bookkeeping.
    private var listenedDeviceIDs: Set<AudioObjectID> = []

    /// Called on the main actor after any state change. The AppKit shell uses it to keep
    /// the bar icon in step with mute state from any source: this app, the keyboard keys,
    /// Control Centre, System Settings.
    var onStateChange: (() -> Void)?

    init() {
        registerSystemListeners()
        refresh()
        sigLog("AudioEngine started; \(devices.count) output devices, default \(String(describing: defaultDeviceID))")
    }

    // MARK: - Commands

    /// Make `id` the system default output. No-op when it already is.
    func select(_ id: AudioObjectID) {
        guard id != defaultDeviceID else { return }
        var deviceID = id
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let status = withUnsafePointer(to: &deviceID) { pointer in
            AudioObjectSetPropertyData(
                AudioObjectID(kAudioObjectSystemObject), &address, 0, nil,
                UInt32(MemoryLayout<AudioObjectID>.size), pointer)
        }
        if status == noErr {
            let name = devices.first { $0.id == id }?.name ?? "?\(id)"
            sigLog("default output -> \(name) (id \(id))")
        } else {
            sigLog("select(\(id)) FAILED status \(status)")
        }
        // The system listener fires and refreshes state; update optimistically too so
        // the checkmark moves even if the listener is slow.
        defaultDeviceID = id
        readVolumeAndMute()
    }

    func setVolume(_ value: Double) {
        guard let id = defaultDeviceID else { return }
        let clamped = min(max(value, 0), 1)
        var v = Float32(clamped)
        var address = AudioObjectPropertyAddress(
            mSelector: kVirtualMainVolume,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        let status = withUnsafePointer(to: &v) { pointer in
            AudioObjectSetPropertyData(
                id, &address, 0, nil, UInt32(MemoryLayout<Float32>.size), pointer)
        }
        if status != noErr {
            sigLog("setVolume FAILED status \(status) on device \(id)")
            return
        }
        volume = Double(clamped)
        // Dragging the slider while muted means "play at this level", so unmute.
        if isMuted { setMuted(false) }
        notifyChange()
    }

    func setMuted(_ muted: Bool) {
        guard let id = defaultDeviceID, supportsMute else { return }
        var value: UInt32 = muted ? 1 : 0
        var address = AudioObjectPropertyAddress(
            mSelector: kDeviceMute,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        let status = withUnsafeMutablePointer(to: &value) { pointer in
            AudioObjectSetPropertyData(
                id, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), pointer)
        }
        if status != noErr {
            sigLog("setMuted FAILED status \(status) on device \(id)")
            return
        }
        isMuted = muted
        sigLog("mute -> \(muted) on device \(id)")
        notifyChange()
    }

    private func notifyChange() {
        onStateChange?()
    }

    // MARK: - State refresh

    /// Re-read the whole world: device list, default output, volume and mute.
    func refresh() {
        devices = Self.outputDevices()
        defaultDeviceID = Self.currentDefaultOutputDevice()
        attachDeviceListeners()
        readVolumeAndMute()
    }

    private func readVolumeAndMute() {
        guard let id = defaultDeviceID else {
            volume = nil
            isMuted = false
            supportsMute = false
            return
        }
        var volumeAddress = AudioObjectPropertyAddress(
            mSelector: kVirtualMainVolume,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        if AudioObjectHasProperty(id, &volumeAddress),
           let v = Self.getFloat32(id, &volumeAddress) {
            volume = Double(v)
        } else {
            volume = nil
        }
        var muteAddress = AudioObjectPropertyAddress(
            mSelector: kDeviceMute,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        supportsMute = AudioObjectHasProperty(id, &muteAddress)
        if supportsMute, let m = Self.getUInt32(id, &muteAddress) {
            isMuted = m != 0
        } else {
            isMuted = false
        }
        notifyChange()
    }

    /// Register listeners for devices we have not seen before. Runs on main.
    private func attachDeviceListeners() {
        for device in devices where !listenedDeviceIDs.contains(device.id) {
            listenedDeviceIDs.insert(device.id)
            addListener(device.id, kVirtualMainVolume, .output) { [weak self] in
                self?.volumeChangedExternally()
            }
            addListener(device.id, kDeviceMute, .output) { [weak self] in
                self?.volumeChangedExternally()
            }
            addListener(device.id, kAudioDevicePropertyNominalSampleRate, .global) { [weak self] in
                self?.refresh()
            }
        }
    }

    private func volumeChangedExternally() {
        // Keyboard volume keys, another app, or the system UI moved it.
        readVolumeAndMute()
    }

    // MARK: - System listeners

    private func registerSystemListeners() {
        // Default output changed (device unplugged, user picked one in System Settings).
        addListener(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, .global) { [weak self] in
            self?.defaultOutputChanged()
        }
        // Device list changed (plug in, wake, AirPlay appears or leaves).
        addListener(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices, .global) { [weak self] in
            self?.refresh()
        }
    }

    private func defaultOutputChanged() {
        let newDefault = Self.currentDefaultOutputDevice()
        if newDefault != defaultDeviceID {
            let name = devices.first { $0.id == newDefault }?.name ?? "?\(String(describing: newDefault))"
            sigLog("default output changed externally -> \(name)")
        }
        defaultDeviceID = newDefault
        readVolumeAndMute()
    }

    // MARK: - Low-level Core Audio

    private enum Scope { case global, output }

    private func addListener(_ objectID: AudioObjectID, _ selector: AudioObjectPropertySelector,
                             _ scope: Scope, _ handler: @escaping () -> Void) {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope == .output ? kAudioObjectPropertyScopeOutput : kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        // The imported block type is (UInt32, UnsafePointer<AudioObjectPropertyAddress>) -> Void.
        let block: AudioObjectPropertyListenerBlock = { _, _ in handler() }
        let status = AudioObjectAddPropertyListenerBlock(objectID, &address, DispatchQueue.main, block)
        if status != noErr {
            sigLog("addListener FAILED selector \(selector) on \(objectID) status \(status)")
        }
    }

    private static func getFloat32(_ objectID: AudioObjectID, _ address: UnsafePointer<AudioObjectPropertyAddress>) -> Float32? {
        var value = Float32(0)
        var size = UInt32(MemoryLayout<Float32>.size)
        let status = AudioObjectGetPropertyData(objectID, address, 0, nil, &size, &value)
        return status == noErr ? value : nil
    }

    private static func getUInt32(_ objectID: AudioObjectID, _ address: UnsafePointer<AudioObjectPropertyAddress>) -> UInt32? {
        var value = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(objectID, address, 0, nil, &size, &value)
        return status == noErr ? value : nil
    }

    // MARK: - Static reads (no state touched; safe from any context)

    private static func currentDefaultOutputDevice() -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var deviceID = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID)
        return status == noErr ? deviceID : nil
    }

    /// Every device the system exposes as an output: has a name and reports at least one
    /// output buffer with a nonzero channel count. AirPlay receivers show up here the
    /// same as wired ports, because Core Audio presents them as devices.
    private static func outputDevices() -> [OutputDevice] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        var status = AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size)
        guard status == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: AudioObjectID(0), count: Int(size) / MemoryLayout<AudioObjectID>.size)
        status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids)
        guard status == noErr else { return [] }

        var result: [OutputDevice] = []
        for id in ids {
            guard let name = deviceName(id), !name.isEmpty else { continue }
            let channels = outputBufferListChannelCount(id)
            guard channels > 0 else { continue }
            let rate = nominalSampleRate(id)
            result.append(OutputDevice(id: id, name: name, sampleRateHz: rate, channelCount: channels))
        }
        return result
    }

    private static func deviceName(_ id: AudioObjectID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var name: CFString?
        var size = UInt32(MemoryLayout<CFString?>.size)
        let status = withUnsafeMutablePointer(to: &name) { pointer in
            AudioObjectGetPropertyData(id, &address, 0, nil, &size, pointer)
        }
        return status == noErr ? name as String? : nil
    }

    /// Output channel count from kAudioDevicePropertyStreamConfiguration in the output
    /// scope: an AudioBufferList whose buffers each carry mNumberChannels. Returns 0 for
    /// a device with no output, which is how we filter to output-only devices.
    private static func outputBufferListChannelCount(_ id: AudioObjectID) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else {
            return 0
        }
        let list = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { list.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, list) == noErr else {
            return 0
        }
        // UnsafeMutableAudioBufferListPointer offsets past the mNumberBuffers header and
        // walks the real AudioBuffer array; reading the raw struct directly would read
        // the header as the first buffer's channel count.
        let bufferList = UnsafeMutableAudioBufferListPointer(list.assumingMemoryBound(to: AudioBufferList.self))
        var total = 0
        for buffer in bufferList {
            total += Int(buffer.mNumberChannels)
        }
        return total
    }

    private static func nominalSampleRate(_ id: AudioObjectID) -> Double? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var rate = Float64(0)
        var size = UInt32(MemoryLayout<Float64>.size)
        let status = AudioObjectGetPropertyData(id, &address, 0, nil, &size, &rate)
        return status == noErr ? Double(rate) : nil
    }
}
