import AppKit
import SwiftUI

// Use SwiftUI's property wrapper when building with the standalone Command Line Tools.
typealias ViewState<Value> = SwiftUI.State<Value>
private let amber = Color(red: 1, green: 0.68, blue: 0.45)

private struct HDRButtonBounds: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

struct PlayerView: View {
    @ObservedObject var session: PlayerSession

    var body: some View {
        if #available(macOS 14, *) {
            player.focusEffectDisabled()
        } else {
            player
        }
    }

    private var player: some View {
        GeometryReader { area in
            video
                .ignoresSafeArea(.container, edges: .top)
                .overlay(alignment: .topLeading) {
                    if let notice = session.notice {
                        Text(notice)
                            .font(.system(size: 13, weight: .semibold)).monospacedDigit()
                            .lineLimit(3).truncationMode(.middle)
                            .padding(.horizontal, 9).padding(.vertical, 5)
                            .background(.black.opacity(0.68), in: RoundedRectangle(cornerRadius: 6))
                            .padding(12)
                            .offset(y: session.controlsVisible ? 0 : -area.safeAreaInsets.top)
                            .allowsHitTesting(false)
                            .accessibilityIdentifier("playback-message")
                    }
                }
                .overlay(alignment: .trailing) {
                    if session.playlistVisible {
                        PlaylistOverlay(session: session)
                            .frame(width: min(336, area.size.width * 0.78))
                            .background(PlayerHitArea { session.playlistArea = $0 })
                            .padding(.bottom, session.controlsVisible && session.selection != nil
                                ? PlaybackControlLayout.barHeight : 0)
                    }
                }
                .overlay(alignment: .top) {
                    PanelBackground(atTop: true)
                        .frame(height: area.safeAreaInsets.top)
                        .offset(y: -area.safeAreaInsets.top)
                        .opacity(session.controlsVisible ? 1 : 0)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
        }
        .overlay {
            if let hint = session.dropHint {
                ZStack {
                    Color.black.opacity(0.65)
                    RoundedRectangle(cornerRadius: 14)
                        .strokeBorder(amber, style: StrokeStyle(lineWidth: 2, dash: [7, 5]))
                        .padding(12)
                    Text(hint)
                        .font(.title3.weight(.semibold))
                }
                .allowsHitTesting(false)
            }
        }
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
    }

    private var video: some View {
        GeometryReader { proxy in
            let minimum = PlayerWindowLayout.minimumContent
            let atMinimum = proxy.size.width <= minimum.width + 1 && proxy.size.height <= minimum.height + 1
            let smallPicture = atMinimum ? session.smallPictureSize : nil
            ZStack(alignment: .bottom) {
                ZStack {
                    Color.black
                    VideoWindowGestures(fullScreenOnDoubleClick: session.selection != nil, onClick: session.dismissPlaylist)
                        .accessibilityHidden(true)
                    if session.selection == nil {
                        VStack(spacing: 10) {
                            Button { session.openFiles() } label: {
                                Text("동영상 열기")
                                    .font(.system(size: 13, weight: .semibold))
                                    .padding(.horizontal, 16).frame(height: 36)
                                    .background(.white.opacity(0.12), in: Capsule())
                            }
                            .buttonStyle(.plain).help("동영상 열기 (⌘O)")
                            Text("여기에 동영상을 놓아도 됩니다")
                                .font(.caption).foregroundStyle(.secondary)
                                .allowsHitTesting(false)
                        }
                    } else {
                        if let display = session.engine?.displayLayer {
                            VideoSurface(display: display, videoSize: session.videoDisplaySize)
                                .frame(maxWidth: smallPicture?.width, maxHeight: smallPicture?.height)
                                .allowsHitTesting(false)
                        }
                        if session.pipActive {
                            ZStack {
                                Color.black
                                Label("화면 속 화면에서 재생 중", systemImage: "pip.fill").foregroundStyle(.secondary)
                            }
                            .allowsHitTesting(false)
                        }
                    }
                }
                .frame(width: proxy.size.width, height: proxy.size.height)

                if session.selection != nil {
                    ZStack(alignment: .bottom) {
                        if session.controlsVisible {
                            Controls(session: session, layout: PlaybackControlLayout(width: proxy.size.width, sourceIsHDR: session.sourceIsHDR),
                                     previewHeight: min(90, max(24, proxy.size.height - PlaybackControlLayout.barHeight - 56)))
                                .transition(.identity)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: PlaybackControlLayout.barHeight, alignment: .bottom)
                    .allowsHitTesting(session.controlsVisible)
                    .backgroundPreferenceValue(HDRButtonBounds.self) { bounds in
                        GeometryReader { geometry in
                            let anchor: PopoverAttachmentAnchor = session.panel == .brightness
                                ? bounds.map { .rect(.rect(geometry[$0])) } ?? .point(.top) : .point(.top)
                            Color.clear
                                .allowsHitTesting(false)
                                .popover(item: $session.panel, attachmentAnchor: anchor, arrowEdge: .bottom) { panel in
                                    switch panel {
                                    case .brightness: BrightnessPanel(session: session)
                                    case .stream(let kind): StreamPanel(session: session, kind: kind)
                                    }
                                }
                        }
                    }
                }
            }
            .clipped()
        }
    }
}

private struct VideoWindowGestures: NSViewRepresentable {
    let fullScreenOnDoubleClick: Bool
    var onClick: (() -> Void)?

    func makeNSView(context: Context) -> GestureView { GestureView() }
    func updateNSView(_ view: GestureView, context: Context) {
        view.fullScreenOnDoubleClick = fullScreenOnDoubleClick
        view.onClick = onClick
    }

    final class GestureView: NSView {
        var fullScreenOnDoubleClick = false
        var onClick: (() -> Void)?
        private var press: NSEvent?

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            press = event
        }

        override func mouseDragged(with event: NSEvent) {
            guard let press, let window else { return }
            let start = press.locationInWindow
            let point = event.locationInWindow
            guard hypot(point.x - start.x, point.y - start.y) >= 3 else { return }
            self.press = nil
            // AppKit starts the window drag with the original mouse-down event.
            if !window.styleMask.contains(.fullScreen) { window.performDrag(with: press) }
        }

        override func mouseUp(with event: NSEvent) {
            defer { press = nil }
            guard let press else { return }
            if press.clickCount == 1 { onClick?() }
            else if press.clickCount == 2, fullScreenOnDoubleClick { window?.toggleFullScreen(nil) }
        }
    }
}

