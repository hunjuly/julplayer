import AppKit
import Combine
import SwiftUI

private extension NSToolbarItem.Identifier {
    static let filename = Self("filename")
    static let fileNavigation = Self("fileNavigation")
}

@MainActor
private final class PlayerWindow: NSWindow {
    private(set) var mouseDownLocation: CGPoint?

    override func animationResizeTime(_ newFrame: NSRect) -> TimeInterval { 0.24 }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .scrollWheel, (contentView as? PlayerHost)?.adjustVolume(for: event) == true { return }
        if event.type == .leftMouseDown { mouseDownLocation = convertPoint(toScreen: event.locationInWindow) }
        super.sendEvent(event)
        if event.type == .leftMouseUp { mouseDownLocation = nil }
    }

    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        if let view = responder as? NSView, !(view is NSTextView), attachedSheet == nil {
            view.focusRingType = .none
        }
        return super.makeFirstResponder(responder)
    }
}

@MainActor
private final class PlayerHost: NSHostingView<PlayerView> {
    private var session: PlayerSession { rootView.session }
    private var volumeScrollDistance: CGFloat = 0
    private var lastVolumeScrollTime: TimeInterval = 0
    private lazy var pointerTracking = NSTrackingArea(rect: .zero,
        options: [.activeAlways, .inVisibleRect, .mouseMoved, .enabledDuringMouseDrag],
        owner: self, userInfo: nil)
    override var acceptsFirstResponder: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if !trackingAreas.contains(pointerTracking) { addTrackingArea(pointerTracking) }
    }

    func adjustVolume(for event: NSEvent) -> Bool {
        if event.phase.contains(.began) || event.timestamp - lastVolumeScrollTime > 0.3 {
            volumeScrollDistance = 0
        }
        guard session.loaded, !session.pipActive, session.panel == nil, window?.attachedSheet == nil,
              event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
              event.momentumPhase.isEmpty, !event.phase.contains(.cancelled),
              abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX) else { return false }
        let point = convert(event.locationInWindow, from: nil)
        guard bounds.contains(point) else { return false }
        let fingerDelta = event.isDirectionInvertedFromDevice ? -event.scrollingDeltaY : event.scrollingDeltaY
        if event.hasPreciseScrollingDeltas {
            let pointsPerStep: CGFloat = 10
            if volumeScrollDistance.sign != fingerDelta.sign { volumeScrollDistance = 0 }
            lastVolumeScrollTime = event.timestamp
            volumeScrollDistance += fingerDelta
            let steps = Int(volumeScrollDistance / pointsPerStep)
            volumeScrollDistance -= CGFloat(steps) * pointsPerStep
            if steps != 0 { session.adjustVolume(steps: steps) }
        } else {
            volumeScrollDistance = 0
            session.adjustVolume(steps: fingerDelta > 0 ? 1 : -1)
        }
        return true
    }

    private func files(from sender: NSDraggingInfo) -> [URL] {
        let objects = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
        return (objects as? [URL] ?? []).filter { LocalMedia.isVideo($0) || LocalMedia.isSubtitle($0) }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let urls = files(from: sender)
        if urls.contains(where: LocalMedia.isVideo) { session.dropHint = "놓아서 동영상 재생" }
        else if session.current != nil && !urls.isEmpty { session.dropHint = "놓아서 자막 열기" }
        else { session.dropHint = nil }
        return session.dropHint == nil ? [] : .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { session.dropHint = nil }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        session.dropHint = nil
        let urls = files(from: sender)
        guard !urls.isEmpty, session.current != nil || urls.contains(where: LocalMedia.isVideo) else { return false }
        session.openMedia(urls)
        return true
    }
}

