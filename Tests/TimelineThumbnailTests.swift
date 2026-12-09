// After ./build.sh, in zsh:
// t=$(mktemp -d); xcrun swiftc -parse-as-library Sources/TimelineThumbnails.swift Tests/TimelineThumbnailTests.swift -o "$t/check"
// "$t/check" "$PWD/JulPlayer.app/Contents/Helpers/JulPlayerThumbnail"
import AppKit

@main @MainActor
enum TimelineThumbnailTests {
    // A seekable, uncompressed YUV movie with three easily distinguishable scenes.
    static func movie(_ file: URL, scenes: [(UInt8, UInt8, UInt8)]) throws {
        var data = Data("YUV4MPEG2 W64 H36 F4:1 Ip A1:1 C420jpeg\n".utf8)
        for (y, u, v) in scenes {
            for _ in 0..<20 {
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
        return rgb.indices.max(by: { rgb[$0] < rgb[$1] })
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

    static func main() throws {
        let schedule = TimelineThumbnails.fractions
        precondition(schedule.count == 40 && Set(schedule).count == 40)
        precondition(Array(schedule.prefix(10)) == (0..<10).map { Double($0) / 10 })
        precondition(Array(schedule[10..<20]) == (0..<10).map { Double(2 * $0 + 1) / 20 })
        precondition(Array(schedule.suffix(20)) == (0..<20).map { Double(2 * $0 + 1) / 40 })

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
        let thumbnails = TimelineThumbnails(executable: executable)
        defer { thumbnails.open(nil) }

        func pump(busy: Bool = false) {
            thumbnails.tick(duration: 15, busy: busy)
            RunLoop.main.run(until: Date().addingTimeInterval(0.025))
        }
        func expectColor(_ expected: Int, at time: Double) {
            thumbnails.hover(at: time)
            let end = Date().addingTimeInterval(6)
            while color(thumbnails.hoverImage) != expected, Date() < end { pump() }
            precondition(color(thumbnails.hoverImage) == expected, "Wrong frame at \(time)")
            precondition(thumbnails.hoverImage!.width <= 320 && thumbnails.hoverImage!.height <= 180)
        }

        thumbnails.open(first)
        expectColor(0, at: 1)
        expectColor(1, at: 6)
        expectColor(2, at: 12)
        thumbnails.hover(at: nil)
        precondition(thumbnails.hoverImage == nil)
        thumbnails.hover(at: 8)
        thumbnails.open(second)
        precondition(thumbnails.hoverImage == nil)
        thumbnails.hover(at: 1)
        let hold = Date().addingTimeInterval(1.4)
        while Date() < hold { pump(busy: true) }
        precondition(thumbnails.hoverImage == nil)
        expectColor(2, at: 1)
        thumbnails.open(nil)
        thumbnails.hover(at: 1)
        pump()
        precondition(thumbnails.hoverImage == nil)
        print("Progressive sampling, hover frames, unseekable input, playback priority and file switching passed.")
    }
}
