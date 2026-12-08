import AudioToolbox
import CoreAudio
import Foundation

protocol InputMuteAudioSessionControlling: AnyObject, Sendable {
    func setHandlers(
        onActivated: (@Sendable () -> Void)?,
        onHardwareMuteChange: (@Sendable (Bool) -> Void)?
    )
    func activate(microphoneUID: String?)
    func deactivate()
}

final class NoOpInputMuteAudioSession: InputMuteAudioSessionControlling, @unchecked Sendable {
    func setHandlers(
        onActivated _: (@Sendable () -> Void)?,
        onHardwareMuteChange _: (@Sendable (Bool) -> Void)?
    ) {}
    func activate(microphoneUID _: String?) {}
    func deactivate() {}
}

/// Maintains a lightweight, input-only Core Audio `AUHAL` session on the active
/// microphone so macOS routes AirPods / Bluetooth accessory mute gestures to
/// `AVAudioApplication.shared` even when audio samples are captured through
/// ScreenCaptureKit. Never touches output audio or opens the virtual mic.
final class InProcessInputMuteSession: InputMuteAudioSessionControlling, @unchecked Sendable {
    private let queue = DispatchQueue(label: "local.meeting.recorder.input-mute-session")
    private let deviceResolver: @Sendable (String?) -> AudioDeviceID?
    private var onActivated: (@Sendable () -> Void)?
    private var onHardwareMuteChange: (@Sendable (Bool) -> Void)?

    private var requestedUID: String?
    private var isActive = false
    private var audioUnit: AudioUnit?
    private var activeDeviceID: AudioDeviceID?
    private var sampleRateListener: AudioObjectPropertyListenerBlock?
    private var aliveListener: AudioObjectPropertyListenerBlock?
    private var hardwareMuteListener: AudioObjectPropertyListenerBlock?
    private var generation: UInt64 = 0

    init(
        deviceResolver: @escaping @Sendable (String?) -> AudioDeviceID? = { InProcessInputMuteSession.defaultResolveDeviceID(for: $0) },
        onActivated: (@Sendable () -> Void)? = nil,
        onHardwareMuteChange: (@Sendable (Bool) -> Void)? = nil
    ) {
        self.deviceResolver = deviceResolver
        self.onActivated = onActivated
        self.onHardwareMuteChange = onHardwareMuteChange
    }

    deinit {
        queue.sync {
            tearDownLocked()
        }
    }

    func setHandlers(
        onActivated: (@Sendable () -> Void)?,
        onHardwareMuteChange: (@Sendable (Bool) -> Void)?
    ) {
        queue.async { [weak self] in
            guard let self else { return }
            self.onActivated = onActivated
            self.onHardwareMuteChange = onHardwareMuteChange
            if let deviceID = self.activeDeviceID, self.hardwareMuteListener == nil, onHardwareMuteChange != nil {
                self.installHardwareMuteListenerLocked(deviceID: deviceID, expectedGeneration: self.generation)
            }
        }
    }

    func activate(microphoneUID: String?) {
        queue.async { [weak self] in
            guard let self else { return }
            self.requestedUID = microphoneUID
            self.isActive = true
            let resolvedID = self.deviceResolver(microphoneUID)
            if let resolvedID, self.audioUnit != nil, self.activeDeviceID == resolvedID {
                self.onActivated?()
                return
            }
            self.tearDownLocked()
            guard let resolvedID else { return }
            if self.startUnitLocked(deviceID: resolvedID) {
                self.installListenersLocked(deviceID: resolvedID)
                self.onActivated?()
            }
        }
    }

    func deactivate() {
        queue.async { [weak self] in
            guard let self else { return }
            self.isActive = false
            self.requestedUID = nil
            self.tearDownLocked()
        }
    }

    static func defaultResolveDeviceID(for microphoneUID: String?) -> AudioDeviceID? {
        if let microphoneUID, !microphoneUID.isEmpty {
            guard microphoneUID != VirtualMicInstallation.deviceUID else { return nil }
            return AudioDeviceManager.inputDeviceID(forUID: microphoneUID)
        }
        guard let defaultID = AudioDeviceManager.defaultInputDeviceID() else { return nil }
        if AudioDeviceManager.deviceUID(for: defaultID) == VirtualMicInstallation.deviceUID {
            return nil
        }
        return defaultID
    }