@MainActor
private final class AppDelegate: NSObject, NSApplicationDelegate, NSToolbarDelegate, NSWindowDelegate, NSMenuDelegate, NSMenuItemValidation {
    let session = PlayerSession()
    private var window: PlayerWindow!
    private let filename = NSTextField(labelWithString: "")
    private let playlistPosition = NSTextField(labelWithString: "")
    private lazy var previousButton = fileButton("backward.end.fill", label: "이전 영상", shortcut: "⌘←", action: #selector(previousFile))
    private lazy var nextButton = fileButton("forward.end.fill", label: "다음 영상", shortcut: "⌘→", action: #selector(nextFile))
    private lazy var fileNavigation: NSStackView = {
        let stack = NSStackView(views: [previousButton, playlistPosition, nextButton])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 2
        return stack
    }()
    private lazy var positionWidth = playlistPosition.widthAnchor.constraint(equalToConstant: 0)
    private var titleUpdates: AnyCancellable?
    private lazy var filenameWidthLimit = filename.widthAnchor.constraint(lessThanOrEqualToConstant: 1)
    private var events: Any?
    private var lastPointerLocation = NSEvent.mouseLocation
    private let playlistMenu = NSMenu(title: "재생목록")
    private var playlistUpdates: AnyCancellable?
    private var streamUpdates: AnyCancellable?
    private var brightnessUpdates: AnyCancellable?
    private weak var trackingMenu: NSMenu?
    private var pendingURLs = [URL]()
    private var ready = false
    private var associatingFiles = false
    private let frameSizeKey = "playerWindowFrameSize"
    private var changingFullScreen = false
    private var pausedBeforeFullScreen: UUID?
    private var cursorHiddenForPlayback = false
    private var requestedSize: (preset: WindowSizePreset, selection: UUID?)?
    private var needsVideoHeight = false
    private var resizingWindow = false
    private var videoDrag: VideoWindowDrag?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.appearance = NSAppearance(named: .darkAqua)
        installMenus()
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let width = min(1040, screen.width * 0.83, max(640, (screen.height - 135) * 16 / 9))
        window = PlayerWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: width * 9 / 16),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
        window.delegate = self
        session.window = window
        window.title = ""
        window.titleVisibility = .hidden
        filename.font = .systemFont(ofSize: 13, weight: .semibold)
        filename.alignment = .center
        filename.lineBreakMode = .byTruncatingMiddle
        // Let AppKit shrink the filename before moving buttons into the overflow menu.
        let flexible = NSLayoutConstraint.Priority(rawValue: 1)
        filename.setContentCompressionResistancePriority(flexible, for: .horizontal)
        filename.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        filename.widthAnchor.constraint(greaterThanOrEqualToConstant: 1).isActive = true
        playlistPosition.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        playlistPosition.alignment = .center
        playlistPosition.setAccessibilityLabel("재생 순서")
        positionWidth.isActive = true
        updateFilenameWidth()
        filenameWidthLimit.isActive = true
        window.toolbarStyle = .unifiedCompact
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.collectionBehavior = [.fullScreenPrimary]
        window.tabbingMode = .disallowed
        window.isReleasedWhenClosed = false
        window.acceptsMouseMovedEvents = true
        window.backgroundColor = NSColor(white: 0.075, alpha: 1)
        let toolbar = NSToolbar(identifier: "playerToolbar")
        toolbar.displayMode = .iconOnly
        toolbar.centeredItemIdentifiers = [.filename]
        toolbar.allowsUserCustomization = false
        toolbar.delegate = self
        window.toolbar = toolbar

        let host = PlayerHost(rootView: PlayerView(session: session))
        host.sizingOptions = []
        host.focusRingType = .none
        host.registerForDraggedTypes([.fileURL])
        window.contentView = host
        window.contentMinSize = PlayerWindowLayout.minimumContent
        window.initialFirstResponder = host
        window.setContentSize(NSSize(width: width, height: width * 9 / 16))
        window.center()
        if let saved = UserDefaults.standard.string(forKey: frameSizeKey) {
            let size = NSSizeFromString(saved)
            if size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 {
                window.setFrame(centeredFrame(size: size, within: screen), display: true)
            }
        }
        session.selectionDidChange = { [weak self] in
            guard let self else { return }
            self.needsVideoHeight = false
            if let request = self.requestedSize, request.preset != .minimum, request.selection != self.session.selection {
                self.requestedSize = nil
            }
            self.updateWindowState()
            if self.trackingMenu === self.playlistMenu { self.playlistMenu.update() }
        }
        session.videoSizeDidChange = { [weak self] in
            self?.needsVideoHeight = true
            self?.applyWindowSize()
            self?.updateWindowState()
        }
        session.windowStateChanged = { [weak self] in self?.updateWindowState() }
        titleUpdates = session.$clips.combineLatest(session.$selection, session.$deletionInProgress)
            .map { clips, selection, deleting -> (String, Int, Int, Bool) in
                guard let index = clips.firstIndex(where: { $0.id == selection }) else { return ("", 0, 0, false) }
                return (clips[index].url.lastPathComponent, index + 1, clips.count, deleting)
            }
            .removeDuplicates(by: ==)
            .sink { [weak self] name, number, count, deleting in
                self?.updateTitle(name: name, number: number, count: count, deleting: deleting)
            }
        ready = true
        session.start(opening: pendingURLs)
        pendingURLs.removeAll()
        updateWindowState()
        installEventMonitor()
        window.makeKeyAndOrderFront(nil)
        _ = window.makeFirstResponder(host)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationDidBecomeActive(_ notification: Notification) { refreshCursorAfterInteraction() }
    func applicationWillResignActive(_ notification: Notification) { setPlaybackCursorHidden(false) }
    func windowDidResignKey(_ notification: Notification) { setPlaybackCursorHidden(false) }
    func windowDidBecomeKey(_ notification: Notification) {
        if !window.isMiniaturized { session.setWindowMinimized(false) }
        updateWindowState()
    }
    func windowDidEndSheet(_ notification: Notification) { refreshCursorAfterInteraction() }
    func windowWillClose(_ notification: Notification) {
        session.setPlaying(false)
    }
    func windowWillMiniaturize(_ notification: Notification) {
        if !session.pipActive { session.setWindowMinimized(true) }
    }
    func windowDidDeminiaturize(_ notification: Notification) {
        if session.pipActive { session.pip?.stop() }
        session.setWindowMinimized(false)
        applyWindowSize()
    }
    func windowWillStartLiveResize(_ notification: Notification) {
        // AppKit also sends live-resize notifications during a full-screen transition.
        if !resizingWindow && !changingFullScreen && !window.styleMask.contains(.fullScreen) {
            requestedSize = nil
            session.smallPictureSize = nil
            videoDrag = VideoWindowDrag(video: session.videoDisplaySize,
                                        content: window.contentRect(forFrameRect: window.frame).size,
                                        frame: window.frame, pointer: window.mouseDownLocation ?? NSEvent.mouseLocation)
            if let video = session.videoDisplaySize { window.contentAspectRatio = video }
        }
    }
    func windowWillResize(_ sender: NSWindow, to proposedFrame: NSSize) -> NSSize {
        guard let videoDrag, !resizingWindow, !changingFullScreen, !sender.styleMask.contains(.fullScreen),
              let screen = sender.screen ?? NSScreen.main else { return proposedFrame }
        let proposed = sender.contentRect(forFrameRect: NSRect(origin: .zero, size: proposedFrame)).size
        let available = sender.contentRect(forFrameRect: screen.visibleFrame).size
        let size = videoDrag.contentSize(proposed: proposed, available: available)
        return sender.frameRect(forContentRect: NSRect(origin: .zero, size: size)).size
    }
    func windowDidEndLiveResize(_ notification: Notification) {
        // Setting unrestricted resize increments clears AppKit's temporary aspect constraint.
        if window.contentAspectRatio != .zero { window.contentResizeIncrements = CGSize(width: 1, height: 1) }
        videoDrag = nil
        rememberWindowSize()
        if needsVideoHeight || requestedSize != nil {
            DispatchQueue.main.async { [weak self] in self?.applyWindowSize() }
        }
    }
    func windowDidResize(_ notification: Notification) {
        guard let window else { return }
        updateFilenameWidth()
        if !window.inLiveResize { rememberWindowSize() }
    }
    func windowWillEnterFullScreen(_ notification: Notification) {
        rememberWindowSize()
        pausedBeforeFullScreen = session.pausedClipForFullScreen
        changingFullScreen = true
        updateWindowState()
    }
    func window(_ window: NSWindow, willUseFullScreenPresentationOptions proposedOptions: NSApplication.PresentationOptions) -> NSApplication.PresentationOptions {
        proposedOptions.subtracting(.autoHideToolbar)
    }
    func windowWillExitFullScreen(_ notification: Notification) {
        changingFullScreen = true
        setPlaybackCursorHidden(false)
    }
    func windowDidEnterFullScreen(_ notification: Notification) {
        if let pausedBeforeFullScreen, pausedBeforeFullScreen == session.pausedClipForFullScreen {
            session.setPlaying(true)
        }
        finishFullScreenTransition()
    }
    func windowDidExitFullScreen(_ notification: Notification) { finishFullScreenTransition() }
    func windowDidFailToEnterFullScreen(_ window: NSWindow) { finishFullScreenTransition() }
    func windowDidFailToExitFullScreen(_ window: NSWindow) {
        if window.styleMask.contains(.fullScreen) { requestedSize = nil }
        finishFullScreenTransition()
    }

    private func finishFullScreenTransition() {
        pausedBeforeFullScreen = nil
        // AppKit finishes restoring the window and its toolbar after the delegate returns.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.changingFullScreen else { return }
            self.changingFullScreen = false
            self.applyWindowSize()
            self.updateWindowState()
            self.session.pip?.fullScreenTransitionFinished()
        }
    }