private struct PanelBackground: View {
    let atTop: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        if reduceTransparency {
            Color(white: 0.10)
        } else {
            LinearGradient(stops: [
                .init(color: .black.opacity(0.26), location: 0),
                .init(color: .black.opacity(0.50), location: 0.35),
                .init(color: .black.opacity(0.66), location: 1)
            ], startPoint: atTop ? .bottom : .top, endPoint: atTop ? .top : .bottom)
        }
    }
}

private extension View {
    func footerShadow() -> some View {
        shadow(color: .black.opacity(0.82), radius: 1.4, x: 0, y: 0.6)
    }
}

private struct Controls: View {
    @ObservedObject var session: PlayerSession
    let layout: PlaybackControlLayout
    let previewHeight: CGFloat

    private var volumeSymbol: String {
        if session.volume == 0 { return "speaker.slash.fill" }
        return session.volume < 0.5 ? "speaker.wave.1.fill" : "speaker.wave.2.fill"
    }

    var body: some View {
        VStack(spacing: 0) {
            timeline
            HStack(spacing: 0) {
                row(layout.sound).footerShadow()
                    .frame(width: layout.leadingSpan, alignment: .leading)
                row(layout.transport)
                row(layout.options).footerShadow()
                    .frame(width: layout.trailingSpan, alignment: .trailing)
            }
        }
        .padding(.horizontal, PlaybackControlLayout.inset)
        .frame(maxWidth: .infinity)
        .frame(height: PlaybackControlLayout.barHeight)
        .background {
            VideoWindowGestures(fullScreenOnDoubleClick: false).accessibilityHidden(true)
        }
        .background { PanelBackground(atTop: false) }
    }

