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

    init(url: URL) {
        self.url = url
    }

    /// Called from the capture audio thread — copies and returns immediately.
    func write(_ buffer: AVAudioPCMBuffer) {
        guard let copy = buffer.deepCopy() else { return }
        queue.async { [weak self] in
            self?.encode(copy)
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
}
