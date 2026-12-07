import AVFoundation
import Foundation

/// Thread-safe pause flag shared with the realtime audio callbacks.
final class CaptureGate {
    private let lock = NSLock()
    private var paused = false

    var isPaused: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return paused
        }
        set {
            lock.lock()
            paused = newValue
            lock.unlock()
        }
    }
}

/// Writes captured PCM buffers to an AAC (.m4a) file — roughly 25× smaller
/// than raw WAV at speech-transparent quality. Created on the main thread.
///
/// Encoding runs on a private serial queue, not on the audio thread that
/// delivers the buffers: AAC encoding takes long enough to cause capture
/// dropouts, and the callback's buffer is only valid until it returns, so each
/// buffer is copied before being queued. Buffers are encoded in arrival order;
/// the file opens lazily with the first one and closes in `close()`.
final class AudioSink {
    private let url: URL
    private let queue = DispatchQueue(label: "NoteTaker.AudioSink.encode", qos: .userInitiated)
    // Only touched on `queue`.
    private var file: AVAudioFile?
    private var converter: AVAudioConverter?
    private var failed = false
    private var capturedSeconds: TimeInterval = 0

    /// What this track has captured so far. Used to tell a real 00:00 line from
    /// a hypothesis the recogniser made over leading silence.
    struct CaptureActivity {
        /// Whether any buffer reached the file at all — false when the track never
        /// started, e.g. a tap that was never granted audio.
        var receivedAudio = false
        /// Seconds into the capture at which the first audible sample arrived,
        /// `nil` while the track has carried nothing above the noise floor.
        var firstSignal: TimeInterval?
    }

    private let activityLock = NSLock()
    private var captured = CaptureActivity()

    /// Snapshot that is safe to read on another thread while capture runs.
    var captureActivity: CaptureActivity {
        activityLock.lock()
        defer { activityLock.unlock() }
        return captured
    }

    init(url: URL) {
        self.url = url
    }

    /// Called from the capture audio thread with a buffer the caller allocated
    /// and will not touch again, so it is encoded without a second copy. The
    /// buffer goes back to `recycle` once its audio is in the file, which lets
    /// the capture side reuse its buffers instead of allocating per callback.
    func writeOwned(_ buffer: AVAudioPCMBuffer, recycle: @escaping (AVAudioPCMBuffer) -> Void) {
        queue.async { [weak self] in
            self?.encode(buffer)
            recycle(buffer)
        }
    }

    /// Called from the capture audio thread with a private copy the caller made
    /// for this purpose and will not mutate. A tap's own buffer only lives until
    /// its callback returns, so the copy is made at the call site and shared by
    /// everything that outlives the callback: the sink, and any analyser that
    /// consumes the same bytes. There is therefore no single owner to recycle it
    /// to — the last holder releases it.
    func writeShared(_ buffer: AVAudioPCMBuffer) {
        queue.async { [weak self] in
            self?.encode(buffer)
        }
    }

    /// Waits for queued buffers to finish encoding, then closes the file so its
    /// trailer is written. Called once capture has stopped.
    func close() {
        queue.sync {
            file = nil
            converter = nil
        }
    }

    private func encode(_ buffer: AVAudioPCMBuffer) {
        // Written only while the activity is still settling, so the lock is taken
        // at most twice per file; readers on the main thread see a full snapshot.
        let bufferPeak = captured.firstSignal == nil ? peak(of: buffer) : 0
        if !captured.receivedAudio || (captured.firstSignal == nil && bufferPeak > 0.004) {
            activityLock.lock()
            captured.receivedAudio = true
            if captured.firstSignal == nil, bufferPeak > 0.004 { captured.firstSignal = capturedSeconds }
            activityLock.unlock()
        }
        let rate = buffer.format.sampleRate
        if rate > 0 { capturedSeconds += Double(buffer.frameLength) / rate }
        guard !failed else { return }
        if file == nil { open(with: buffer.format) }
        guard let file else { return }
        if buffer.format == file.processingFormat {
            try? file.write(from: buffer)
            return
        }
        // The output device changed mid-recording and the tap delivers a
        // different format now. Convert into the file's established format so
        // the recording keeps growing instead of stopping silently at the switch.
        guard let converted = converted(buffer, to: file.processingFormat) else { return }
        try? file.write(from: converted)
    }

