import AVFoundation

/// Holds audio captured before its transcription engine is ready and hands it
/// over in order once it is.
///
/// Recording starts before the on-device speech model has finished preparing,
/// so without this anything said during that window would never reach the
/// transcriber. Buffers captured in the meantime are queued here and fed to the
/// engine when it attaches.
///
/// Microphone buffers are private copies made by the capture callback, so they
/// can be queued as they are. System tap buffers are lent to the callback and
/// taken back for reuse as soon as it returns, so a queued one is copied first.
final class AudioFeed {
    /// Whether the capture side reuses the buffer as soon as the callback returns.
    private let isLent: Bool

    private let lock = NSLock()
    private var engine: TranscriptionEngine?
    /// Set once everything queued so far has been handed over; until then new
    /// buffers keep being queued so the engine sees them in capture order.
    private var ready = false
    private var queued: [AVAudioPCMBuffer] = []
    private var queuedFrames: AVAudioFramePosition = 0

    /// Queued audio is capped so a model that takes minutes to install cannot
    /// grow memory without bound. The file recording is unaffected; only the
    /// transcript would start after the cap.
    private let queuedFrameLimit: AVAudioFramePosition = 48_000 * 60

    init(lent: Bool) {
        self.isLent = lent
    }

    /// Called from the capture audio thread with a buffer that is only valid
    /// for the duration of the call.
    func send(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        if ready, let engine {
            lock.unlock()
            feed(buffer, to: engine, owned: !isLent)
            return
        }
        lock.unlock()

        // The engine is not ready yet, so the audio has to outlive the callback.
        let stored: AVAudioPCMBuffer?
        if isLent {
            stored = buffer.deepCopy()
        } else {
            stored = buffer
        }
        guard let stored else { return }

        lock.lock()
        if ready, let engine {
            // The engine attached while the copy was being made.
            lock.unlock()
            feed(stored, to: engine, owned: true)
            return
        }
        if queuedFrames + AVAudioFramePosition(stored.frameLength) <= queuedFrameLimit {
            queued.append(stored)
            queuedFrames += AVAudioFramePosition(stored.frameLength)
        }
        lock.unlock()
    }

    /// Hands over queued audio, oldest first, then routes new audio straight to
    /// the engine.
    func attach(_ engine: TranscriptionEngine) {
        lock.lock()
        self.engine = engine
        while !queued.isEmpty {
            let buffer = queued.removeFirst()
            queuedFrames -= AVAudioFramePosition(buffer.frameLength)
            lock.unlock()
            // Queued buffers are private copies, so the engine can take them.
            feed(buffer, to: engine, owned: true)
            lock.lock()
        }
        ready = true
        lock.unlock()
    }

    /// A lent buffer is still owned by the recorder, so the engine copies it
    /// when it has to keep a reference.
    private func feed(_ buffer: AVAudioPCMBuffer, to engine: TranscriptionEngine, owned: Bool) {
        if owned {
            engine.ingestOwned(buffer)
        } else {
            engine.ingest(buffer)
        }
    }
}
