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

    func request(_ time: Double, exact: Bool, completion: @escaping @MainActor (TimelineFrame?) -> Void) {
        queue.async { [self] in
            let frame: TimelineFrame? = autoreleasepool {
                do {
                    try input.fileHandleForWriting.write(contentsOf: Data("\(time) \(exact ? 1 : 0)\n".utf8))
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
    // Sample the whole timeline before filling each gap. Never build an unbounded contact sheet.
    static let fractions = (0..<10).map { Double($0) / 10 }
        + stride(from: 1, to: 20, by: 2).map { Double($0) / 20 }
        + stride(from: 1, to: 40, by: 2).map { Double($0) / 40 }

    @Published private(set) var hoverImage: CGImage?
    private let executable: URL
    private var file: URL?
    private var decoder: ThumbnailDecoder?
    private var grid = [TimelineFrame]()
    private var recent = [TimelineFrame]()
    private var remote = false
    private var deadline: TimeInterval?
    private var readyAfter = 0.0
    private var recoveryDelay = 1.2
    private var nextSample = 0.0
    private var nextHoverRead = 0.0
    private var hoverTime: Double?
    private var enteredAt = 0.0
    private var movedAt = 0.0
    private var lastHoverRequest: Double?
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    init(executable: URL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/JulPlayerThumbnail")) {
        self.executable = executable
    }

    func open(_ url: URL?) {
        stopDecoder()
        file = url
        grid.removeAll()
        recent.removeAll()
        remote = false
        recoveryDelay = 1.2
        hover(at: nil)
        readyAfter = now + 0.8
        nextSample = readyAfter
        nextHoverRead = readyAfter
    }

    func hover(at seconds: Double?) {
        guard hoverTime != seconds else { return }
        if hoverTime == nil { enteredAt = now }
        hoverTime = seconds
        movedAt = now
        lastHoverRequest = nil
        updateImage()
    }

    func yieldToPlayback(closeFile: Bool = false) {
        if deadline != nil || closeFile { stopDecoder() }
        readyAfter = now + recoveryDelay
    }

    func tick(duration: Double, busy: Bool, underPressure: Bool = false) {
        guard let file, duration.isFinite, duration > 0 else { return }
        let clock = now
        if let deadline, clock >= deadline { open(nil); return }
        updateImage()
        if busy || underPressure {
            if underPressure, deadline != nil { recoveryDelay = min(30, recoveryDelay * 2) }
            yieldToPlayback()
            return
        }
        guard deadline == nil, clock >= readyAfter else { return }

        if grid.isEmpty {
            request(0, for: file, exact: false)
            return
        }
        let scale = min(0.25, duration / 100)
        if let hoverTime, clock - movedAt >= 0.15 {
            let end = max(0, duration - min(0.25, duration / 2))
            let target = min(end, max(0, (hoverTime / scale).rounded() * scale))
            if lastHoverRequest != target && !((grid + recent).contains { abs($0.time - target) <= scale }) {
                if clock >= nextHoverRead { request(target, for: file, exact: true) }
                return
            }
        }
        let limit = remote || duration < 20 ? 10 : duration < 40 ? 20 : Self.fractions.count
        guard grid.count < limit else {
            if hoverTime == nil, decoder != nil, clock > nextSample + 10 { stopDecoder() }
            return
        }
        guard clock >= nextSample else { return }
        request(duration * Self.fractions[grid.count], for: file, exact: false)
    }

    private func updateImage() {
        var image: CGImage?
        if let hoverTime, now - enteredAt >= 0.15 {
            let nearest = (grid + recent).min { abs($0.time - hoverTime) < abs($1.time - hoverTime) }
            if let nearest, abs(nearest.time - hoverTime) <= 3 { image = nearest.image }
        }
        if hoverImage !== image { hoverImage = image }
    }

    private func request(_ time: Double, for file: URL, exact: Bool) {
        if decoder == nil { decoder = try? ThumbnailDecoder(url: file, executable: executable) }
        guard let decoder else { open(nil); return }
        deadline = now + 4
        if exact { lastHoverRequest = time }
        decoder.request(time, exact: exact) { [weak self, weak decoder] frame in
            guard let self, let decoder, self.decoder === decoder, let deadline = self.deadline else { return }
            guard self.now < deadline, let frame, abs(frame.time - time) <= 3 else { self.open(nil); return }
            self.deadline = nil
            self.recoveryDelay = 1.2
            self.remote = frame.remote
            if exact {
                if self.recent.count == 24 { self.recent.removeFirst() }
                self.recent.append(frame)
                self.nextHoverRead = self.now + (self.remote ? 0.5 : 0.15)
            } else {
                self.grid.append(frame)
            }
            self.nextSample = self.now + (self.remote ? 2 : 1)
            self.updateImage()
        }
    }

    private func stopDecoder() {
        decoder?.stop()
        decoder = nil
        deadline = nil
        lastHoverRequest = nil
    }
}
