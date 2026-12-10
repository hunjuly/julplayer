// Build like PictureInPicturePlaybackTests.swift, substituting this file.
// Pass the path to ffmpeg to generate the test movies.
import AppKit

@main @MainActor
enum StreamLanguageTests {
    static func makeMovie(_ url: URL, audio: [String], subtitles: [String], srt: URL, ffmpeg: URL) throws {
        let process = Process()
        process.executableURL = ffmpeg
        var args = ["-loglevel", "error", "-f", "lavfi", "-i", "color=s=64x48:r=2:d=15",
                    "-f", "lavfi", "-i", "anullsrc=r=8000:cl=mono:d=15", "-i", srt.path, "-map", "0:v"]
        for (type, input, languages) in [("a", "1:a", audio), ("s", "2:s", subtitles)] {
            for (index, language) in languages.enumerated() {
                args += ["-map", input, "-metadata:s:\(type):\(index)", "language=" + language]
            }
        }
        process.arguments = args + ["-c:v", "mpeg4", "-c:a", "pcm_s16le", "-c:s", "srt", url.path]
        try process.run()
        process.waitUntilExit()
        precondition(process.terminationStatus == 0)
    }

    static func wait(_ message: String, until ready: () -> Bool) {
        let deadline = Date().addingTimeInterval(5)
        while !ready() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.025)) }
        precondition(ready(), message)
    }

    static func main() throws {
        _ = NSApplication.shared
        let ffmpeg = URL(fileURLWithPath: CommandLine.arguments[1])
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = folder.appendingPathComponent("01.mkv"), next = folder.appendingPathComponent("02.mkv")
        let missing = folder.appendingPathComponent("03.mkv"), korean = folder.appendingPathComponent("02.ko.srt")
        try "1\n00:00:00,000 --> 00:00:14,000\nTest\n".write(to: korean, atomically: true, encoding: .utf8)
        try FileManager.default.copyItem(at: korean, to: folder.appendingPathComponent("02.en.srt"))
        try makeMovie(first, audio: ["eng", "jpn", "und"], subtitles: ["eng", "kor"], srt: korean, ffmpeg: ffmpeg)
        try makeMovie(next, audio: ["jpn", "eng"], subtitles: ["kor", "eng"], srt: korean, ffmpeg: ffmpeg)
        try makeMovie(missing, audio: ["eng"], subtitles: ["deu"], srt: korean, ffmpeg: ffmpeg)

        let domain = "local.julplayer.tests.streams." + folder.lastPathComponent
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        var session = PlayerSession(defaults: defaults)
        session.start(opening: [first])
        defer { session.finish() }
        func selected(_ kind: StreamKind) -> MediaStream? { session.streams.first { $0.kind == kind && $0.selected } }
        wait("First episode") { session.loaded && session.streams.count == 5 && session.clips.count == 3 }
        session.selectStream(.audio, id: 2)
        session.selectStream(.subtitle, id: 2)
        _ = session.stepFile(1)
        func restored() -> Bool {
            session.loaded && selected(.audio)?.id == 1 && selected(.audio)?.language?.minimalIdentifier == "ja"
                && selected(.subtitle)?.externalURL?.lastPathComponent == korean.lastPathComponent
        }
        wait("Reordered audio and matching external subtitle", until: restored)
        session.selectStream(.subtitle, id: 1)
        precondition(selected(.subtitle)?.id == 1)
        _ = session.stepFile(1)
        wait("Fallback tracks") { session.loaded && selected(.audio)?.language?.minimalIdentifier == "en"
            && selected(.subtitle)?.language?.minimalIdentifier == "de" }

        session.finish()
        session = PlayerSession(defaults: UserDefaults(suiteName: domain)!)
        session.start(opening: [next])
        wait("Restoring both languages after a fallback and relaunch", until: restored)
        session.openMedia([first])
        wait("Returning to first episode") { session.loaded && selected(.audio)?.id == 2 }
        session.selectStream(.audio, id: 3)
        precondition(selected(.audio)?.id == 3)
        session.selectStream(.subtitle, id: -1)
        session.openMedia([next])
        wait("An untagged choice and disabled subtitles") { session.loaded && session.streams.count == 6
            && selected(.audio)?.id == 1 && selected(.subtitle) == nil }
        session.toggleCaptions()
        precondition(restored())
        print("Audio and subtitle language preferences passed.")
    }
}
