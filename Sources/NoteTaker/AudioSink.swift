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
        }
    }

    private func encode(_ buffer: AVAudioPCMBuffer) {
        guard !failed else { return }
        if file == nil {
            let format = buffer.format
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
            if file == nil {
                failed = true
                return
            }
        }
        try? file?.write(from: buffer)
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
