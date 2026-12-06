import Foundation

enum SpeakerSource: String {
    case me = "Me"
    case others = "Others"

    var displayName: String {
        switch self {
        case .me: return L10n.t("Me", "나")
        case .others: return L10n.t("Others", "상대방")
        }
    }
}

struct TranscriptSegment: Identifiable {
    let id = UUID()
    let source: SpeakerSource
    var time: TimeInterval // seconds since recording start
    var text: String
}

/// A moment flagged live during the meeting (⌥⌘K), pinned at its timestamp.
struct KeyMoment: Identifiable {
    let id = UUID()
    let time: TimeInterval
    let note: String
}

struct Meeting {
    var title: String
    var date: Date
    var duration: TimeInterval
    var segments: [TranscriptSegment]
    var keyMoments: [KeyMoment]
    var summary: String?

    static func timestamp(_ t: TimeInterval) -> String {
        let total = max(0, Int(t))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0
            ? String(format: "%d:%02d:%02d", h, m, s)
            : String(format: "%02d:%02d", m, s)
    }

    static func durationText(_ t: TimeInterval) -> String {
        let total = max(0, Int(t))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        if h > 0 { return "\(h)h \(m)m" }
        if m > 0 { return "\(m)m \(s)s" }
        return "\(s)s"
    }

    /// Reused across writes: `markdown` is rebuilt on every autosave, and a fresh
    /// `DateFormatter` each time is needlessly expensive. Main-actor callers only.
    private static let headerFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm"
        df.locale = Locale(identifier: "en_US_POSIX")
        return df
    }()

    var markdown: String {
        var lines: [String] = []
        lines.reserveCapacity(segments.count * 3 + keyMoments.count * 2 + 16)
        lines.append("# \(title)")
        lines.append("")
        lines.append("*\(L10n.t("Recorded", "녹음")) \(Self.headerFormatter.string(from: date)) · \(Meeting.durationText(duration))*")
        lines.append("")
        // Sorted once and reused by both the key-moments list and the body.
        let moments = keyMoments.sorted { $0.time < $1.time }
        if !moments.isEmpty {
            lines.append("## \(L10n.t("Key Moments", "주요 순간"))")
            lines.append("")
            for moment in moments {
                lines.append("- ⭐ \(Meeting.timestamp(moment.time)) · \(moment.note)")
            }
            lines.append("")
        }
        if let summary, !summary.isEmpty {
            lines.append(summary)
            lines.append("")
            lines.append("---")
            lines.append("")
        }
        lines.append("## \(L10n.t("Transcript", "녹취록"))")
        lines.append("")
        if segments.isEmpty && keyMoments.isEmpty {
            lines.append(L10n.t("_No speech was detected._", "_감지된 음성이 없습니다._"))
        }
        // Interleave segments and key moments in time order. Segments arrive
        // already sorted (`AppState.integrate` inserts in place) and `moments`
        // is sorted above, so merge the two lists rather than concatenating and
        // re-sorting everything on each write.
        var segmentIndex = 0
        var momentIndex = 0
        while segmentIndex < segments.count || momentIndex < moments.count {
            let takeSegment = momentIndex >= moments.count
                || (segmentIndex < segments.count && segments[segmentIndex].time <= moments[momentIndex].time)
            if takeSegment {
                let segment = segments[segmentIndex]
                lines.append("**\(segment.source.displayName)** (\(Meeting.timestamp(segment.time)))")
                lines.append(segment.text)
                lines.append("")
                segmentIndex += 1
            } else {
                let moment = moments[momentIndex]
                lines.append("> ⭐ \(Meeting.timestamp(moment.time)) · \(moment.note)")
                lines.append("")
                momentIndex += 1
            }
        }
        return lines.joined(separator: "\n")
    }
}
