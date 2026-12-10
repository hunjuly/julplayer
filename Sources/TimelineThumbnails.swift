import AppKit
import SwiftUI

private struct TimelineFrame {
    let time: Double
    let image: CGImage
    let remote: Bool
}

// Only the helper opens the movie. Pipe reads and image creation stay off the player thread.
private final class ThumbnailDecoder {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let queue = DispatchQueue(label: "JulPlayer.thumbnail.read", qos: .background)

    init(url: URL, executable: URL) throws {
        process.executableURL = executable
        process.arguments = [url.path]
        process.qualityOfService = .background
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try process.run()
    }

    func stop() {
        // An SMB read or a codec may be stuck inside a synchronous library call.
        if process.isRunning { process.terminate() }
    }

    deinit { stop() }

    func request(_ time: Double, completion: @escaping @MainActor (TimelineFrame?) -> Void) {
        queue.async { [self] in
            let frame: TimelineFrame? = autoreleasepool {
                do {
                    try input.fileHandleForWriting.write(contentsOf: Data("\(time)\n".utf8))
                    guard let header = try readBytes(20) else { return nil }
                    let (seconds, width, height, remote) = header.withUnsafeBytes { bytes in
                        (bytes.loadUnaligned(as: Double.self),
                         Int(bytes.loadUnaligned(fromByteOffset: 8, as: UInt32.self)),
                         Int(bytes.loadUnaligned(fromByteOffset: 12, as: UInt32.self)),
                         bytes.loadUnaligned(fromByteOffset: 16, as: UInt32.self) != 0)
                    }
                    guard seconds.isFinite, (1...512).contains(width), (1...512).contains(height),
                          let data = try readBytes(width * height * 4),
                          let provider = CGDataProvider(data: data as CFData),
                          let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
                    let bitmap = CGBitmapInfo.byteOrder32Little.union(CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue))
                    guard let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                              bytesPerRow: width * 4, space: space, bitmapInfo: bitmap, provider: provider,
                                              decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return nil }
                    return TimelineFrame(time: seconds, image: image, remote: remote)
                } catch { return nil }
            }
            DispatchQueue.main.async { completion(frame) }
        }
    }

    private func readBytes(_ count: Int) throws -> Data? {
        var data = Data()
        data.reserveCapacity(count)
        while data.count < count {
            guard let part = try output.fileHandleForReading.read(upToCount: count - data.count), !part.isEmpty else { return nil }
            data.append(part)
        }
        return data
    }
}

@MainActor
final class TimelineThumbnails: ObservableObject {
    private static let interval: TimeInterval = 60

    @Published private var frames = [TimelineFrame]()
    private let executable: URL
    private var file: URL?
    private var decoder: ThumbnailDecoder?
    private var deadline: TimeInterval?
    private var nextRead = 0.0
    private var recoveryDelay = 1.2
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    init(executable: URL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/JulPlayerThumbnail")) {
        self.executable = executable
    }

    func open(_ url: URL?) {
        stopDecoder()
        file = url
        frames.removeAll()
        recoveryDelay = 1.2
        nextRead = now + 0.8
    }

    func image(at seconds: Double, duration: Double) -> CGImage? {
        // The right edge of the slider belongs to the final minute of the video.
        let time = min(seconds, duration.nextDown)
        guard let index = Int(exactly: (time / Self.interval).rounded(.down)), frames.indices.contains(index) else { return nil }
        return frames[index].image
    }

    func yieldToPlayback(closeFile: Bool = false) {
        if deadline != nil || closeFile { stopDecoder() }
        nextRead = max(nextRead, now + recoveryDelay)
    }

    func tick(duration: Double, busy: Bool, underPressure: Bool = false) {
        guard let file, duration.isFinite, duration > 0 else { return }
        let clock = now
        if let deadline, clock >= deadline { stopSampling(); return }
        let time = Double(frames.count) * Self.interval
        guard time < duration else {
            if decoder != nil { stopDecoder() }
            return
        }
        if busy || underPressure {
            if underPressure, deadline != nil { recoveryDelay = min(30, recoveryDelay * 2) }
            yieldToPlayback()
            return
        }
        guard deadline == nil, clock >= nextRead else { return }
        request(time, for: file)
    }

    private func request(_ time: Double, for file: URL) {
        if decoder == nil { decoder = try? ThumbnailDecoder(url: file, executable: executable) }
        guard let decoder else { stopSampling(); return }
        // Until the first reply, the file may be on a slow network mount.
        deadline = now + (frames.first?.remote == false ? 4 : 30)
        decoder.request(time) { [weak self, weak decoder] frame in
            guard let self, let decoder, self.decoder === decoder, let deadline = self.deadline else { return }
            guard self.now < deadline, let frame, abs(frame.time - time) <= 3 else { self.stopSampling(); return }
            self.deadline = nil
            self.recoveryDelay = 1.2
            self.frames.append(frame)
            self.nextRead = self.now + (frame.remote ? 2 : 1)
        }
    }

    private func stopDecoder() {
        decoder?.stop()
        decoder = nil
        deadline = nil
    }

    private func stopSampling() {
        stopDecoder()
        file = nil
    }
}
