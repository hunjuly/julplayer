// After ./build.sh, in zsh:
// t=$(mktemp -d); xcrun swiftc -parse-as-library Sources/TimelineThumbnails.swift Tests/TimelineThumbnailTests.swift -o "$t/check"
// "$t/check" "$PWD/JulPlayer.app/Contents/Helpers/JulPlayerThumbnail"
import AppKit

@main @MainActor
enum TimelineThumbnailTests {
    // Each minute starts with a distinctive frame. Off-minute seeks return a black frame.
    static func movie(_ file: URL, scenes: [(UInt8, UInt8, UInt8)]) throws {
        var data = Data("YUV4MPEG2 W64 H36 F1:1 Ip A1:1 C420jpeg\n".utf8)
        for scene in scenes {
            for second in 0..<60 {
                let (y, u, v): (UInt8, UInt8, UInt8) = second == 0 ? scene : (16, 128, 128)
                data.append(contentsOf: "FRAME\n".utf8)
                data.append(Data(repeating: y, count: 64 * 36))
                data.append(Data(repeating: u, count: 32 * 18))
                data.append(Data(repeating: v, count: 32 * 18))
            }
        }
        try data.write(to: file)
    }

    static func color(_ image: CGImage?) -> Int? {
        guard let image, let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else { return nil }
        let index = (image.height / 2) * image.bytesPerRow + (image.width / 2) * 4
        let rgb = [bytes[index + 2], bytes[index + 1], bytes[index]]
        guard let channel = rgb.indices.max(by: { rgb[$0] < rgb[$1] }), rgb[channel] > 160 else { return nil }
        return channel
    }

    static func checkUnseekableStream(_ executable: URL, source: URL) throws {
        let input = Pipe(), output = Pipe(), reader = Process()
        reader.executableURL = executable
        reader.arguments = ["fd://0"]
        reader.standardInput = input
        reader.standardOutput = output
        try reader.run()
        let movie = try Data(contentsOf: source)
        let firstFrame = movie.range(of: Data("FRAME\n".utf8))!.upperBound
        // One complete YUV frame fits in a pipe, and is playable without random access.
        try input.fileHandleForWriting.write(contentsOf: movie.prefix(firstFrame + 64 * 36 * 3 / 2))
        try input.fileHandleForWriting.close()
        let bytes = try output.fileHandleForReading.readToEnd()
        reader.waitUntilExit()
        precondition(reader.terminationStatus != 0 && (bytes?.isEmpty ?? true))
    }

    // Reply as a mounted drive, delay minute one, then fail to read minute two.
    static func slowReader(_ marker: URL) throws {
        while let line = readLine(), let time = Double(line) {
            if time >= 120 {
                try Data().write(to: marker)
                return
            }
            if time == 60 { Thread.sleep(forTimeInterval: 5) }
            var reply = withUnsafeBytes(of: time) { Data($0) }
            let dimensions: [UInt32] = [1, 1, 1]
            dimensions.withUnsafeBytes { reply.append(contentsOf: $0) }
            reply.append(contentsOf: [0, 0, 255, 0])
            try FileHandle.standardOutput.write(contentsOf: reply)
        }
    }

    static func checkSlowMount(in directory: URL) {
        let marker = directory.appendingPathComponent("reader.smb-test")
        let thumbnails = TimelineThumbnails(executable: URL(fileURLWithPath: CommandLine.arguments[0]))
        thumbnails.open(marker)
        defer { thumbnails.open(nil) }
        let deadline = Date().addingTimeInterval(16)
        while !FileManager.default.fileExists(atPath: marker.path), Date() < deadline {
            thumbnails.tick(duration: 180, busy: false)
            RunLoop.main.run(until: Date().addingTimeInterval(0.025))
        }
        precondition(FileManager.default.fileExists(atPath: marker.path), "The slow network read was cut short")
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        precondition(thumbnails.image(at: 0, duration: 180) != nil)
        precondition(thumbnails.image(at: 60, duration: 180) != nil, "A failed read cleared the cached minutes")
        precondition(thumbnails.image(at: 120, duration: 180) == nil)
    }

    static func main() throws {
        if CommandLine.arguments[1].hasSuffix(".smb-test") {
            try slowReader(URL(fileURLWithPath: CommandLine.arguments[1]))
            return
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = dir.appendingPathComponent("first.y4m"), second = dir.appendingPathComponent("second.y4m")
        let red: (UInt8, UInt8, UInt8) = (81, 90, 240), green: (UInt8, UInt8, UInt8) = (145, 54, 34)
        let blue: (UInt8, UInt8, UInt8) = (41, 240, 110)
        try movie(first, scenes: [red, green, blue])
        try movie(second, scenes: [blue, red, green])
        let executable = URL(fileURLWithPath: CommandLine.arguments[1])
        try checkUnseekableStream(executable, source: first)
        checkSlowMount(in: dir)
        let thumbnails = TimelineThumbnails(executable: executable)
        defer { thumbnails.open(nil) }

        func pump(busy: Bool = false) {
            thumbnails.tick(duration: 180, busy: busy)
            RunLoop.main.run(until: Date().addingTimeInterval(0.025))
        }
        func cached(_ time: Double) -> CGImage? { thumbnails.image(at: time, duration: 180) }
        func expectColor(_ expected: Int, at time: Double) {
            let end = Date().addingTimeInterval(6)
            while color(cached(time)) != expected, Date() < end { pump() }
            precondition(color(cached(time)) == expected, "Wrong frame at \(time)")
            precondition(cached(time)!.width <= 320 && cached(time)!.height <= 180)
        }

        thumbnails.open(first)
        expectColor(0, at: 47)
        let opening = cached(0)
        precondition(cached(59.9) === opening)
        precondition(cached(60) == nil, "A missing minute displayed the previous minute's image")
        expectColor(1, at: 97)
        precondition(cached(120) == nil)
        expectColor(2, at: 179.9)
        precondition(cached(180) === cached(120))
        precondition(cached(0) === opening)
        thumbnails.open(second)
        precondition(cached(1) == nil)
        let hold = Date().addingTimeInterval(1.4)
        while Date() < hold { pump(busy: true) }
        precondition(cached(1) == nil)
        expectColor(2, at: 1)
        thumbnails.open(nil)
        pump()
        precondition(cached(1) == nil)
        print("Minute samples, slow network reads, cached frames, unseekable input, playback priority and file switching passed.")
    }
}