    private func rememberWindowSize() {
        guard ready, !resizingWindow, !changingFullScreen, !window.styleMask.contains(.fullScreen) else { return }
        UserDefaults.standard.set(NSStringFromSize(window.frame.size), forKey: frameSizeKey)
    }

    private func centeredFrame(size: CGSize, within screen: CGRect) -> CGRect {
        let center = CGPoint(x: window.frame.midX, y: window.frame.midY)
        return PlayerWindowLayout.frame(of: size, centeredAt: center, within: screen)
    }

    private func requestSize(_ preset: WindowSizePreset) {
        guard preset == .minimum || session.current != nil else { return }
        requestedSize = (preset, session.selection)
        applyWindowSize()
    }

    private func applyWindowSize() {
        guard requestedSize != nil || needsVideoHeight, !changingFullScreen, !resizingWindow else { return }
        if window.styleMask.contains(.fullScreen) {
            if requestedSize != nil {
                changingFullScreen = true
                window.toggleFullScreen(nil)
            }
            return
        }
        guard !window.isMiniaturized, !window.inLiveResize, let screen = window.screen ?? NSScreen.main else { return }
        let available = window.contentRect(forFrameRect: screen.visibleFrame).size
        let target: CGRect
        if let request = requestedSize {
            guard let size = PlayerWindowLayout.dimensions(for: request.preset, videoPixels: session.videoDisplaySize,
                                                          backingScale: window.backingScaleFactor, available: available) else { return }
            let frame = window.frameRect(forContentRect: CGRect(origin: .zero, size: size.content))
            target = centeredFrame(size: frame.size, within: screen.visibleFrame)
            session.smallPictureSize = size.smallPicture
            session.showFeedback(request.preset.menuTitle)
        } else {
            guard let video = session.videoDisplaySize, video.width > 0, video.height > 0 else { return }
            let current = window.frame
            var content = window.contentRect(forFrameRect: current)
            let height = (content.width * video.height / video.width).rounded()
            content.size.height = min(available.height, max(PlayerWindowLayout.minimumContent.height, height))
            let frameHeight = window.frameRect(forContentRect: content).height
            let y = min(max(screen.visibleFrame.minY, current.maxY - frameHeight), screen.visibleFrame.maxY - frameHeight)
            target = CGRect(x: current.minX, y: y, width: current.width, height: frameHeight)
        }
        requestedSize = nil
        needsVideoHeight = false
        guard target != window.frame else { return }
        resizingWindow = true
        window.setFrame(target, display: true, animate: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        resizingWindow = false
        rememberWindowSize()
        if needsVideoHeight || requestedSize != nil {
            DispatchQueue.main.async { [weak self] in self?.applyWindowSize() }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        setPlaybackCursorHidden(false)
        rememberWindowSize()
        if let events { NSEvent.removeMonitor(events) }
        window?.delegate = nil
        session.finish()
    }
    func application(_ application: NSApplication, open urls: [URL]) {
        if ready {
            session.openMedia(urls)
            if !session.pipActive {
                if window.isMiniaturized { window.deminiaturize(nil) }
                window.makeKeyAndOrderFront(nil)
            }
        } else { pendingURLs = urls }
    }
    private func updateWindowState() {
        guard let window else { return }
        let visible = session.controlsVisible
        if let toolbar = window.toolbar, toolbar.isVisible != visible {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                context.allowsImplicitAnimation = false
                toolbar.isVisible = visible
            }
        }
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            window.standardWindowButton(button)?.isHidden = !visible
        }
        let floating = session.playing && !session.pipActive && !changingFullScreen && !window.styleMask.contains(.fullScreen)
        let level: NSWindow.Level = floating ? .floating : .normal
        if window.level != level {
            window.level = level
        }
        updatePlaybackCursor()
    }

