import AudioToolbox
import CoreAudio
import Foundation

/// `AudioSystem` backed by the Core Audio HAL. Handlers run on the main queue.
public final class CoreAudioSystem: AudioSystem {
    private let dispatcher = ListenerDispatcher.main
    private let channels: [AudioObjectPropertyElement] = [1, 2]

    public init() {}

    // MARK: Reading

    public func defaultOutputDevice() -> DeviceID? {
        var address = Self.address(kAudioHardwarePropertyDefaultOutputDevice, scope: kAudioObjectPropertyScopeGlobal)
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
        guard status == noErr, device != kAudioObjectUnknown else { return nil }
        return device
    }

    public func snapshot(of device: DeviceID) -> DeviceSnapshot? {
        guard isAlive(device) else { return nil }
        let deviceName = name(of: device)
        let volumeAddress = volumeAddress(for: device)
        return DeviceSnapshot(
            name: deviceName,
            outputKind: outputKind(of: device, name: deviceName),
            volume: volumeAddress.flatMap { readFloat(device, $0) },
            isMuted: readMute(device),
            canSetVolume: volumeAddress.map { isSettable(device, $0) } ?? false,
            canSetMute: !muteAddresses(for: device).filter { isSettable(device, $0) }.isEmpty
        )
    }

    private func isAlive(_ device: DeviceID) -> Bool {
        var address = Self.address(kAudioDevicePropertyDeviceIsAlive, scope: kAudioObjectPropertyScopeGlobal)
        var alive: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &alive)
        // Some devices don't report liveness; treat them as alive.
        return status != noErr || alive != 0
    }

    private func name(of device: DeviceID) -> String? {
        var address = Self.address(kAudioObjectPropertyName, scope: kAudioObjectPropertyScopeGlobal)
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &name)
        guard status == noErr, let name else { return nil }
        return name.takeRetainedValue() as String
    }

    private func outputKind(of device: DeviceID, name: String?) -> OutputDeviceKind {
        if activeDataSourceKind(of: device) == kAudioStreamTerminalTypeHeadphones {
            return .headphones
        }
        if outputStreams(of: device).contains(where: { stream in
            let address = Self.address(kAudioStreamPropertyTerminalType, scope: kAudioObjectPropertyScopeGlobal)
            return readUInt32(stream, address) == kAudioStreamTerminalTypeHeadphones
        }) {
            return .headphones
        }
        return Self.nameSuggestsHeadphones(name) ? .headphones : .other
    }

    /// Some Bluetooth devices omit terminal metadata, so known headphone naming is a fallback.
    private static func nameSuggestsHeadphones(_ name: String?) -> Bool {
        guard let name else { return false }
        let normalized = name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        let terms = [
            "airpods", "earbuds", "earphones", "headphones", "headset",
            "galaxy buds", "pixel buds", "powerbeats", "beats fit", "beats flex",
            "beats solo", "beats studio", "イヤホン", "ヘッドホン", "ヘッドセット",
        ]
        return terms.contains { normalized.localizedStandardContains($0) }
    }

    private func outputStreams(of device: DeviceID) -> [AudioObjectID] {
        let address = Self.address(kAudioDevicePropertyStreams)
        return readObjectIDs(device, address)
    }

    private func activeDataSourceKind(of device: DeviceID) -> UInt32? {
        let sourceAddress = Self.address(kAudioDevicePropertyDataSource)
        guard var sourceID = readUInt32(device, sourceAddress) else { return nil }

        var kind: UInt32 = 0
        var kindAddress = Self.address(kAudioDevicePropertyDataSourceKindForID)
        let status = withUnsafeMutablePointer(to: &sourceID) { sourcePointer in
            withUnsafeMutablePointer(to: &kind) { kindPointer in
                var translation = AudioValueTranslation(
                    mInputData: UnsafeMutableRawPointer(sourcePointer),
                    mInputDataSize: UInt32(MemoryLayout<UInt32>.size),
                    mOutputData: UnsafeMutableRawPointer(kindPointer),
                    mOutputDataSize: UInt32(MemoryLayout<UInt32>.size)
                )
                var size = UInt32(MemoryLayout<AudioValueTranslation>.size)
                return AudioObjectGetPropertyData(device, &kindAddress, 0, nil, &size, &translation)
            }
        }
        return status == noErr ? kind : nil
    }

    /// Prefers the virtual main volume, falling back to the main-element volume scalar.
    private func volumeAddress(for device: DeviceID) -> AudioObjectPropertyAddress? {
        let candidates = [
            Self.address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume),
            Self.address(kAudioDevicePropertyVolumeScalar),
        ]
        return candidates.first { hasProperty(device, $0) }
    }

    /// The main mute control, or per-channel mutes when there is no main one.
    private func muteAddresses(for device: DeviceID) -> [AudioObjectPropertyAddress] {
        let main = Self.address(kAudioDevicePropertyMute)
        if hasProperty(device, main) { return [main] }
        return channels
            .map { Self.address(kAudioDevicePropertyMute, element: $0) }
            .filter { hasProperty(device, $0) }
    }

    private func readMute(_ device: DeviceID) -> Bool? {
        let values = muteAddresses(for: device).compactMap { readUInt32(device, $0) }
        guard !values.isEmpty else { return nil }
        return values.allSatisfy { $0 != 0 }
    }

    // MARK: Writing

    @discardableResult
    public func setVolume(_ volume: Float, on device: DeviceID) -> Bool {
        guard var address = volumeAddress(for: device) else { return false }
        var value = Float32(volume)
        let size = UInt32(MemoryLayout<Float32>.size)
        return AudioObjectSetPropertyData(device, &address, 0, nil, size, &value) == noErr
    }

    @discardableResult
    public func setMute(_ muted: Bool, on device: DeviceID) -> Bool {
        let addresses = muteAddresses(for: device).filter { isSettable(device, $0) }
        guard !addresses.isEmpty else { return false }
        var ok = true
        for var address in addresses {
            var value: UInt32 = muted ? 1 : 0
            let size = UInt32(MemoryLayout<UInt32>.size)
            ok = AudioObjectSetPropertyData(device, &address, 0, nil, size, &value) == noErr && ok
        }
        return ok
    }

    // MARK: Observing

    public func observeOutputDevices(_ handler: @escaping () -> Void) -> ObservationToken {
        let id = dispatcher.register(handler)
        let listeners = addListeners(
            to: AudioObjectID(kAudioObjectSystemObject),
            addresses: [
                Self.address(kAudioHardwarePropertyDefaultOutputDevice, scope: kAudioObjectPropertyScopeGlobal),
                Self.address(kAudioHardwarePropertyDevices, scope: kAudioObjectPropertyScopeGlobal),
            ],
            id: id
        )
        return ObservationToken { [dispatcher] in
            listeners.remove()
            dispatcher.unregister(id)
        }
    }

    public func observeDevice(_ device: DeviceID, _ handler: @escaping () -> Void) -> ObservationToken {
        var addresses = [
            Self.address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume),
            Self.address(kAudioDevicePropertyVolumeScalar),
            Self.address(kAudioDevicePropertyMute),
            Self.address(kAudioDevicePropertyDeviceIsAlive, scope: kAudioObjectPropertyScopeGlobal),
            Self.address(kAudioObjectPropertyControlList, scope: kAudioObjectPropertyScopeGlobal),
            Self.address(kAudioObjectPropertyName, scope: kAudioObjectPropertyScopeGlobal),
            Self.address(kAudioDevicePropertyDataSource),
            Self.address(kAudioDevicePropertyStreams),
        ]
        for channel in channels {
            addresses.append(Self.address(kAudioDevicePropertyVolumeScalar, element: channel))
            addresses.append(Self.address(kAudioDevicePropertyMute, element: channel))
        }
        // One ID for the device and its streams, so a burst of changes runs the handler once.
        let id = dispatcher.register(handler)
        let deviceListeners = addListeners(to: device, addresses: addresses, id: id)
        let streamListeners = outputStreams(of: device).map { stream in
            addListeners(
                to: stream,
                addresses: [Self.address(kAudioStreamPropertyTerminalType, scope: kAudioObjectPropertyScopeGlobal)],
                id: id
            )
        }
        return ObservationToken { [dispatcher] in
            deviceListeners.remove()
            streamListeners.forEach { $0.remove() }
            dispatcher.unregister(id)
        }
    }

    /// Uses the function-pointer listener API rather than `AudioObjectAddPropertyListenerBlock`:
    /// on macOS 26 every block add/remove pair leaves state behind inside Core Audio, so
    /// memory grows and each later notification gets slower the longer the app runs.
    private func addListeners(
        to object: AudioObjectID,
        addresses: [AudioObjectPropertyAddress],
        id: Int
    ) -> RegisteredListeners {
        let context = UnsafeMutableRawPointer(bitPattern: id)
        // Registration fails for properties the object lacks; only keep the ones that succeeded.
        let registered = addresses.filter { address in
            var address = address
            return AudioObjectAddPropertyListener(object, &address, coreAudioListener, context) == noErr
        }
        return RegisteredListeners(object: object, addresses: registered, context: context)
    }

    private struct RegisteredListeners {
        let object: AudioObjectID
        let addresses: [AudioObjectPropertyAddress]
        let context: UnsafeMutableRawPointer?

        func remove() {
            for var address in addresses {
                AudioObjectRemovePropertyListener(object, &address, coreAudioListener, context)
            }
        }
    }

    // MARK: Helpers

    private static func address(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioDevicePropertyScopeOutput,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    private func hasProperty(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress) -> Bool {
        var address = address
        return AudioObjectHasProperty(object, &address)
    }

    private func isSettable(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress) -> Bool {
        var address = address
        var settable: DarwinBoolean = false
        return AudioObjectIsPropertySettable(object, &address, &settable) == noErr && settable.boolValue
    }

    private func readFloat(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress) -> Float? {
        var address = address
        var value: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else { return nil }
        return min(1, max(0, value))
    }

    private func readUInt32(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress) -> UInt32? {
        var address = address
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    private func readObjectIDs(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress) -> [AudioObjectID] {
        var address = address
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr,
              size >= UInt32(MemoryLayout<AudioObjectID>.size) else { return [] }
        var values = [AudioObjectID](
            repeating: kAudioObjectUnknown,
            count: Int(size) / MemoryLayout<AudioObjectID>.size
        )
        let status = values.withUnsafeMutableBytes { buffer in
            AudioObjectGetPropertyData(object, &address, 0, nil, &size, buffer.baseAddress!)
        }
        return status == noErr ? values : []
    }
}

/// Called by Core Audio on its own thread. The client data is a `ListenerDispatcher` ID,
/// not a pointer, so a callback that arrives after removal can't touch freed memory.
private func coreAudioListener(
    _ object: AudioObjectID,
    _ count: UInt32,
    _ addresses: UnsafePointer<AudioObjectPropertyAddress>,
    _ context: UnsafeMutableRawPointer?
) -> OSStatus {
    ListenerDispatcher.main.notify(Int(bitPattern: context))
    return noErr
}
