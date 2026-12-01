// xcrun swiftc -parse-as-library Sources/WindowSizing.swift Tests/PlaybackControlLayoutTests.swift -o /tmp/julplayer-layout-tests && /tmp/julplayer-layout-tests
import AppKit

@main
enum PlaybackControlLayoutTests {
    static func rowWidth(_ items: [PlaybackControlLayout.Item]) -> CGFloat {
        items.reduce(CGFloat.zero) { $0 + $1.width } + CGFloat(max(0, items.count - 1)) * PlaybackControlLayout.spacing
    }

    static func main() {
        let video = CGSize(width: 800, height: 480)
        let screen = CGSize(width: 2560, height: 1440)
        let shortcuts: [(String, UInt16, NSEvent.ModifierFlags, CGFloat)] = [
            ("`", 50, [], 0.5), ("₩", 50, [], 0.5), ("~", 50, .shift, 0.5), ("₩", 93, [], 0.5),
            ("1", 18, [], 1), ("2", 19, [], 1.5), ("3", 20, [], 2), ("4", 21, [], 3)
        ]
        for (key, code, modifiers, scale) in shortcuts {
            guard let preset = WindowSizePreset.shortcut(key: key, keyCode: code, modifiers: modifiers),
                  let size = PlayerWindowLayout.dimensions(for: preset, videoPixels: video, backingScale: 2,
                                                           available: screen) else { preconditionFailure(key) }
            let expected = CGSize(width: video.width * scale / 2, height: video.height * scale / 2)
            precondition((size.smallPicture ?? size.content) == expected)
        }
        precondition(WindowSizePreset.shortcut(key: "`", keyCode: 50, modifiers: .command) == nil)
        precondition(WindowSizePreset.shortcut(key: "!", keyCode: 18, modifiers: .shift) == nil)
        precondition(WindowSizePreset.shortcut(key: "", keyCode: 0, modifiers: []) == nil)

        for hdr in [false, true] {
            let wide = PlaybackControlLayout(width: 960, sourceIsHDR: hdr)
            let medium = PlaybackControlLayout(width: 550, sourceIsHDR: hdr)
            let compact = PlaybackControlLayout(width: 430, sourceIsHDR: hdr)
            let expected: [PlaybackControlLayout.Item] = [.audio, .subtitles]
            precondition(wide.leadingSpan == wide.trailingSpan)
            let fullTransport: [PlaybackControlLayout.Item] = [.previous, .back60, .back10, .play, .ahead10, .ahead60, .next]
            precondition(wide.transport == fullTransport && medium.transport == fullTransport)
            precondition(compact.transport == [.previous, .back10, .play, .ahead10, .next] && compact.sound == [.mute, .volume])
            for layout in [wide, medium, compact] {
                precondition(layout.options == (hdr ? [.brightness] : []) + expected)
            }

            let minimum = PlaybackControlLayout(width: PlayerWindowLayout.minimumContent.width, sourceIsHDR: hdr)
            precondition(minimum.transport == [.play] && minimum.leadingSpan == minimum.trailingSpan)
            precondition(minimum.sound.isEmpty && minimum.options.isEmpty)

            for width in 282...1280 {
                let layout = PlaybackControlLayout(width: CGFloat(width), sourceIsHDR: hdr)
                let options = layout.options
                precondition(layout.transport.contains(.back10) && layout.transport.contains(.ahead10))
                precondition(layout.transport.contains(.back60) == layout.transport.contains(.ahead60))
                if layout.transport.contains(.back60) {
                    precondition(layout.transport == fullTransport && layout.sound == [.mute, .volume])
                    precondition(options == (hdr ? [.brightness] : []) + expected)
                }
                let available = CGFloat(width) - 2 * PlaybackControlLayout.inset
                let gap = PlaybackControlLayout.sectionGap
                let soundSpan = layout.sound.isEmpty ? 0 : rowWidth(layout.sound) + gap
                let optionsSpan = options.isEmpty ? 0 : rowWidth(options) + gap
                precondition(layout.leadingSpan >= soundSpan && layout.trailingSpan >= optionsSpan)
                precondition(available - layout.leadingSpan - layout.trailingSpan == rowWidth(layout.transport))
            }
        }
        print("Playback control layout tests passed.")
    }
}
