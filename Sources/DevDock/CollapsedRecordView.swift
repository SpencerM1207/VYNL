import SwiftUI

/// The collapsed state: a small spinning record with a progress ring around it.
struct CollapsedRecordView: View {
    @ObservedObject var nowPlaying: NowPlayingService
    @ObservedObject var appearance: AppearanceSettings
    /// The record's panel is ordered out while the player is expanded.
    @ObservedObject var dock: DockModel
    @Environment(\.theme) private var theme

    var body: some View {
        let info = nowPlaying.info
        ZStack {
            // A faint backdrop so the record reads on any wallpaper. In clear mode it's invisible
            // but still there, so clicks between the ring and the record don't fall through.
            Circle()
                .fill(appearance.clearBackground ? Color.black.opacity(0.02) : theme.background.opacity(0.45))
            ProgressRing(info: info, isVisible: !dock.isExpanded)
                .padding(1)
            RecordView(
                artwork: info?.artwork,
                artworkKey: info?.artworkKey ?? -1,
                isSpinning: info?.isPlaying ?? false,
                look: theme.recordLook,
                songID: songIdentity(info)
            )
            .padding(5)
            .opacity(info == nil ? 0.45 : 1)
        }
        .opacity(appearance.recordOpacity)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Circle())
        .help(info.map { $0.artist.isEmpty ? $0.title : "\($0.title) - \($0.artist)" } ?? "Nothing playing")
    }
}

/// Song progress as a thin glowing ring (or the tuner theme's neon, gradient or tach ring),
/// updated once a second while the song plays and the record is showing.
struct ProgressRing: View {
    @Environment(\.theme) private var theme
    let info: NowPlayingInfo?
    var isVisible = true

    var body: some View {
        let running = isVisible && info?.isPlaying == true
        TimelineView(PlaybackSchedule(interval: 1, isRunning: running)) { context in
            let progress = Self.progress(of: info, at: context.date)
            switch theme.style.progressRing {
            case .thin:
                ZStack {
                    Circle()
                        .stroke(theme.surface(0.08), lineWidth: 2)
                    Circle()
                        .trim(from: 0, to: progress)
                        .stroke(theme.accent, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .shadow(color: theme.accent.opacity(0.6), radius: 3)
                }
            case .neonDouble:
                ZStack {
                    Circle()
                        .inset(by: 3)
                        .stroke(theme.accent2.opacity(0.35), lineWidth: 1)
                    Circle()
                        .stroke(theme.surface(0.08), lineWidth: 2)
                    Circle()
                        .trim(from: 0, to: progress)
                        .stroke(theme.accent, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .shadow(color: theme.glow.opacity(0.9), radius: 4)
                }
            case .gradient:
                ZStack {
                    Circle()
                        .stroke(theme.surface(0.08), lineWidth: 2)
                    Circle()
                        .trim(from: 0, to: progress)
                        .stroke(
                            AngularGradient(colors: theme.meter + [theme.meter.first ?? theme.accent], center: .center),
                            style: StrokeStyle(lineWidth: 2.5, lineCap: .round)
                        )
                        .rotationEffect(.degrees(-90))
                        .shadow(color: theme.glow.opacity(0.6), radius: 3)
                }
            case .tach:
                TachRing(progress: progress)
            }
        }
        // A new timeline whenever that flips, so its date is fresh when it starts again.
        .id(running)
    }

    private static func progress(of info: NowPlayingInfo?, at date: Date) -> CGFloat {
        guard let info, info.duration > 0 else { return 0 }
        return CGFloat(min(max(info.currentElapsed(at: date) / info.duration, 0), 1))
    }
}

/// 24 tachometer ticks around the record, lit up to the song's progress: two paths.
private struct TachRing: View {
    @Environment(\.theme) private var theme
    let progress: CGFloat

    static let ticks = 24

    var body: some View {
        let lit = theme.accent
        let unlit = theme.surface(0.15)
        let glow = theme.glow
        let progress = progress.isFinite ? min(max(progress, 0), 1) : 0
        Canvas { context, size in
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let outer = min(size.width, size.height) / 2 - 0.5
            let inner = outer - 3
            let litCount = Int((progress * CGFloat(Self.ticks)).rounded(.down))
            var on = Path()
            var off = Path()
            for i in 0..<Self.ticks {
                // Clockwise from 12 o'clock.
                let angle = -Double.pi / 2 + Double(i) / Double(Self.ticks) * 2 * Double.pi
                let direction = CGPoint(x: cos(angle), y: sin(angle))
                let start = CGPoint(x: center.x + direction.x * inner, y: center.y + direction.y * inner)
                let end = CGPoint(x: center.x + direction.x * outer, y: center.y + direction.y * outer)
                if i < litCount {
                    on.move(to: start)
                    on.addLine(to: end)
                } else {
                    off.move(to: start)
                    off.addLine(to: end)
                }
            }
            let style = StrokeStyle(lineWidth: 1.5, lineCap: .round)
            context.stroke(off, with: .color(unlit), style: style)
            var glowing = context
            glowing.addFilter(.shadow(color: glow.opacity(0.8), radius: 2.5))
            glowing.stroke(on, with: .color(lit), style: style)
        }
    }
}

/// A periodic schedule that can stand still: while `isRunning` is false it has a single entry,
/// so a paused song or a hidden panel costs no timer wakeups. A paused song's position doesn't
/// depend on the date, so the one entry draws it exactly.
struct PlaybackSchedule: TimelineSchedule {
    let interval: TimeInterval
    let isRunning: Bool

    func entries(from startDate: Date, mode: TimelineScheduleMode) -> Entries {
        Entries(upcoming: startDate, interval: interval, isRunning: isRunning)
    }

    struct Entries: Sequence, IteratorProtocol {
        var upcoming: Date?
        let interval: TimeInterval
        let isRunning: Bool

        mutating func next() -> Date? {
            guard let current = upcoming else { return nil }
            upcoming = isRunning ? current.addingTimeInterval(interval) : nil
            return current
        }
    }
}