    private var timeline: some View {
        let elapsed = timecode(session.position)
        let total = session.duration > 0 ? timecode(session.duration) : "––:––"
        return HStack(spacing: 10) {
            timeLabel(elapsed, matching: total, alignment: .trailing)
            PlayerSlider(
                value: session.duration > 0 ? session.position / session.duration : 0,
                tint: .white.opacity(0.55), thumbTint: .white, name: "재생 위치", reading: elapsed,
                trackOpacity: 0.85, trackHeight: 5, activeTrackHeight: 7,
                thumbDiameter: 12, horizontalInset: 8, hitHeight: 32,
                thumbnails: session.thumbnails, duration: session.duration, previewHeight: previewHeight,
                change: { session.seek(to: $0 * session.duration) },
                tracking: { session.scrubbing = $0 }
            )
            .id(session.selection)
            .disabled(session.duration == 0)
            timeLabel(total, matching: elapsed, alignment: .leading)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("전체 시간")
                .accessibilityValue(total)
        }
        .font(.system(size: 11, weight: .medium, design: .monospaced))
        .foregroundStyle(.white.opacity(0.96))
    }

    private func timeLabel(_ value: String, matching other: String, alignment: Alignment) -> some View {
        ZStack(alignment: alignment) {
            Text(verbatim: other).hidden().accessibilityHidden(true)
            Text(verbatim: value).footerShadow()
        }
        .fixedSize()
    }

    private func row(_ items: [PlaybackControlLayout.Item]) -> some View {
        HStack(spacing: PlaybackControlLayout.spacing) {
            ForEach(items, id: \.self) { item in
                control(item).frame(width: item.width)
            }
        }
        .fixedSize()
    }

    @ViewBuilder
    private func control(_ item: PlaybackControlLayout.Item) -> some View {
        switch item {
        case .mute:
            IconControl(volumeSymbol, label: session.volume == 0 ? "음소거 해제" : "음소거", action: session.toggleMute)
        case .volume:
            PlayerSlider(value: session.volume, tint: .white.opacity(0.86), name: "볼륨",
                         reading: "\(session.volumePercent)%", change: session.setVolume,
                         tracking: { session.adjustingVolume = $0 })
        case .brightness:
            Button { session.panel = .brightness } label: {
                HStack(spacing: 3) {
                    Image(systemName: "sun.max")
                    Text("×\(session.videoBrightness)").monospacedDigit()
                }
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(amber)
                .frame(width: item.width, height: 30)
            }
            .buttonStyle(HUDButtonStyle())
            .help("HDR 밝기").accessibilityLabel("HDR 밝기").accessibilityValue("\(session.videoBrightness)배")
            .anchorPreference(key: HDRButtonBounds.self, value: .bounds) { $0 }
            .onDisappear { if session.panel == .brightness { session.panel = nil } }
        case .audio:
            IconControl("waveform", label: "오디오 스트림 및 싱크") { session.panel = .stream(.audio) }
        case .subtitles:
            let on = session.streams.contains { $0.kind == .subtitle && $0.selected }
            IconControl(on ? "captions.bubble.fill" : "captions.bubble", label: "자막 스트림 및 싱크") { session.panel = .stream(.subtitle) }
        case .previous: fileButton(-1)
        case .next: fileButton(1)
        case .back60: seekButton(-60)
        case .back10: seekButton(-10)
        case .ahead10: seekButton(10)
        case .ahead60: seekButton(60)
        case .play:
            let label = session.playing ? "일시 정지" : "재생"
            Button { session.togglePlay() } label: {
                Image(systemName: session.playing ? "pause.fill" : "play.fill")
                    .font(.system(size: 17, weight: .medium))
                    .offset(x: session.playing ? 0 : 1)
                    .foregroundStyle(.white)
                    .frame(width: item.width, height: 34)
            }
            .buttonStyle(HUDButtonStyle()).accessibilityLabel(label).help("\(label) (Space)")
        }
    }

    private func fileButton(_ direction: Int) -> some View {
        let available = session.adjacent(direction) != nil
        return IconControl(direction < 0 ? "backward.end.fill" : "forward.end.fill",
                           label: direction < 0 ? "이전 파일 (⌘←)" : "다음 파일 (⌘→)", size: 14) { session.stepFile(direction) }
            .disabled(!available).opacity(available ? 1 : 0.32)
            .footerShadow()
    }

