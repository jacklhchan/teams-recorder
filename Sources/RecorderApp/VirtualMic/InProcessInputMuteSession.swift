import AudioToolbox
import CoreAudio
import CoreMedia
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

/// Captures microphone audio directly in-process via a lightweight, input-only
/// Core Audio `AUHAL` unit so `com.apple.replayd` never opens the microphone
/// and macOS routes AirPods / Bluetooth mute gestures cleanly to both the call
/// app (e.g. Microsoft Teams) and `LocalMeetingRecorder`'s `AVAudioApplication`.
final class InProcessInputMuteSession: InputMuteAudioSessionControlling, @unchecked Sendable {
    private static let maximumRenderFrames = 4_096

    private final class RenderContext {
        let unit: AudioUnit
        let sampleRate: Double
        let channelCount: Int
        let onPacket: (@Sendable (OwnedAudioPacket) -> Void)?
        var channelBuffers: [[Float]]
        let rawAudioBufferList: UnsafeMutableRawPointer
        let audioBufferList: UnsafeMutablePointer<AudioBufferList>

        init(
            unit: AudioUnit,
            sampleRate: Double,
            channelCount: Int,
            onPacket: (@Sendable (OwnedAudioPacket) -> Void)?
        ) {
            self.unit = unit
            self.sampleRate = sampleRate
            self.channelCount = channelCount
            self.onPacket = onPacket
            self.channelBuffers = (0..<channelCount).map { _ in
                [Float](repeating: 0, count: InProcessInputMuteSession.maximumRenderFrames)
            }
            let headerBytes = MemoryLayout<AudioBufferList>.offset(of: \.mBuffers)!
            let byteCount = max(
                MemoryLayout<AudioBufferList>.size,
                headerBytes + channelCount * MemoryLayout<AudioBuffer>.stride
            )
            self.rawAudioBufferList = UnsafeMutableRawPointer.allocate(
                byteCount: byteCount,
                alignment: MemoryLayout<AudioBufferList>.alignment
            )
            self.audioBufferList = rawAudioBufferList.bindMemory(to: AudioBufferList.self, capacity: 1)
            self.audioBufferList.pointee.mNumberBuffers = UInt32(channelCount)
        }

        deinit {
            rawAudioBufferList.deallocate()
        }
    }

    private let queue = DispatchQueue(label: "local.meeting.recorder.input-mute-session")
    private let deviceResolver: @Sendable (String?) -> AudioDeviceID?
    private var onActivated: (@Sendable () -> Void)?
    private var onHardwareMuteChange: (@Sendable (Bool) -> Void)?
    private var onPacket: (@Sendable (OwnedAudioPacket) -> Void)?
    private var onDeviceDisconnected: (@Sendable () -> Void)?