    private func open(with format: AVAudioFormat) {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: format.sampleRate,
            AVNumberOfChannelsKey: Int(format.channelCount),
            AVEncoderBitRateKey: 96_000,
        ]
        // Match the file's processing format to the incoming buffers so
        // write(from:) accepts them directly; AVAudioFile encodes to AAC.
        file = try? AVAudioFile(
            forWriting: url,
            settings: settings,
            commonFormat: format.commonFormat,
            interleaved: format.isInterleaved)
        if file == nil { failed = true }
    }

    /// Highest absolute sample in the buffer (-1…1), used only to spot the first
    /// moment the track was not silent. Compares every fourth frame: the result
    /// only has to cross a threshold, so scanning all of them is wasted work on
    /// every silent buffer of a long recording.
    private func peak(of buffer: AVAudioPCMBuffer) -> Float {
        guard let channels = buffer.floatChannelData else { return 0 }
        var peak: Float = 0
        let step = 4
        for channel in 0..<Int(buffer.format.channelCount) {
            let samples = channels[channel]
            var frame = 0
            while frame < Int(buffer.frameLength) {
                peak = max(peak, abs(samples[frame]))
                frame += step
            }
        }
        return peak
    }

    private func converted(_ buffer: AVAudioPCMBuffer, to destination: AVAudioFormat) -> AVAudioPCMBuffer? {
        if converter?.inputFormat != buffer.format || converter?.outputFormat != destination {
            converter = AVAudioConverter(from: buffer.format, to: destination)
        }
        guard let converter else { return nil }
        let ratio = destination.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: destination, frameCapacity: max(capacity, 1)) else { return nil }
        var consumed = false
        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError) { _, inputStatus in
            if consumed {
                inputStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            inputStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, output.frameLength > 0 else { return nil }
        return output
    }
}

extension AVAudioPCMBuffer {
    /// Deep copy that stays valid past the audio callback that produced it.
    func deepCopy() -> AVAudioPCMBuffer? {
        guard frameLength > 0,
              let copy = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameLength)
        else { return nil }
        copy.frameLength = frameLength
        let source = UnsafeMutableAudioBufferListPointer(mutableAudioBufferList)
        let destination = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        guard source.count == destination.count else { return nil }
        for index in 0..<source.count {
            guard let src = source[index].mData, let dst = destination[index].mData else { return nil }
            let bytes = min(source[index].mDataByteSize, destination[index].mDataByteSize)
            memcpy(dst, src, Int(bytes))
            destination[index].mDataByteSize = bytes
        }
        return copy
    }

    /// Scales the whole buffer down when its peak exceeds `ceiling`, so a track
    /// cannot clip when loud speaker output overdrives its microphone. Buffers
    /// already under the ceiling are left untouched, so nothing is scaled in
    /// normal use. The gain is chosen per buffer rather than per sample: steady
    /// loudness gives a constant gain, and the cost is one scan plus, only when
    /// limiting is needed, one pass of multiplications.
    func limitPeak(to ceiling: Float = 0.98) {
        guard let channels = floatChannelData, frameLength > 0 else { return }
        let channelCount = Int(format.channelCount)
        let frameCount = Int(frameLength)
        var peak: Float = 0
        for channel in 0..<channelCount {
            let samples = channels[channel]
            for frame in 0..<frameCount {
                peak = max(peak, abs(samples[frame]))
            }
        }
        guard peak > ceiling else { return }
        let gain = ceiling / peak
        for channel in 0..<channelCount {
            let samples = channels[channel]
            for frame in 0..<frameCount {
                samples[frame] *= gain
            }
        }
    }
}