    private func seekButton(_ seconds: Int) -> some View {
        let backwards = seconds < 0
        let number = abs(seconds)
        let key = (number == 60 ? "⌥" : "") + (backwards ? "←" : "→")
        let label = "\(number)초 \(backwards ? "뒤로" : "앞으로") (\(key))"
        return Button {
            session.skip(by: seconds)
        } label: {
            Group {
                if number == 10 {
                    HalfCircleArrow().scaleEffect(x: backwards ? -1 : 1, y: 1)
                } else {
                    Image(systemName: backwards ? "gobackward" : "goforward")
                        .font(.system(size: 15, weight: .medium))
                }
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, minHeight: 32)
        }
        .buttonStyle(HUDButtonStyle()).help(label).accessibilityLabel(label)
    }
}

private struct HalfCircleArrow: View {
    var body: some View {
        Canvas { context, _ in
            context.translateBy(x: 8.35, y: 8.7)
            context.rotate(by: .degrees(35))
            let radius: CGFloat = 6
            var arc = Path()
            arc.addArc(center: .zero, radius: radius, startAngle: .degrees(90), endAngle: .degrees(270), clockwise: false)
            context.stroke(arc, with: .foreground, style: StrokeStyle(lineWidth: 1.55, lineCap: .round))

            context.translateBy(x: 0, y: -radius)
            var head = Path()
            head.move(to: CGPoint(x: -0.4, y: -2.4))
            head.addLine(to: CGPoint(x: 3.25, y: 0))
            head.addLine(to: CGPoint(x: -0.4, y: 2.4))
            head.closeSubpath()
            context.fill(head, with: .foreground)
        }
        .frame(width: 16, height: 16)
    }
}

private struct IconControl: View {
    let symbol: String
    let label: String
    var size: CGFloat = 16
    let action: () -> Void
    init(_ symbol: String, label: String, size: CGFloat = 16, action: @escaping () -> Void) {
        self.symbol = symbol; self.label = label; self.size = size
        self.action = action
    }
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: size, weight: .medium))
                .foregroundStyle(.white.opacity(0.93))
                .frame(width: PlaybackControlLayout.iconWidth, height: 30)
        }
        .buttonStyle(HUDButtonStyle()).help(label).accessibilityLabel(label)
    }
}

private struct HUDButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        HoverSurface(pressed: configuration.isPressed, content: configuration.label)
    }
    private struct HoverSurface<Content: View>: View {
        let pressed: Bool
        let content: Content
        @ViewState private var hovered = false
        var body: some View {
            content.contentShape(Rectangle())
                .background(.white.opacity(pressed ? 0.19 : hovered ? 0.10 : 0), in: RoundedRectangle(cornerRadius: 6))
                .onHover { hovered = $0 }
        }
    }
}

private struct PlayerSlider: View {
    let value: Double
    let tint: Color
    var thumbTint: Color?
    let name: String
    let reading: String
    var trackOpacity = 1.0
    var trackHeight: CGFloat = 3
    var activeTrackHeight: CGFloat = 4
    var thumbDiameter: CGFloat = 8
    // Keep horizontal seek positions independent of the drawn thumb size.
    var horizontalInset: CGFloat = 5
    var hitHeight: CGFloat = 21
    var thumbnails: TimelineThumbnails?
    var duration = 0.0
    var previewHeight: CGFloat = 90
    let change: (Double) -> Void
    var tracking: (Bool) -> Void = { _ in }
    @ViewState private var hover: Double?
    @ViewState private var dragging = false

    var body: some View {
        GeometryReader { proxy in
            let activeThumbDiameter = thumbDiameter + 2
            let span = max(1, proxy.size.width - 2 * horizontalInset)
            let fraction = min(1, max(0, value))
            let x = horizontalInset + fraction * span
            let y = proxy.size.height / 2
            let prominent = hover != nil || dragging
            let thickness = prominent ? activeTrackHeight : trackHeight
            let diameter = prominent ? activeThumbDiameter : thumbDiameter
            ZStack {
                Capsule().fill(.white.opacity(0.40 * trackOpacity))
                    .frame(width: span, height: thickness)
                    .position(x: horizontalInset + span / 2, y: y)
                Capsule().fill(tint.opacity(trackOpacity))
                    .frame(width: span * fraction, height: thickness)
                    .position(x: horizontalInset + span * fraction / 2, y: y)
                Circle().fill(thumbTint ?? tint).frame(width: diameter, height: diameter)
                    .position(x: x, y: y)
                if let hover, let thumbnails, duration > 0 {
                    SeekPreview(thumbnails: thumbnails, time: hover * duration, x: horizontalInset + hover * span,
                                availableWidth: proxy.size.width, maxImageHeight: previewHeight)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let point): hover = min(1, max(0, (point.x - horizontalInset) / span))
                case .ended: hover = nil
                }
                thumbnails?.hover(at: hover.map { $0 * duration })
            }
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { event in
                    if !dragging { dragging = true; tracking(true) }
                    change(min(1, max(0, (event.location.x - horizontalInset) / span)))
                }
                .onEnded { _ in dragging = false; tracking(false) })
        }
        .frame(height: hitHeight)
        .onDisappear {
            thumbnails?.hover(at: nil)
            if dragging { tracking(false) }
        }
        .accessibilityRepresentation {
            Slider(value: Binding(get: { value }, set: change), in: 0...1) { Text(name) }
                .accessibilityValue(reading)
        }
    }
}

