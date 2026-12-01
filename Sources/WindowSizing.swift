import AppKit

enum WindowSizePreset: String, CaseIterable {
    case minimum = "", half = "`", actual = "1", oneAndAHalf = "2", double = "3", triple = "4"

    var scale: CGFloat? {
        switch self {
        case .minimum: return nil
        case .half: return 0.5
        case .actual: return 1
        case .oneAndAHalf: return 1.5
        case .double: return 2
        case .triple: return 3
        }
    }

    var menuTitle: String {
        guard let scale else { return "최소 창 크기" }
        return "영상 크기 \(Int(scale * 100))%"
    }

    static func shortcut(key: String, keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> Self? {
        guard modifiers.isEmpty || modifiers == .shift else { return nil }
        // The key below Escape can send a grave accent, won sign or tilde depending on the input source.
        if keyCode == 50 || ["`", "₩", "￦", "~"].contains(key) { return .half }
        guard modifiers.isEmpty, !key.isEmpty else { return nil }
        return Self(rawValue: key)
    }
}

enum PlayerWindowLayout {
    static let minimumContent = CGSize(width: 280, height: 158)
    static func dimensions(for preset: WindowSizePreset, videoPixels: CGSize?, backingScale: CGFloat,
                           available: CGSize) -> (content: CGSize, smallPicture: CGSize?)? {
        guard let scale = preset.scale else { return (minimumContent, nil) }
        guard let videoPixels, videoPixels.width > 0, videoPixels.height > 0, backingScale > 0 else { return nil }
        let pointsPerPixel = min(scale / backingScale,
                                 available.width / videoPixels.width,
                                 available.height / videoPixels.height)
        let picture = CGSize(width: videoPixels.width * pointsPerPixel, height: videoPixels.height * pointsPerPixel)
        let content = CGSize(width: max(minimumContent.width, picture.width),
                             height: max(minimumContent.height, picture.height))
        let needsMatte = picture.width < minimumContent.width && picture.height < minimumContent.height
        return (content, needsMatte ? picture : nil)
    }

    static func frame(of size: CGSize, centeredAt center: CGPoint, within screen: CGRect) -> CGRect {
        let width = min(size.width, screen.width)
        let height = min(size.height, screen.height)
        let x = min(max(screen.minX, center.x - width / 2), screen.maxX - width)
        let y = min(max(screen.minY, center.y - height / 2), screen.maxY - height)
        return CGRect(x: x, y: y, width: width, height: height)
    }
}

struct PlaybackControlLayout: Equatable {
    enum Item: Hashable {
        case previous, back60, back10, play, ahead10, ahead60, next, mute, volume, brightness, audio, subtitles

        var width: CGFloat {
            switch self {
            case .play: return 36
            case .back60, .back10, .ahead10, .ahead60: return 42
            case .brightness: return 50
            case .volume: return 52
            default: return PlaybackControlLayout.iconWidth
            }
        }
    }

    static let inset: CGFloat = 8
    static let iconWidth: CGFloat = 29
    static let spacing: CGFloat = 3
    static let sectionGap: CGFloat = 8
    static let barHeight: CGFloat = 68
    private static let sections: [[Item]] = [
        [.mute, .volume],
        [.previous, .back60, .back10, .play, .ahead10, .ahead60, .next],
        [.brightness, .audio, .subtitles]
    ]
    private static let priorities: [[Item]] = [
        [.back10, .ahead10], [.brightness], [.previous, .next], [.mute], [.subtitles],
        [.audio], [.volume], [.back60, .ahead60]
    ]

    let sound, transport, options: [Item]
    let leadingSpan, trailingSpan: CGFloat

    private static func rowWidth(_ group: [Item]) -> CGFloat {
        group.reduce(0) { $0 + $1.width } + spacing * CGFloat(max(0, group.count - 1))
    }

    private static func footerWidth(for items: Set<Item>) -> CGFloat {
        let widths = sections.map { rowWidth($0.filter(items.contains)) }.filter { $0 > 0 }
        return widths.reduce(0, +) + sectionGap * CGFloat(max(0, widths.count - 1))
    }

    init(width: CGFloat, sourceIsHDR: Bool) {
        let available = max(0, width - 2 * Self.inset)
        let items = Set(Self.sections.joined().filter { sourceIsHDR || $0 != .brightness })
        var visible: Set<Item> = [.play]
        if width > PlayerWindowLayout.minimumContent.width + 1 {
            for group in Self.priorities {
                guard group.allSatisfy(items.contains) else { continue }
                let candidate = visible.union(group)
                if Self.footerWidth(for: candidate) <= available {
                    visible = candidate
                }
            }
        }
        sound = Self.sections[0].filter(visible.contains)
        transport = Self.sections[1].filter(visible.contains)
        options = Self.sections[2].filter(visible.contains)
        let soundWidth = sound.isEmpty ? 0 : Self.rowWidth(sound) + Self.sectionGap
        let optionsWidth = options.isEmpty ? 0 : Self.rowWidth(options) + Self.sectionGap
        let sides = max(0, available - Self.rowWidth(transport))
        leadingSpan = min(max(sides / 2, soundWidth), max(0, sides - optionsWidth))
        trailingSpan = sides - leadingSpan
    }
}

struct VideoWindowDrag {
    private enum Edge { case side, topOrBottom, corner }
    private let edge: Edge
    private let initialContent: CGSize
    private let aspect: CGFloat

    init?(video: CGSize?, content: CGSize, frame: CGRect, pointer: CGPoint) {
        guard let video, video.width > 0, video.height > 0 else { return nil }
        aspect = video.width / video.height
        initialContent = content
        let onSide = min(abs(pointer.x - frame.minX), abs(pointer.x - frame.maxX)) <= 12
        let onEnd = min(abs(pointer.y - frame.minY), abs(pointer.y - frame.maxY)) <= 12
        if onSide && !onEnd { edge = .side }
        else if onEnd && !onSide { edge = .topOrBottom }
        else { edge = .corner }
    }

    func contentSize(proposed: CGSize, available: CGSize) -> CGSize {
        let widthDriven: Bool
        switch edge {
        case .side: widthDriven = true
        case .topOrBottom: widthDriven = false
        case .corner:
            widthDriven = abs(proposed.width - initialContent.width) >= abs(proposed.height - initialContent.height) * aspect
        }

        let minimum = PlayerWindowLayout.minimumContent
        let minimumPictureWidth = max(minimum.width, minimum.height * aspect)
        let targetWidth = widthDriven ? proposed.width : proposed.height * aspect
        let maximumPictureWidth = min(available.width, available.height * aspect)
        let pictureWidth = min(maximumPictureWidth, max(minimumPictureWidth, targetWidth))
        return CGSize(width: min(available.width, max(minimum.width, pictureWidth)),
                      height: min(available.height, max(minimum.height, pictureWidth / aspect)))
    }
}
