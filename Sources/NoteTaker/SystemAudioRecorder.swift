import AVFoundation
import CoreAudio

/// Captures everything the Mac plays (browser meeting audio included) using a
/// Core Audio process tap (macOS 14.2+). Requires the "System Audio Recording"
/// permission — audio only, no screen recording.
///
/// A tap is tied to whichever output device is current when it is created, so
/// changing outputs mid-meeting — plugging in headphones, AirPods connecting —
/// used to leave the capture dead for the rest of the recording. The recorder
/// listens for that change and rebuilds the tap, so "Others" keeps being
/// transcribed on the other side of the switch.
final class SystemAudioRecorder {
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var deviceListener: AudioObjectPropertyListenerBlock?
    private(set) var format: AVAudioFormat?
    /// Receives each captured buffer together with a closure that returns it
    /// for reuse once the consumer has finished reading it.
    private var onBuffer: ((AVAudioPCMBuffer, @escaping (AVAudioPCMBuffer) -> Void) -> Void)?
    private(set) var isRunning = false
    private var rebuildAttempts = 0

    /// Buffers the IO proc filled on earlier cycles, ready to be filled again.
    private var idleBuffers: [AVAudioPCMBuffer] = []
    private let bufferLock = NSLock()
    private static let idleBufferLimit = 8

    func start(onBuffer: @escaping (AVAudioPCMBuffer, @escaping (AVAudioPCMBuffer) -> Void) -> Void) throws {
        self.onBuffer = onBuffer
        try buildPipeline()
        isRunning = true
        observeDefaultOutputDevice()
    }

    // MARK: - Pipeline

    /// Builds the tap, a private aggregate device around it, and the IO proc
    /// that copies buffers out. Runs at start and again after a device change.
    private func buildPipeline() throws {
        // 1. Tap on all system audio except our own process.
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        description.name = "NoteTaker System Audio Tap"
        description.isPrivate = true
        description.muteBehavior = .unmuted

        var newTapID = AudioObjectID(kAudioObjectUnknown)
        var status = AudioHardwareCreateProcessTap(description, &newTapID)
        guard status == noErr, newTapID != kAudioObjectUnknown else {
            throw NoteTakerError.coreAudio("create tap", status)
        }
        tapID = newTapID

        // 2. Read the tap's stream format.
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        status = AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &asbd)
        guard status == noErr, let tapFormat = AVAudioFormat(streamDescription: &asbd) else {
            tearDownPipeline()
            throw NoteTakerError.coreAudio("read tap format", status)
        }
        format = tapFormat