private struct SeekPreview: View {
    @ObservedObject var thumbnails: TimelineThumbnails
    let time: Double
    let x: CGFloat
    let availableWidth: CGFloat
    let maxImageHeight: CGFloat

    var body: some View {
        let image = thumbnails.hoverImage
        let label = timecode(time)
        let scale = image.map { min(min(160, availableWidth) / CGFloat($0.width), maxImageHeight / CGFloat($0.height)) } ?? 0
        let imageWidth = CGFloat(image?.width ?? 0) * scale
        let imageHeight = CGFloat(image?.height ?? 0) * scale
        let width = min(availableWidth, max(imageWidth, CGFloat(label.count) * 7 + 12))
        let center = min(availableWidth - width / 2, max(width / 2, x))
        VStack(spacing: 0) {
            if let image {
                Image(decorative: image, scale: 1).resizable().frame(width: imageWidth, height: imageHeight)
            }
            Text(label).font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(.white).fixedSize().frame(height: 18)
        }
        .frame(width: width)
        .background(Color(white: 0.12))
        .clipShape(RoundedRectangle(cornerRadius: 5))
        .position(x: center, y: -2 - (imageHeight + 18) / 2)
    }
}

struct BrightnessPanel: View {
    @ObservedObject var session: PlayerSession

    var body: some View {
        let range = PlayerSession.brightnessRange
        let selection = Binding(get: { Double(session.videoBrightness) },
                                set: { session.setVideoBrightness(Int($0.rounded())) })
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("영상 밝기").font(.headline)
                Spacer()
                Text("×\(session.videoBrightness)").monospacedDigit().fontWeight(.semibold)
                    .foregroundStyle(amber).accessibilityHidden(true)
            }
            Slider(value: selection, in: Double(range.lowerBound)...Double(range.upperBound), step: 1) {
                Text("영상 밝기")
            }
            .labelsHidden().tint(amber)
            .accessibilityValue("\(session.videoBrightness)배")
            HStack {
                Text("×\(range.lowerBound)")
                Spacer()
                Text("×\(range.upperBound)")
            }
            .font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
        }
        .padding(14).frame(width: 224).preferredColorScheme(.dark)
    }
}

private struct StreamPanel: View {
    @ObservedObject var session: PlayerSession
    let kind: StreamKind
    private var delay: Double { kind == .audio ? session.audioDelay : session.subtitleDelay }
    private var step: Double { kind == .audio ? 0.05 : 0.1 }

    private func adjustDelay(by seconds: Double) {
        guard session.panel == .stream(kind) else { return }
        session.setDelay(kind, seconds: delay + seconds)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(kind == .audio ? "오디오 스트림" : "자막 스트림").font(.headline)
            let rows = session.streams.filter { $0.kind == kind }
            ScrollView {
                VStack(spacing: 1) {
                    ChoiceRow(title: "끔", selected: !rows.contains(where: \.selected)) { session.selectStream(kind, id: -1) }
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                        ChoiceRow(title: "\(index + 1)번 · \(row.title)", selected: row.selected) { session.selectStream(kind, id: row.id) }
                    }
                }
            }.frame(height: min(174, CGFloat(rows.count + 1) * 30))
            if kind == .subtitle {
                Button(action: session.chooseSubtitles) {
                    Text("외부 자막 열기").frame(maxWidth: .infinity)
                }
                Picker("자막 크기", selection: $session.subtitleSize) {
                    ForEach(SubtitleSize.allCases, id: \.self) { size in
                        Text(size.title).tag(size)
                    }
                }.pickerStyle(.menu)
            }
            Divider()
            HStack {
                Text(kind == .audio ? "오디오 싱크" : "자막 싱크").font(.subheadline.weight(.semibold))
                Spacer()
                Button { session.setDelay(kind, seconds: 0) } label: {
                    Image(systemName: "arrow.counterclockwise").frame(width: 16, height: 16)
                }
                .help("싱크 초기화").accessibilityLabel("싱크 초기화")
            }
            HStack {
                SyncStepButton(seconds: -step, adjust: adjustDelay).fixedSize()
                Spacer()
                Text(String(format: kind == .audio ? "%+.2f초" : "%+.1f초", delay)).monospacedDigit()
                Spacer()
                SyncStepButton(seconds: step, adjust: adjustDelay).fixedSize()
            }
        }.buttonStyle(.bordered).padding(13).frame(width: 250).preferredColorScheme(.dark)
    }
}

