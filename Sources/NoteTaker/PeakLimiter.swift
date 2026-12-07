import AVFoundation

/// Keeps a captured track from clipping without stepping its level at buffer
/// boundaries.
///
/// The gain it applies is carried from one buffer to the next: it ducks at once
/// to whatever the current buffer needs, then climbs back toward unity
/// gradually, and each buffer ramps from the previous gain to this one. A loud
/// passage therefore settles back to full level over a few hundred milliseconds
/// instead of snapping between buffers, and any sample that still would not fit
/// under the ceiling is scaled to it, so nothing leaves above full scale.
///
/// Applies to a buffer the caller owns and may share afterwards. Not thread-safe:
/// call it from the one callback that delivers that track's buffers, in order.
final class PeakLimiter {
    /// Output magnitude never exceeds this.
    private let ceiling: Float
    /// Share of the remaining distance to unity regained per buffer (~85 ms
    /// each), so recovery takes a few buffers rather than one.
    private static let recoveryPerBuffer: Float = 0.2
    /// The gain the previous buffer ended on, which the next one starts from.
    private var gain: Float = 1

    init(ceiling: Float = 0.98) {
        self.ceiling = ceiling
    }

    func apply(to buffer: AVAudioPCMBuffer) {
        guard let channels = buffer.floatChannelData, buffer.frameLength > 0 else { return }
        let channelCount = Int(buffer.format.channelCount)
        let frameCount = Int(buffer.frameLength)

        var peak: Float = 0
        for channel in 0..<channelCount {
            let samples = channels[channel]
            for frame in 0..<frameCount {
                peak = max(peak, abs(samples[frame]))
            }
        }
        let required = peak > ceiling ? ceiling / peak : 1
        let start = gain
        // Duck immediately to what this buffer needs, so it cannot clip; come
        // back up gradually, so a loud passage does not pump. Capping the
        // recovery at `required` keeps the gain from creeping up while the same
        // loud level continues, which would make it alternate between buffers.
        let release = start + (1 - start) * Self.recoveryPerBuffer
        let end = min(required, release)
        gain = end
        guard start < 1 || end < 1 else { return }

        let step = frameCount > 1 ? (end - start) / Float(frameCount - 1) : 0
        for channel in 0..<channelCount {
            let samples = channels[channel]
            var current = start
            for frame in 0..<frameCount {
                let sample = samples[frame]
                let magnitude = abs(sample)
                if magnitude > ceiling {
                    // The ramp alone may not be low enough yet at the start of a
                    // loud buffer; scale this sample to exactly the ceiling.
                    samples[frame] = sample * min(current, ceiling / magnitude)
                } else {
                    samples[frame] = sample * current
                }
                current += step
            }
        }
    }
}