        // 3. Private aggregate device that contains just the tap.
        let aggregateDescription: [String: Any] = [
            kAudioAggregateDeviceNameKey: "NoteTaker Tap Device",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: description.uuid.uuidString,
                    kAudioSubTapDriftCompensationKey: true,
                ]
            ],
        ]
        var newAggregateID = AudioObjectID(kAudioObjectUnknown)
        status = AudioHardwareCreateAggregateDevice(aggregateDescription as CFDictionary, &newAggregateID)
        guard status == noErr, newAggregateID != kAudioObjectUnknown else {
            tearDownPipeline()
            throw NoteTakerError.coreAudio("create aggregate device", status)
        }
        aggregateID = newAggregateID

        // 4. IO proc copies each buffer off the realtime thread's buffer list.
        status = AudioDeviceCreateIOProcIDWithBlock(&ioProcID, aggregateID, nil) { [weak self] _, inInputData, _, _, _ in
            self?.deliver(bufferList: inInputData)
        }
        guard status == noErr, ioProcID != nil else {
            tearDownPipeline()
            throw NoteTakerError.coreAudio("create IO proc", status)
        }

        status = AudioDeviceStart(aggregateID, ioProcID)
        guard status == noErr else {
            tearDownPipeline()
            throw NoteTakerError.coreAudio("start device", status)
        }
    }

    private func tearDownPipeline() {
        if aggregateID != kAudioObjectUnknown, let procID = ioProcID {
            AudioDeviceStop(aggregateID, procID)
            AudioDeviceDestroyIOProcID(aggregateID, procID)
        }
        ioProcID = nil
        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
        format = nil
        bufferLock.lock()
        idleBuffers.removeAll()
        bufferLock.unlock()
    }

    // MARK: - Output device changes

    private func observeDefaultOutputDevice() {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.defaultOutputDeviceChanged()
        }
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &address, DispatchQueue.main, block)
        deviceListener = status == noErr ? block : nil
    }

    private func removeDeviceListener() {
        guard let listener = deviceListener else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &address, DispatchQueue.main, listener)
        deviceListener = nil
    }

    private func defaultOutputDeviceChanged() {
        guard isRunning else { return }
        rebuildPipeline()
    }

    /// Rebuilds around the new output device. The HAL can still be settling when
    /// the notification lands, so a failure is retried shortly after rather than
    /// ending capture for the rest of the meeting.
    private func rebuildPipeline() {
        tearDownPipeline()
        do {
            try buildPipeline()
            rebuildAttempts = 0
        } catch {
            guard isRunning, rebuildAttempts < 8 else { return }
            rebuildAttempts += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                // Another device change may have already rebuilt the pipeline.
                guard let self, self.isRunning, self.tapID == kAudioObjectUnknown else { return }
                self.rebuildPipeline()
            }
        }
    }

    // MARK: - Buffer delivery

    /// Takes a buffer to fill: one from an earlier cycle when its size still
    /// fits, otherwise a new one. Recycling keeps the realtime callback from
    /// allocating roughly once per 10 ms of audio for the whole meeting.
    private func checkout(frameCapacity: AVAudioFrameCount) -> AVAudioPCMBuffer? {
        bufferLock.lock()
        if let index = idleBuffers.lastIndex(where: { $0.frameCapacity >= frameCapacity }) {
            let buffer = idleBuffers.remove(at: index)
            bufferLock.unlock()
            return buffer
        }
        bufferLock.unlock()
        guard let format else { return nil }
        return AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCapacity)
    }

    private func checkIn(_ buffer: AVAudioPCMBuffer) {
        // A device change can replace the format while a buffer is out; such a
        // buffer can never match the new tap, so it is simply dropped.
        guard buffer.format == format else { return }
        bufferLock.lock()
        if idleBuffers.count < Self.idleBufferLimit { idleBuffers.append(buffer) }
        bufferLock.unlock()
    }

    private func deliver(bufferList: UnsafePointer<AudioBufferList>) {
        guard let format, let onBuffer else { return }
        let mutableList = UnsafeMutablePointer(mutating: bufferList)
        guard let source = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: mutableList, deallocator: nil),
              source.frameLength > 0,
              let copy = checkout(frameCapacity: source.frameLength)
        else { return }
        copy.frameLength = source.frameLength
        // Copy the raw audio buffer list byte-for-byte. This is correct for both
        // interleaved (one buffer holding L/R samples alternately — what taps
        // usually produce) and non-interleaved (one buffer per channel) layouts;
        // a per-channel pointer copy is not.
        let sourceBuffers = UnsafeMutableAudioBufferListPointer(mutableList)
        let destinationBuffers = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        guard sourceBuffers.count == destinationBuffers.count else { return }
        for index in 0..<sourceBuffers.count {
            guard let src = sourceBuffers[index].mData, let dst = destinationBuffers[index].mData else { return }
            let bytes = min(sourceBuffers[index].mDataByteSize, destinationBuffers[index].mDataByteSize)
            memcpy(dst, src, Int(bytes))
            destinationBuffers[index].mDataByteSize = bytes
        }
        onBuffer(copy) { [weak self] buffer in
            self?.checkIn(buffer)
        }
    }

    func stop() {
        guard isRunning || tapID != kAudioObjectUnknown else { return }
        isRunning = false
        removeDeviceListener()
        tearDownPipeline()
        onBuffer = nil
    }
}