private struct SyncStepButton: NSViewRepresentable {
    let seconds: Double
    let adjust: (Double) -> Void

    final class Coordinator: NSObject {
        var onPress: (() -> Void)?
        @objc func press() { onPress?() }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(title: "", target: context.coordinator, action: #selector(Coordinator.press))
        button.imagePosition = .imageOnly
        button.setPeriodicDelay(0.35, interval: 0.08)
        button.sendAction(on: [.leftMouseDown, .periodic])
        return button
    }

    func updateNSView(_ button: NSButton, context: Context) {
        context.coordinator.onPress = { adjust(seconds) }
        let symbol = seconds < 0 ? "minus" : "plus"
        let label = "\(abs(seconds))초 \(seconds < 0 ? "앞당기기" : "늦추기")"
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        button.setAccessibilityLabel(label)
        button.toolTip = "\(label) · 길게 눌러 반복"
        button.isEnabled = context.environment.isEnabled
    }

    static func dismantleNSView(_ button: NSButton, coordinator: Coordinator) {
        coordinator.onPress = nil
    }
}

private struct ChoiceRow: View {
    let title: String
    let selected: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack {
                Text(title)
                Spacer()
                if selected { Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(amber) }
            }
            .padding(.horizontal, 8).frame(height: 29)
        }
        .buttonStyle(HUDButtonStyle())
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct PlaylistOverlay: View {
    @ObservedObject var session: PlayerSession
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        Playlist(session: session)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(reduceTransparency ? Color(white: 0.12) : Color.black.opacity(0.60))
            .overlay(alignment: .leading) { Rectangle().fill(.white.opacity(0.16)).frame(width: 1).allowsHitTesting(false) }
    }
}

private struct PlayerHitArea: NSViewRepresentable {
    let attach: (NSView) -> Void
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        attach(view)
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {}
}

private struct Playlist: View {
    @ObservedObject var session: PlayerSession
    private static let rowHeight: CGFloat = 30, spacing: CGFloat = 2, inset: CGFloat = 6

    var body: some View {
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(spacing: Self.spacing) {
                    if session.clips.isEmpty {
                        Text("재생목록이 비어 있습니다.").foregroundStyle(.secondary).padding(.top, 9)
                    }
                    ForEach(session.clips) { clip in
                        let selected = session.selection == clip.id
                        let name = clip.url.lastPathComponent
                        Button {
                            session.dismissPlaylist()
                            if session.selection != clip.id { session.select(clip) }
                        } label: {
                            HStack(spacing: 8) {
                                Text(name).lineLimit(1).truncationMode(.middle)
                                Spacer(minLength: 0)
                                if selected { Image(systemName: "checkmark").foregroundStyle(amber) }
                            }
                            .font(.system(size: 12, weight: selected ? .semibold : .regular))
                            .padding(.horizontal, 9).frame(height: Self.rowHeight)
                            .background(selected ? .white.opacity(0.09) : .clear, in: RoundedRectangle(cornerRadius: 6))
                        }
                        .buttonStyle(HUDButtonStyle()).help(name)
                        .accessibilityLabel(name).accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
                .padding(Self.inset)
            }
            .onAppear { if let id = session.selection { reader.scrollTo(id, anchor: .center) } }
            .onChange(of: session.selection) { id in if let id { reader.scrollTo(id, anchor: .center) } }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .accessibilityLabel("재생목록")
    }
}