    private func refreshCursorAfterInteraction() {
        // AppKit can restore the pointer while dispatching clicks, scrolling or menus.
        DispatchQueue.main.async { [weak self] in self?.updatePlaybackCursor() }
    }

    private func updatePlaybackCursor() {
        guard let window else { return }
        let point = NSEvent.mouseLocation
        let hideCursor = window.styleMask.contains(.fullScreen) && !changingFullScreen && !session.pipActive
            && NSApp.isActive && (window.isKeyWindow || NSApp.keyWindow == nil)
            && !session.controlsVisible && trackingMenu == nil && session.panel == nil && window.attachedSheet == nil
            && window.frame.contains(point)
            && NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0) == window.windowNumber
        setPlaybackCursorHidden(hideCursor)
    }

    private func setPlaybackCursorHidden(_ hidden: Bool) {
        // Mouse movement releases AppKit's temporary hide while the pointer is over the video.
        guard hidden || cursorHiddenForPlayback else { return }
        cursorHiddenForPlayback = hidden
        NSCursor.setHiddenUntilMouseMoves(hidden)
    }

    private func updateTitle(name: String, number: Int, count: Int, deleting: Bool) {
        window.title = name
        filename.stringValue = name
        filename.toolTip = name
        playlistPosition.stringValue = number > 0 ? "\(number)/\(count)" : ""
        if let font = playlistPosition.font {
            // Keep the buttons still when the current number gains or loses a digit.
            let widest = "\(count)/\(count)" as NSString
            positionWidth.constant = ceil(widest.size(withAttributes: [.font: font]).width) + 4
        }
        previousButton.isEnabled = number > 1 && !deleting
        nextButton.isEnabled = number < count && !deleting
        fileNavigation.isHidden = number == 0
        updateFilenameWidth()
    }

    private func updateFilenameWidth() {
        let sideInset = max(92, fileNavigation.fittingSize.width + 20)
        filenameWidthLimit.constant = max(1, window.frame.width - 2 * sideInset)
    }

    private func fileButton(_ symbol: String, label: String, shortcut: String, action: Selector) -> NSButton {
        let button = NSButton(title: "", target: self, action: action)
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        button.symbolConfiguration = .init(pointSize: 13, weight: .semibold)
        button.contentTintColor = .white
        button.imagePosition = .imageOnly
        button.isBordered = false
        button.toolTip = "\(label) (\(shortcut))"
        button.setAccessibilityLabel(label)
        button.widthAnchor.constraint(equalToConstant: 24).isActive = true
        button.heightAnchor.constraint(equalToConstant: 24).isActive = true
        return button
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.filename, .flexibleSpace, .fileNavigation]
    }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }
    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: id)
        switch id {
        case .filename:
            item.view = filename
            item.visibilityPriority = .low
            item.isBordered = false
        case .fileNavigation:
            item.label = "영상 이동"
            item.view = fileNavigation
            item.isBordered = false
            item.visibilityPriority = .high
        default: return nil
        }
        return item
    }

    func menuWillOpen(_ menu: NSMenu) {
        trackingMenu = menu
        setPlaybackCursorHidden(false)
    }

    func menuDidClose(_ menu: NSMenu) {
        guard trackingMenu === menu else { return }
        trackingMenu = nil
        refreshCursorAfterInteraction()
    }

    private func installMenus() {
        let bar = NSMenu()
        func menu(_ title: String) -> NSMenu {
            let top = NSMenuItem()
            let child = NSMenu(title: title)
            child.delegate = self
            top.submenu = child
            bar.addItem(top)
            return child
        }
        @discardableResult
        func add(_ menu: NSMenu, _ title: String, _ action: Selector, key: String = "",
                 modifiers: NSEvent.ModifierFlags = [.command], target: AnyObject? = nil) -> NSMenuItem {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            item.target = target
            return item
        }
        let name = Bundle.main.playerDisplayName
        let app = menu(name)
        add(app, "\(name) 정보", #selector(about), target: self)
        app.addItem(.separator())
        add(app, "\(name) 가리기", #selector(NSApplication.hide(_:)), key: "h", target: NSApp)
        add(app, "\(name) 종료", #selector(NSApplication.terminate(_:)), key: "q", target: NSApp)
        let file = menu("파일")
        add(file, "동영상 열기", #selector(openFiles), key: "o", target: self)
        add(file, "현재 영상과 자막 삭제", #selector(deleteFile), key: "\u{8}", modifiers: [], target: self)
        let associationItem = NSMenuItem(title: "기본 플레이어로 연결", action: nil, keyEquivalent: "")
        let formats = NSMenu(title: associationItem.title)
        add(formats, "모든 동영상 형식 연결", #selector(associate(_:)), target: self).representedObject = VideoFileFormat.supported
        formats.addItem(.separator())
        for format in VideoFileFormat.supported {
            for ext in format.extensions {
                add(formats, ext.uppercased(), #selector(associate(_:)), target: self).representedObject = [format]
            }
        }
        associationItem.submenu = formats; file.addItem(associationItem)
        file.addItem(.separator())
        add(file, "창 닫기", #selector(NSWindow.performClose(_:)), key: "w")
        let edit = menu("편집")
        add(edit, "잘라내기", #selector(NSText.cut(_:)), key: "x")
        add(edit, "복사", #selector(NSText.copy(_:)), key: "c")
        add(edit, "붙여넣기", #selector(NSText.paste(_:)), key: "v")
        add(edit, "전체 선택", #selector(NSText.selectAll(_:)), key: "a")
        let play = menu("재생")
        add(play, "재생 / 일시 정지", #selector(togglePlay), key: " ", modifiers: [], target: self)
        add(play, "이전 파일", #selector(previousFile), key: "\u{F702}", target: self)
        add(play, "다음 파일", #selector(nextFile), key: "\u{F703}", target: self)
        add(play, "10초 뒤로", #selector(backward), target: self)
        add(play, "10초 앞으로", #selector(forward), target: self)
        add(play, "60초 뒤로", #selector(back60), key: "\u{F702}", modifiers: [.option], target: self)
        add(play, "60초 앞으로", #selector(forward60), key: "\u{F703}", modifiers: [.option], target: self)
        play.addItem(.separator())
        let brightnessItem = play.addItem(withTitle: "영상 밝기", action: nil, keyEquivalent: "")
        let brightnessMenu = NSMenu(title: brightnessItem.title)
        let brightnessSlider = NSMenuItem()
        let brightnessView = NSHostingView(rootView: BrightnessPanel(session: session))
        brightnessView.frame.size = brightnessView.fittingSize
        brightnessSlider.view = brightnessView
        brightnessMenu.addItem(brightnessSlider)
        brightnessItem.submenu = brightnessMenu
        brightnessUpdates = session.$sourceIsHDR.map { !$0 }.assign(to: \.isHidden, on: brightnessItem)
        add(play, "음소거 전환", #selector(toggleMute), target: self)
        func streamMenu(_ kind: StreamKind) -> NSMenu {
            let tracks = menu(kind.title)
            if kind == .subtitle {
                add(tracks, "자막 끄기", #selector(toggleCaptions), key: "c", modifiers: [], target: self)
            }
            tracks.addItem(.separator())
            for (step, key) in [(-1, "["), (1, "]"), (0, "")] {
                let title = step == 0 ? "싱크 초기화" : "싱크 " + kind.delayText(Double(step) * kind.syncStep)
                let item = add(tracks, title, #selector(changeSync(_:)), key: key,
                               modifiers: kind == .audio && step != 0 ? [.option] : [], target: self)
                item.representedObject = kind
                item.tag = step
            }
            return tracks
        }
        let audio = streamMenu(.audio)
        let subtitles = streamMenu(.subtitle)
        subtitles.addItem(.separator())
        let sizeItem = subtitles.addItem(withTitle: "자막 크기", action: nil, keyEquivalent: "")
        let sizes = NSMenu(title: sizeItem.title)
        for size in SubtitleSize.allCases {
            add(sizes, size.title, #selector(chooseSubtitleSize(_:)), target: self).representedObject = size
        }
        sizeItem.submenu = sizes
        add(subtitles, "외부 자막 열기", #selector(openSubtitles), target: self)
        streamUpdates = session.$streams.sink { [weak self] streams in
            self?.setStreamItems(streams, kind: .audio, in: audio)
            self?.setStreamItems(streams, kind: .subtitle, in: subtitles)
        }
        let view = menu("보기")
        for preset in WindowSizePreset.allCases {
            add(view, preset.menuTitle, #selector(chooseWindowSize(_:)), key: preset.rawValue,
                modifiers: [], target: self).representedObject = preset
        }
        view.addItem(.separator())
        add(view, "전체 화면 전환", #selector(fullScreen), key: "f", modifiers: [.control, .command], target: self)
        add(view, "화면 속 화면", #selector(togglePiP), key: "p", modifiers: [], target: self)
        let pipAlias = add(view, "화면 속 화면", #selector(togglePiP), key: "m", modifiers: [], target: self)
        pipAlias.isHidden = true
        pipAlias.allowsKeyEquivalentWhenHidden = true
        let playlist = NSMenuItem()
        playlist.submenu = playlistMenu
        bar.addItem(playlist)
        playlistMenu.delegate = self
        playlistUpdates = session.$clips
            .removeDuplicates { a, b in a.elementsEqual(b) { $0.id == $1.id } }
            .sink { [weak self] clips in self?.setPlaylistItems(clips) }
        let windows = menu("윈도우")
        add(windows, "최소화", #selector(minimizeWindow(_:)), key: "m", target: self)
        add(windows, "확대 / 축소", #selector(NSWindow.performZoom(_:)))
        NSApp.windowsMenu = windows
        NSApp.mainMenu = bar
    }

    private func showControls(for event: NSEvent) {
        let point = event.window?.convertPoint(toScreen: event.locationInWindow) ?? event.locationInWindow
        guard event.type == .leftMouseUp || point != lastPointerLocation else { return }
        lastPointerLocation = point
        guard window.isVisible, !window.isMiniaturized, window.attachedSheet == nil,
              !session.pipActive, window.frame.contains(point) else { return }
        let front = NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0)
        // AppKit can host the full-screen title bar in a separate window.
        guard front == window.windowNumber || front == window.standardWindowButton(.closeButton)?.window?.windowNumber else { return }
        session.showControlsBriefly()
    }

    private func canNavigateFiles(in target: NSWindow?) -> Bool {
        guard window.attachedSheet == nil, session.panel == nil, !session.deletionInProgress,
              !(target?.firstResponder is NSTextView) else { return false }
        if let target {
            return target === window || target === window.standardWindowButton(.closeButton)?.window
        }
        // A menu shortcut can reach the app without a key window, including during PiP.
        return session.pipActive || (window.isVisible && !window.isMiniaturized)
    }

    private func installEventMonitor() {
        let mask: NSEvent.EventTypeMask = [.keyDown, .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
                                          .leftMouseUp, .rightMouseUp, .otherMouseUp, .scrollWheel]
        events = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            guard let self, self.trackingMenu == nil else { return event }
            switch event.type {
            case .leftMouseUp, .rightMouseUp, .otherMouseUp:
                if event.type == .leftMouseUp { self.showControls(for: event) }
                self.refreshCursorAfterInteraction()
                return event
            case .scrollWheel:
                if self.window.styleMask.contains(.fullScreen), !self.session.controlsVisible {
                    self.refreshCursorAfterInteraction()
                }
                return event
            case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
                self.showControls(for: event)
                return event
            default: break
            }
            let modifiers = event.modifierFlags.intersection([.command,.option,.control,.shift])
            if modifiers == [.command], event.keyCode == 123 || event.keyCode == 124 {
                guard self.canNavigateFiles(in: event.window ?? NSApp.keyWindow) else { return event }
                if !event.isARepeat { self.stepFile(event.keyCode == 123 ? -1 : 1) }
                return nil
            }
            let playerEvent = event.window === self.window
            let pipWithoutKeyWindow = self.session.pipActive && NSApp.keyWindow == nil
            guard playerEvent || pipWithoutKeyWindow, self.window.attachedSheet == nil, self.session.panel == nil else { return event }
            let editor = event.window?.firstResponder as? NSTextView
            if modifiers.isEmpty, editor == nil, event.keyCode == 35 || event.keyCode == 46 {
                if !event.isARepeat { self.togglePiP() }
                return nil
            }
            guard playerEvent else { return event }
            if editor != nil { return event }
            if modifiers == [.command], event.keyCode == 51 || event.keyCode == 117 {
                if !event.isARepeat { self.session.deleteCurrent(requiresConfirmation: false) }
                return nil
            }
            if (modifiers.isEmpty || modifiers == [.option]), event.keyCode == 33 || event.keyCode == 30 {
                self.adjustSync(modifiers.isEmpty ? .subtitle : .audio, steps: event.keyCode == 33 ? -1 : 1)
                return nil
            }
            if modifiers == [.option] {
                switch event.keyCode {
                case 123: self.back60()
                case 124: self.forward60()
                default: return event
                }
                return nil
            }
            if let preset = WindowSizePreset.shortcut(key: event.charactersIgnoringModifiers ?? "",
                                                      keyCode: event.keyCode, modifiers: modifiers) {
                if !event.isARepeat { self.requestSize(preset) }
                return nil
            }
            guard modifiers.isEmpty else { return event }
            switch event.keyCode {
            case 51: if !event.isARepeat { self.deleteFile() }
            case 123: self.backward()
            case 124: self.forward()
            case 125: self.session.adjustVolume(steps: -1)
            case 126: self.session.adjustVolume(steps: 1)
            case 49: if !event.isARepeat { self.togglePlay() }
            case 8: if !event.isARepeat { self.toggleCaptions() }
            case 3, 36, 76: if !event.isARepeat { self.fullScreen() }
            case 37: if !event.isARepeat { self.showPlaylist() }
            default: return event
            }
            return nil
        }
    }

    @objc private func openFiles() { session.openFiles() }
    @objc private func chooseWindowSize(_ sender: NSMenuItem) {
        if let preset = sender.representedObject as? WindowSizePreset { requestSize(preset) }
    }
    @objc private func togglePlay() {
        if let playing = session.togglePlay() { session.showFeedback(playing ? "재생" : "일시 정지") }
    }
    @objc private func backward() { session.skip(by: -10) }
    @objc private func forward() { session.skip(by: 10) }
    @objc private func back60() { session.skip(by: -60) }
    @objc private func forward60() { session.skip(by: 60) }
    @objc private func toggleMute() {
        session.toggleMute()
        session.showFeedback(session.volume == 0 ? "음소거" : "음소거 해제 · 음량 \(session.volumePercent)%")
    }
    @objc private func fullScreen() {
        session.showFeedback(window.styleMask.contains(.fullScreen) ? "창 모드" : "전체 화면")
        window.toggleFullScreen(nil)
    }
    @objc private func toggleCaptions() { session.toggleCaptions() }
    @objc private func chooseSubtitleSize(_ sender: NSMenuItem) {
        if let size = sender.representedObject as? SubtitleSize { session.subtitleSize = size }
    }
    @objc private func openSubtitles() { session.chooseSubtitles() }
    private func setStreamItems(_ streams: [MediaStream], kind: StreamKind, in menu: NSMenu) {
        for item in menu.items.prefix(while: { $0.action == #selector(chooseStream(_:)) }) {
            menu.removeItem(item)
        }
        let rows = streams.filter { $0.kind == kind }
        if rows.isEmpty {
            let empty = menu.insertItem(withTitle: "\(kind.title) 없음", action: #selector(chooseStream(_:)), keyEquivalent: "", at: 0)
            empty.target = self
            empty.isEnabled = false
        }
        for (index, track) in rows.enumerated() {
            let item = menu.insertItem(withTitle: "\(index + 1)번 · \(track.title)", action: #selector(chooseStream(_:)),
                                       keyEquivalent: "", at: index)
            item.target = self
            item.representedObject = track
            item.state = track.selected ? .on : .off
        }
        if let toggle = menu.items.first(where: { $0.action == #selector(toggleCaptions) }) {
            toggle.isHidden = rows.isEmpty
            toggle.title = rows.contains(where: \.selected) ? "자막 끄기" : "자막 켜기"
        }
    }
    @objc private func chooseStream(_ sender: NSMenuItem) {
        guard let track = sender.representedObject as? MediaStream else { return }
        session.selectStream(track.kind, id: track.id)
    }
    @objc private func changeSync(_ sender: NSMenuItem) {
        guard let kind = sender.representedObject as? StreamKind else { return }
        adjustSync(kind, steps: sender.tag)
    }
    private func adjustSync(_ kind: StreamKind, steps: Int) {
        guard session.loaded, !session.deletionInProgress else { return }
        guard session.streams.contains(where: { $0.kind == kind }) else {
            session.showFeedback("\(kind.title) 없음")
            return
        }
        let delay = steps == 0 ? 0 : session.delay(for: kind) + Double(steps) * kind.syncStep
        session.setDelay(kind, seconds: delay, feedback: true)
    }
    private func stepFile(_ offset: Int) {
        guard window.attachedSheet == nil, !session.deletionInProgress else { return }
        if let clip = session.stepFile(offset) {
            session.showFeedback("\(offset < 0 ? "이전 영상" : "다음 영상") · \(clip.url.lastPathComponent)")
        } else {
            session.showFeedback(offset < 0 ? "첫 번째 영상" : "마지막 영상")
        }
    }
    @objc private func previousFile() { stepFile(-1) }
    @objc private func nextFile() { stepFile(1) }
    @objc private func togglePiP() { session.pip?.toggle() }
    private var windowToMinimize: NSWindow? {
        guard let target = NSApp.keyWindow ?? NSApp.mainWindow ?? window, target.isVisible, !target.isMiniaturized,
              target.styleMask.contains(.miniaturizable), !target.styleMask.contains(.fullScreen), target.attachedSheet == nil else { return nil }
        return target
    }
    @objc private func minimizeWindow(_ sender: Any?) { windowToMinimize?.miniaturize(sender) }
    @objc private func deleteFile() { session.deleteCurrent() }
    @objc private func associate(_ sender: NSMenuItem) {
        guard !associatingFiles, let formats = sender.representedObject as? [VideoFileFormat], !formats.isEmpty else { return }
        associatingFiles = true
        Task {
            defer { associatingFiles = false }
            let result = await VideoFileFormat.associate(formats, with: Bundle.main.bundleURL)
            session.show(result, seconds: 8)
        }
    }
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(playPlaylistItem(_:)) {
            item.state = (item.representedObject as? UUID) == session.selection ? .on : .off
            return window?.attachedSheet == nil && !session.deletionInProgress
        }
        if item.keyEquivalentModifierMask.isEmpty, !item.keyEquivalent.isEmpty, NSApp.keyWindow?.firstResponder is NSTextView {
            return false
        }
        if item.action == #selector(minimizeWindow(_:)) { return windowToMinimize != nil }
        if item.action == #selector(togglePiP) {
            item.state = session.pipActive ? .on : .off
            return window?.attachedSheet == nil && session.panel == nil
                && ((session.loaded && NSApp.keyWindow === window) || (session.pipActive && NSApp.keyWindow == nil))
        }
        if item.keyEquivalentModifierMask.isEmpty && !item.keyEquivalent.isEmpty && NSApp.keyWindow !== window { return false }
        if item.action == #selector(associate(_:)) { return !associatingFiles }
        if let size = item.representedObject as? SubtitleSize {
            item.state = size == session.subtitleSize ? .on : .off
            return true
        }
        if let preset = item.representedObject as? WindowSizePreset {
            return window?.isKeyWindow == true && window.attachedSheet == nil && session.panel == nil
                && !(window.firstResponder is NSTextView) && (preset == .minimum || session.current != nil)
        }
        let canChangeStreams = session.loaded && window?.attachedSheet == nil && !session.deletionInProgress
        if item.action == #selector(chooseStream(_:)) {
            return canChangeStreams && item.representedObject is MediaStream
        }
        if item.action == #selector(openSubtitles) { return canChangeStreams }
        if item.action == #selector(toggleCaptions) {
            return canChangeStreams && session.streams.contains { $0.kind == .subtitle }
        }
        if let kind = item.representedObject as? StreamKind {
            return canChangeStreams && !(NSApp.keyWindow?.firstResponder is NSTextView)
                && session.streams.contains { $0.kind == kind }
        }
        if item.action == #selector(previousFile) || item.action == #selector(nextFile) {
            let offset = item.action == #selector(previousFile) ? -1 : 1
            return canNavigateFiles(in: NSApp.keyWindow) && session.adjacent(offset) != nil
        }
        if [#selector(deleteFile), #selector(back60), #selector(forward60)].contains(item.action) {
            guard window?.isKeyWindow == true, window.attachedSheet == nil, session.panel == nil,
                  !(window.firstResponder is NSTextView) else { return false }
            if item.action == #selector(back60) || item.action == #selector(forward60) { return session.loaded }
            return session.current != nil && !session.deletionInProgress
        }
        return true
    }
    private func setPlaylistItems(_ clips: [Clip]) {
        playlistMenu.removeAllItems()
        if clips.isEmpty {
            playlistMenu.addItem(withTitle: "동영상 없음", action: nil, keyEquivalent: "").isEnabled = false
        }
        for clip in clips {
            let item = playlistMenu.addItem(withTitle: clip.url.lastPathComponent, action: #selector(playPlaylistItem(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = clip.id
            item.state = clip.id == session.selection ? .on : .off
        }
    }

    @objc private func playPlaylistItem(_ sender: NSMenuItem) {
        guard window.attachedSheet == nil, !session.deletionInProgress, let id = sender.representedObject as? UUID,
              id != session.selection, let clip = session.clips.first(where: { $0.id == id }) else { return }
        session.select(clip)
    }

    private func showPlaylist() {
        guard window.attachedSheet == nil, trackingMenu == nil else { return }
        if session.panel != nil { session.panel = nil }
        let topRight = NSPoint(x: window.frame.maxX - 8, y: window.frame.maxY - 8)
        let point = NSPoint(x: max(window.frame.minX, topRight.x - playlistMenu.size.width), y: topRight.y)
        let selected = playlistMenu.items.first { ($0.representedObject as? UUID) == session.selection }
        playlistMenu.popUp(positioning: selected, at: point, in: nil)
    }
    @objc private func about() {
        let credits = NSAttributedString(string: "재생 엔진 · mpv / FFmpeg")
        NSApp.orderFrontStandardAboutPanel(options: [.applicationName: Bundle.main.playerDisplayName, .credits: credits])
    }
}

@main
private enum PlayerApp {
    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.setActivationPolicy(.regular)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