    private func startUnitLocked(deviceID: AudioDeviceID) -> Bool {
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let component = AudioComponentFindNext(nil, &description) else {
            return false
        }

        var unit: AudioUnit?
        guard AudioComponentInstanceNew(component, &unit) == noErr, let unit else {
            return false
        }

        func fail() -> Bool {
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
            return false
        }

        var enableInput: UInt32 = 1
        guard AudioUnitSetProperty(
            unit,
            kAudioOutputUnitProperty_EnableIO,
            kAudioUnitScope_Input,
            1,
            &enableInput,
            UInt32(MemoryLayout<UInt32>.size)
        ) == noErr else {
            return fail()
        }

        var disableOutput: UInt32 = 0
        guard AudioUnitSetProperty(
            unit,
            kAudioOutputUnitProperty_EnableIO,
            kAudioUnitScope_Output,
            0,
            &disableOutput,
            UInt32(MemoryLayout<UInt32>.size)
        ) == noErr else {
            return fail()
        }

        var targetDeviceID = deviceID
        guard AudioUnitSetProperty(
            unit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &targetDeviceID,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        ) == noErr else {
            return fail()
        }

        var deviceFormat = AudioStreamBasicDescription()
        var formatSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        if AudioUnitGetProperty(
            unit,
            kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Input,
            1,
            &deviceFormat,
            &formatSize
        ) == noErr, deviceFormat.mSampleRate > 0, deviceFormat.mChannelsPerFrame > 0 {
            _ = AudioUnitSetProperty(
                unit,
                kAudioUnitProperty_StreamFormat,
                kAudioUnitScope_Output,
                1,
                &deviceFormat,
                formatSize
            )
        }

        var callback = AURenderCallbackStruct(
            inputProc: Self.silentInputCallback,
            inputProcRefCon: nil
        )
        guard AudioUnitSetProperty(
            unit,
            kAudioOutputUnitProperty_SetInputCallback,
            kAudioUnitScope_Global,
            0,
            &callback,
            UInt32(MemoryLayout<AURenderCallbackStruct>.size)
        ) == noErr else {
            return fail()
        }

        guard AudioUnitInitialize(unit) == noErr,
              AudioOutputUnitStart(unit) == noErr else {
            return fail()
        }

        audioUnit = unit
        activeDeviceID = deviceID
        return true
    }

    private func installListenersLocked(deviceID: AudioDeviceID) {
        generation &+= 1
        let expectedGeneration = generation

        // Restart the AUHAL unit cleanly when Bluetooth AirPods transition
        // between A2DP and HFP sample rates during a call.
        var rateAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectHasProperty(deviceID, &rateAddress) {
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                self?.restartForFormatChange(expectedGeneration: expectedGeneration)
            }
            if AudioObjectAddPropertyListenerBlock(deviceID, &rateAddress, queue, block) == noErr {
                sampleRateListener = block
            }
        }

        var aliveAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectHasProperty(deviceID, &aliveAddress) {
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                self?.handleDeviceAliveChange(deviceID: deviceID, expectedGeneration: expectedGeneration)
            }
            if AudioObjectAddPropertyListenerBlock(deviceID, &aliveAddress, queue, block) == noErr {
                aliveListener = block
            }
        }

        installHardwareMuteListenerLocked(deviceID: deviceID, expectedGeneration: expectedGeneration)
    }

    private func installHardwareMuteListenerLocked(deviceID: AudioDeviceID, expectedGeneration: UInt64) {
        guard hardwareMuteListener == nil, let onHardwareMuteChange else { return }
        var muteAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectHasProperty(deviceID, &muteAddress) {
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                guard let self, self.isActive, self.generation == expectedGeneration,
                      let muted = AudioDeviceManager.isInputMuted(deviceID: deviceID) else {
                    return
                }
                onHardwareMuteChange(muted)
            }
            if AudioObjectAddPropertyListenerBlock(deviceID, &muteAddress, queue, block) == noErr {
                hardwareMuteListener = block
            }
        }
    }

    private func restartForFormatChange(expectedGeneration: UInt64) {
        guard isActive, generation == expectedGeneration else { return }
        let uid = requestedUID
        tearDownLocked()
        guard let deviceID = deviceResolver(uid) else { return }
        if startUnitLocked(deviceID: deviceID) {
            installListenersLocked(deviceID: deviceID)
            onActivated?()
        }
    }

    private func handleDeviceAliveChange(deviceID: AudioDeviceID, expectedGeneration: UInt64) {
        guard isActive, generation == expectedGeneration else { return }
        var alive: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &alive)
        if status != noErr || alive == 0 {
            tearDownLocked()
        }
    }

    private func tearDownLocked() {
        generation &+= 1
        if let deviceID = activeDeviceID {
            if let sampleRateListener {
                var address = AudioObjectPropertyAddress(
                    mSelector: kAudioDevicePropertyNominalSampleRate,
                    mScope: kAudioObjectPropertyScopeGlobal,
                    mElement: kAudioObjectPropertyElementMain
                )
                AudioObjectRemovePropertyListenerBlock(deviceID, &address, queue, sampleRateListener)
                self.sampleRateListener = nil
            }
            if let aliveListener {
                var address = AudioObjectPropertyAddress(
                    mSelector: kAudioDevicePropertyDeviceIsAlive,
                    mScope: kAudioObjectPropertyScopeGlobal,
                    mElement: kAudioObjectPropertyElementMain
                )
                AudioObjectRemovePropertyListenerBlock(deviceID, &address, queue, aliveListener)
                self.aliveListener = nil
            }
            if let hardwareMuteListener {
                var address = AudioObjectPropertyAddress(
                    mSelector: kAudioDevicePropertyMute,
                    mScope: kAudioDevicePropertyScopeInput,
                    mElement: kAudioObjectPropertyElementMain
                )
                AudioObjectRemovePropertyListenerBlock(deviceID, &address, queue, hardwareMuteListener)
                self.hardwareMuteListener = nil
            }
        }
        if let unit = audioUnit {
            AudioOutputUnitStop(unit)
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
            audioUnit = nil
        }
        activeDeviceID = nil
    }

    private static let silentInputCallback: AURenderCallback = { _, _, _, _, _, _ in
        noErr
    }
}
