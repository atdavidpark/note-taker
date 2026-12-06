import Foundation

/// Saves meetings as Markdown files in ~/Documents/Meeting Notes.
struct MeetingStore {
    /// `DateFormatter` is expensive to build and the stamp is requested on every
    /// autosave, so keep one. All callers are main-actor; the POSIX locale keeps
    /// the 24-hour pattern from being rewritten by the user's clock settings.
    private static let stampFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH.mm"
        df.locale = Locale(identifier: "en_US_POSIX")
        return df
    }()

    var directory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents")
        return docs.appendingPathComponent("Meeting Notes", isDirectory: true)
    }

    /// `yyyy-MM-dd HH.mm Title` — shared by the transcript file and its
    /// companion audio files so the two always stay paired.
    func baseName(date: Date, title: String) -> String {
        "\(Self.stampFormatter.string(from: date)) \(title)"
    }

    /// Deterministic file location for a meeting — shared by autosave (during
    /// recording) and the final save so both write the same file.
    func fileURL(date: Date, title: String) -> URL {
        directory.appendingPathComponent("\(baseName(date: date, title: title)).md")
    }

    @discardableResult
    func save(_ meeting: Meeting) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = fileURL(date: meeting.date, title: meeting.title)
        try meeting.markdown.data(using: .utf8)!.write(to: url, options: .atomic)
        return url
    }

    /// Moves a transcript and its companion audio files to the Trash.
    /// Checks both .m4a (current) and .wav (earlier recordings).
    func trash(_ url: URL) {
        let base = url.deletingPathExtension().path
        let related = [url] + [" mic.m4a", " system.m4a", " mic.wav", " system.wav"]
            .map { URL(fileURLWithPath: base + $0) }
        for item in related where FileManager.default.fileExists(atPath: item.path) {
            try? FileManager.default.trashItem(at: item, resultingItemURL: nil)
        }
    }

    func allMeetings() -> [URL] {
        recentMeetings(limit: Int.max)
    }

    func recentMeetings(limit: Int = 8) -> [URL] {
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: .skipsHiddenFiles
        )) ?? []
        // Read each modification date once, then sort by the value — the
        // comparator used to re-fetch both files' dates on every comparison.
        return urls
            .filter { $0.pathExtension == "md" }
            .map { url in
                (url, (try? url.resourceValues(forKeys: [.contentModificationDateKey])
                    .contentModificationDate) ?? .distantPast)
            }
            .sorted { $0.1 > $1.1 }
            .prefix(limit)
            .map(\.0)
    }
}