    private var requestedUID: String?
    private var isActive = false
    private var audioUnit: AudioUnit?
    private var renderContext: RenderContext?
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
            _ = self.activateLocked(microphoneUID: microphoneUID, restartIfSameDevice: false)
        }
    }

    @discardableResult
    func startCapture(
        microphoneUID: String?,
        onPacket: @escaping @Sendable (OwnedAudioPacket) -> Void,
        onDeviceDisconnected: (@Sendable () -> Void)? = nil
    ) -> Bool {
        queue.sync {
            self.onPacket = onPacket
            self.onDeviceDisconnected = onDeviceDisconnected
            return self.activateLocked(microphoneUID: microphoneUID, restartIfSameDevice: true)
        }
    }

    @discardableResult
    func switchCapture(microphoneUID: String?) -> Bool {
        queue.sync {
            guard self.isActive else { return false }
            return self.activateLocked(microphoneUID: microphoneUID, restartIfSameDevice: false)
        }
    }

    func deactivate() {
        queue.sync {
            self.isActive = false
            self.requestedUID = nil
            self.onPacket = nil
            self.onDeviceDisconnected = nil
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

    private func activateLocked(microphoneUID: String?, restartIfSameDevice: Bool) -> Bool {
        requestedUID = microphoneUID
        isActive = true
        let resolvedID = deviceResolver(microphoneUID)
        if !restartIfSameDevice, let resolvedID, audioUnit != nil, activeDeviceID == resolvedID {
            onActivated?()
            return true
        }
        tearDownLocked()
        guard let resolvedID else { return false }
        if startUnitLocked(deviceID: resolvedID) {
            installListenersLocked(deviceID: resolvedID)
            onActivated?()
            return true
        }
        return false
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
        guard AudioUnitGetProperty(
            unit,
            kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Input,
            1,
            &deviceFormat,
            &formatSize
        ) == noErr,
        deviceFormat.mSampleRate.isFinite,
        deviceFormat.mSampleRate > 0,
        deviceFormat.mChannelsPerFrame > 0 else {
            return fail()
        }

        let channelCount = Int(min(max(deviceFormat.mChannelsPerFrame, 1), 2))
        var clientFormat = AudioStreamBasicDescription(
            mSampleRate: deviceFormat.mSampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: UInt32(MemoryLayout<Float>.size),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(MemoryLayout<Float>.size),
            mChannelsPerFrame: UInt32(channelCount),
            mBitsPerChannel: 32,
            mReserved: 0
        )
        guard AudioUnitSetProperty(
            unit,
            kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Output,
            1,
            &clientFormat,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        ) == noErr else {
            return fail()
        }

        var maxFrames = UInt32(Self.maximumRenderFrames)
        _ = AudioUnitSetProperty(
            unit,
            kAudioUnitProperty_MaximumFramesPerSlice,
            kAudioUnitScope_Global,
            0,
            &maxFrames,
            UInt32(MemoryLayout<UInt32>.size)
        )

        let context = RenderContext(
            unit: unit,
            sampleRate: deviceFormat.mSampleRate,
            channelCount: channelCount,
            onPacket: onPacket
        )

        var callback = AURenderCallbackStruct(
            inputProc: Self.renderInputCallback,
            inputProcRefCon: Unmanaged.passUnretained(context).toOpaque()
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

        renderContext = context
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
            let disconnected = onDeviceDisconnected
            tearDownLocked()
            disconnected?()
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
        renderContext = nil
        activeDeviceID = nil
    }

    private static let renderInputCallback: AURenderCallback = {
        refCon,
        ioActionFlags,
        inTimeStamp,
        _,
        inNumberFrames,
        _ in
        let context = Unmanaged<RenderContext>.fromOpaque(refCon).takeUnretainedValue()
        guard let onPacket = context.onPacket else {
            return noErr
        }
        let frameCount = Int(inNumberFrames)
        guard frameCount > 0, frameCount <= InProcessInputMuteSession.maximumRenderFrames else {
            return noErr
        }
        let byteCount = UInt32(frameCount * MemoryLayout<Float>.size)
        let buffers = UnsafeMutableAudioBufferListPointer(context.audioBufferList)
        var status: OSStatus = noErr

        func renderChannel(_ index: Int) {
            if index == context.channelCount {
                status = AudioUnitRender(
                    context.unit,
                    ioActionFlags,
                    inTimeStamp,
                    1,
                    inNumberFrames,
                    context.audioBufferList
                )
                return
            }
            context.channelBuffers[index].withUnsafeMutableBytes { raw in
                buffers[index] = AudioBuffer(
                    mNumberChannels: 1,
                    mDataByteSize: byteCount,
                    mData: raw.baseAddress
                )
                renderChannel(index + 1)
            }
        }
        renderChannel(0)
        guard status == noErr else { return status }

        let presentationTime: CMTime
        if inTimeStamp.pointee.mFlags.contains(.hostTimeValid), inTimeStamp.pointee.mHostTime != 0 {
            presentationTime = CMClockMakeHostTimeFromSystemUnits(inTimeStamp.pointee.mHostTime)
        } else {
            presentationTime = CMClockGetTime(CMClockGetHostTimeClock())
        }
        guard presentationTime.isValid, presentationTime.isNumeric else {
            return noErr
        }

        var channels: [[Float]] = []
        channels.reserveCapacity(context.channelCount)
        for index in 0..<context.channelCount {
            var slice = Array(context.channelBuffers[index][0..<frameCount])
            for i in 0..<frameCount where !slice[i].isFinite {
                slice[i] = 0
            }
            channels.append(slice)
        }

        let packet = OwnedAudioPacket(
            pcm: OwnedPCMBuffer(sampleRate: context.sampleRate, channels: channels),
            presentationTime: presentationTime
        )
        onPacket(packet)
        return noErr
    }
}
