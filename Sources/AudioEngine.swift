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
    /// The device's Core Audio UID. Unlike the numeric id, the UID survives
    /// replugs and relaunches, so it is the key the output-preference ranking
    /// stores. Falls back to the name if a device will not say.
    let uid: String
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

    /// The user's ranking of output devices, as device UIDs, highest preference
    /// first. Empty means the reroute feature is off: Signalman only switches
    /// when the user has ranked something. Stored UIDs of devices that are not
    /// currently connected are kept, so a powered-down device regains its place
    /// in the ranking when it returns.
    private(set) var priorityUIDs: [String]

    /// The user's display names, device UID to alias. The system name in Core
    /// Audio is read-only hardware text; an alias only changes what Signalman
    /// shows, in the menu, the settings pane and the current state. Keyed by UID
    /// so a rename survives replugs, and kept for devices that are not
    /// currently connected.
    private(set) var aliases: [String: String]

    /// The UID of the output that was the default at the last refresh. When a
    /// refresh finds this device gone from the list, the reroute fires. Updated
    /// only here and in `select` — deliberately NOT in `defaultOutputChanged`:
    /// when a device is unplugged, Core Audio fires the default-changed listener
    /// and the device-list listener in an unspecified order, and adopting the
    /// system's reassignment there would erase the very trigger the reroute
    /// needs. A manual switch in System Settings therefore leaves this stale
    /// until the next refresh; the reroute then honours the ranking, which is
    /// the behaviour the setting promises.
    private var lastKnownActiveUID: String?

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
        priorityUIDs = UserDefaults.standard.stringArray(forKey: Self.priorityKey) ?? []
        aliases = UserDefaults.standard.dictionary(forKey: Self.aliasKey) as? [String: String] ?? [:]
        registerSystemListeners()
        refresh()
        sigLog("AudioEngine started; \(devices.count) output devices, default \(String(describing: defaultDeviceID))")
    }

    private static let priorityKey = "outputPriority"
    private static let aliasKey = "deviceAliases"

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
        // A manual choice is the new active output for the reroute rule; the
        // device-list listener's next refresh re-confirms it.
        lastKnownActiveUID = devices.first { $0.id == id }?.uid
    }

    // MARK: - Output preference

    /// The devices in ranking order: ranked UIDs first, in the stored order,
    /// then anything unranked in enumeration order. Devices that are not
    /// currently connected do not appear but keep their place in `priorityUIDs`.
    var orderedDevices: [OutputDevice] {
        let rank = Dictionary(uniqueKeysWithValues: priorityUIDs.enumerated().map { ($1, $0) })
        return devices.enumerated()
            .sorted { lhs, rhs in
                let left = rank[lhs.element.uid] ?? Int.max
                let right = rank[rhs.element.uid] ?? Int.max
                if left != right { return left < right }
                return lhs.offset < rhs.offset
            }
            .map { $0.element }
    }

    /// Move a device up or down the ranking by `delta` rows. Persisting the
    /// reordered list ranks every connected device; UIDs of devices that are
    /// not connected keep their relative place at the end.
    func moveDevice(_ uid: String, by delta: Int) {
        var ordered = orderedDevices.map { $0.uid }
        guard let from = ordered.firstIndex(of: uid) else { return }
        let to = min(max(from + delta, 0), ordered.count - 1)
        guard to != from else { return }
        ordered.remove(at: from)
        ordered.insert(uid, at: to)
        let connected = Set(ordered)
        let away = priorityUIDs.filter { !connected.contains($0) }
        priorityUIDs = ordered + away
        UserDefaults.standard.set(priorityUIDs, forKey: Self.priorityKey)
        sigLog("preference: '\(ordered.joined(separator: " > "))'")
    }

    /// The name Signalman shows for a device: the user's alias if there is one,
    /// otherwise the system name.
    func displayName(_ device: OutputDevice) -> String {
        if let alias = aliases[device.uid], !alias.isEmpty { return alias }
        return device.name
    }

    /// Set or clear a device's display alias. An empty alias removes it and the
    /// system name shows again.
    func setAlias(_ uid: String, _ alias: String) {
        let trimmed = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            aliases.removeValue(forKey: uid)
        } else {
            aliases[uid] = trimmed
        }
        UserDefaults.standard.set(aliases, forKey: Self.aliasKey)
        sigLog("alias: '\(uid)' -> '\(trimmed.isEmpty ? "(system name)" : trimmed)'")
    }

    /// The highest-ranked connected device, or nil when nothing is ranked or no
    /// ranked device is connected. Pure, so the harness can test it.
    static func rerouteTarget(devices: [OutputDevice], priority: [String]) -> OutputDevice? {
        for uid in priority {
            if let device = devices.first(where: { $0.uid == uid }) { return device }
        }
        return nil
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

        // Reroute: the output that was active is no longer offered (powered
        // down, unplugged, sleep). Move to the highest-ranked device that is
        // still connected. A returning higher-ranked device does NOT yank the
        // audio back; the listener stays where the reroute left it until the
        // user chooses otherwise.
        if let activeUID = lastKnownActiveUID,
           !devices.contains(where: { $0.uid == activeUID }),
           let target = Self.rerouteTarget(devices: devices, priority: priorityUIDs),
           target.uid != activeUID {
            sigLog("active output '\(activeUID)' went away; rerouting to '\(target.name)' (id \(target.id))")
            select(target.id)
        }

        attachDeviceListeners()
        readVolumeAndMute()
        lastKnownActiveUID = devices.first { $0.id == defaultDeviceID }?.uid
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
            let uid = deviceUID(id) ?? name
            result.append(OutputDevice(id: id, uid: uid, name: name, sampleRateHz: rate, channelCount: channels))
        }
        return result
    }

    /// The device's stable UID (kAudioDevicePropertyDeviceUID). Survives replugs
    /// and relaunches, unlike the numeric id.
    private static func deviceUID(_ id: AudioObjectID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var uid: CFString?
        var size = UInt32(MemoryLayout<CFString?>.size)
        let status = withUnsafeMutablePointer(to: &uid) { pointer in
            AudioObjectGetPropertyData(id, &address, 0, nil, &size, pointer)
        }
        return status == noErr ? uid as String? : nil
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
