// From the repository root after ./build.sh, in zsh:
// t=$(mktemp -d); player=(Sources/*.swift); fw=$PWD/Player.app/Contents/Frameworks
// xcrun clang -fobjc-arc -Wno-deprecated-declarations -I Engine/include -c Engine/VideoEngine.m -o "$t/engine.o"
// xcrun swiftc -parse-as-library -import-objc-header Engine/VideoEngine.h ${player:#Sources/main.swift} Tests/PictureInPicturePlaybackTests.swift "$t/engine.o" "$fw/libmpv.2.dylib" -Xlinker -rpath -Xlinker "$fw" -framework OpenGL -framework IOSurface -o "$t/pip"
// "$t/pip"
import AVKit
import notify

@main @MainActor
enum PictureInPicturePlaybackTests {
    static func wait(_ message: String, until ready: () -> Bool) {
        let deadline = Date().addingTimeInterval(5)
        while !ready() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        precondition(ready(), message)
    }

    static func makeTestClip(at url: URL) throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 48,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        writer.add(input)
        precondition(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        var buffer: CVPixelBuffer?
        precondition(CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer) == kCVReturnSuccess)
        let frame = buffer!
        CVPixelBufferLockBaseAddress(frame, [])
        memset(CVPixelBufferGetBaseAddress(frame), 0, CVPixelBufferGetBytesPerRow(frame) * CVPixelBufferGetHeight(frame))
        CVPixelBufferUnlockBaseAddress(frame, [])
        for index in 0..<96 {
            wait("Writing a video fixture") { input.isReadyForMoreMediaData }
            precondition(adaptor.append(frame, withPresentationTime: CMTime(value: Int64(index), timescale: 4)))
        }
        writer.endSession(atSourceTime: CMTime(value: 24, timescale: 1))
        input.markAsFinished()
        let finished = DispatchSemaphore(value: 0)
        writer.finishWriting { finished.signal() }
        precondition(finished.wait(timeout: .now() + 5) == .success && writer.status == .completed)
    }

    static func main() throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = folder.appendingPathComponent("01.mp4"), last = folder.appendingPathComponent("02.mp4")
        try makeTestClip(at: first)
        try FileManager.default.copyItem(at: first, to: last)

        let callKey = "local.player.tests.calls." + folder.lastPathComponent
        var publisher = NOTIFY_TOKEN_INVALID
        precondition(notify_register_check(callKey, &publisher) == NOTIFY_STATUS_OK)
        defer { notify_cancel(publisher) }
        func setCallState(_ active: Bool, post: Bool) {
            precondition(notify_set_state(publisher, active ? 1 : 0) == NOTIFY_STATUS_OK)
            if post { precondition(notify_post(callKey) == NOTIFY_STATUS_OK) }
        }
        setCallState(true, post: false)
        let defaults = UserDefaults(suiteName: folder.lastPathComponent)!
        defer { defaults.removePersistentDomain(forName: folder.lastPathComponent) }
        defaults.set(5, forKey: "videoBrightnessMultiplier")
        let session = PlayerSession(defaults: defaults,
                                    callMonitor: CallActivityMonitor(notificationName: callKey))
        session.start(opening: [first])
        defer { session.finish() }
        wait("Opening a file during an existing call") {
            session.callActive && session.loaded && session.videoDisplaySize != nil && session.clips.count == 2
        }
        precondition(!session.sourceIsHDR && session.videoBrightness == 1, "SDR inherited the HDR gain")
        session.setVideoBrightness(8)
        precondition(session.videoBrightness == 1 && defaults.integer(forKey: "videoBrightnessMultiplier") == 5,
                     "SDR playback changed the saved HDR brightness")
        precondition(!session.playing)
        precondition(session.pausedClipForFullScreen == nil, "Full screen would start playback during a call")
        setCallState(false, post: false)
        wait("Missed the end of a call already active at launch") { !session.callActive }
        precondition(!session.playing)
        session.setPlaying(true)
        wait("Folder playlist did not start") { session.playing && session.duration > 20 && session.clips.count == 2 }
        let pip = session.pip!
        let controller = AVPictureInPictureController(contentSource: .init(sampleBufferDisplayLayer: AVSampleBufferDisplayLayer(), playbackDelegate: pip))
        let clock = session.engine!.displayLayer.controlTimebase!
        var completions = 0
        func skip(_ seconds: Int) {
            let expected = completions + 1
            pip.pictureInPictureController(controller, skipByInterval: CMTime(value: Int64(seconds), timescale: 1)) {
                completions += 1
            }
            wait("PiP seek did not complete exactly once") { completions == expected }
        }
        func play(_ value: Bool) { pip.pictureInPictureController(controller, setPlaying: value) }

        func ring() {
            setCallState(true, post: true)
            wait("Call did not pause playback") { session.callActive && !session.playing && CMTimebaseGetRate(clock) == 0 }
        }
        func hangUp() {
            // CallKit can clear the state without posting a second notification.
            setCallState(false, post: false)
            wait("Missed the end of the last call") { !session.callActive }
        }
        wait("Playback did not advance") { session.position > 0.3 }
        session.setWindowMinimized(true)
        wait("Minimizing did not pause") { !session.playing && CMTimebaseGetRate(clock) == 0 }
        precondition(session.pausedClipForFullScreen == nil, "Minimization counted as a manual pause")
        let minimizedAt = CMTimebaseGetTime(clock).seconds
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        precondition(abs(CMTimebaseGetTime(clock).seconds - minimizedAt) < 0.1)
        session.setWindowMinimized(false)
        wait("Restoring did not continue from the paused position") {
            session.playing && session.position > minimizedAt && session.position < minimizedAt + 1
        }
        play(false)
        session.setWindowMinimized(true)
        session.setWindowMinimized(false)
        precondition(!session.playing, "Restoring resumed a manually paused file")
        precondition(session.pausedClipForFullScreen == session.clips[0].id, "Full screen lost the paused video")
        play(true)
        ring()
        session.setWindowMinimized(true)
        hangUp()
        precondition(!session.playing, "The end of a call resumed a minimized player")
        session.setWindowMinimized(false)
        wait("Restoring after the call did not resume") { session.playing }
        session.setWindowMinimized(true)
        ring()
        session.setWindowMinimized(false)
        precondition(!session.playing, "Restoring resumed a player during a call")
        hangUp()
        wait("The end of an overlapping call did not resume") { session.playing }
        ring()
        let stoppedAt = CMTimebaseGetTime(clock).seconds
        setCallState(true, post: true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.7))
        precondition(!session.playing && abs(CMTimebaseGetTime(clock).seconds - stoppedAt) < 0.1)
        hangUp()
        wait("Call did not resume the interrupted file") {
            session.playing && session.current?.url == first && session.position > stoppedAt && session.position < stoppedAt + 1
        }
        play(false)
        ring()
        hangUp()
        precondition(!session.playing, "An already paused file resumed")
        play(true)
        ring()
        play(false)
        hangUp()
        precondition(!session.playing, "A manual pause was overridden")
        play(true)
        ring()
        play(true)
        wait("An explicit play command during a call was ignored") { session.callActive && session.playing }
        play(false)
        hangUp()
        precondition(!session.playing)
        play(true)
        ring()
        session.stepFile(1)
        wait("Replacement file did not load") { session.loaded && session.current?.url == last }
        hangUp()
        precondition(!session.playing && session.current?.url == last, "A changed file resumed")
        session.stepFile(-1)
        wait("First file did not restart") { session.loaded && session.playing && session.current?.url == first }

        // macOS sends pause, skip, then resume when the floating window's forward button is pressed.
        for _ in 0..<3 { play(false); skip(10); play(true) }
        wait("PiP restarted the first file or skipped the start of the next one") {
            session.current?.url == last && session.playing && session.position > 0 && session.position < 2
        }
        play(false)
        skip(10)
        precondition(!session.playing && CMTimebaseGetRate(clock) == 0)
        let remaining = session.remainingTime
        precondition(remaining + session.position.rounded(.down) == session.duration.rounded(.down))
        skip(-10)
        precondition(!session.playing && CMTimebaseGetTime(clock).seconds < 2)
        precondition(session.remainingTime > remaining, "Remaining time did not update after seeking backward")
        skip(30)
        play(true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        precondition(session.current?.url == last && !session.playing && session.position > 23)
        precondition(session.remainingTime == 0, "The last frame should show zero remaining")
        precondition(session.pausedClipForFullScreen == nil, "Full screen would replay the finished playlist")
        play(true)
        wait("Explicit replay of the last file did not start") { session.playing && session.position > 0 && session.position < 2 }
        precondition(completions == 6)

        func waitForStart(_ url: URL) {
            wait("Playback did not start at the beginning of \(url.lastPathComponent)") {
                session.current?.url == url && session.loaded && session.playing &&
                    session.position > 0 && session.position < 2 && CMTimebaseGetRate(clock) > 0
            }
        }
        func finishPlaylist() {
            session.seek(to: session.duration - 1)
            wait("The last file did not stop at the end") {
                session.current?.url == last && !session.playing && session.remainingTime == 0 &&
                    CMTimebaseGetRate(clock) == 0
            }
        }
        session.setDelay(.subtitle, seconds: 0.5)
        session.setDelay(.audio, seconds: -0.25)
        finishPlaylist()
        precondition(session.togglePlay() == true)
        waitForStart(last)
        precondition(session.delay(for: .subtitle) == 0.5 && session.delay(for: .audio) == -0.25)
        finishPlaylist()
        session.stepFile(-1)
        waitForStart(first)
        precondition(session.delay(for: .subtitle) == 0 && session.delay(for: .audio) == 0)

        session.stepFile(1)
        waitForStart(last)
        session.setPlaying(false)
        session.seek(to: session.duration)
        precondition(session.togglePlay() == true)
        waitForStart(last)

        finishPlaylist()
        session.stepFile(-1)
        precondition(session.togglePlay() == true, "Clicking Play while loading cancelled autoplay")
        wait("Previous file did not load") { session.loaded }
        session.engine!.setPaused(true)
        waitForStart(first)
        session.engine!.setPaused(true)
        wait("The engine did not pause") { !session.playing }
        let pausedAt = session.position
        precondition(session.togglePlay() == true)
        wait("Play was ignored because playback was already requested") {
            session.playing && session.position > pausedAt && CMTimebaseGetRate(clock) > 0
        }
        print("Playlist, Picture in Picture, minimize/restore, and call interruption tests passed.")
    }
}
