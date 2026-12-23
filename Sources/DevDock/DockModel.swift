import Combine
import Foundation

/// Which tab the full player shows.
enum PanelMode: String {
    case player, music, settings
}

/// Which service the Music tab shows.
enum MusicService: String, CaseIterable, Identifiable {
    case spotify, soundCloud, appleMusic

    var id: String { rawValue }

    var title: String {
        switch self {
        case .spotify: return "Spotify"
        case .soundCloud: return "SoundCloud"
        case .appleMusic: return "Apple Music"
        }
    }
}

/// Which side of the Now Playing tab the lyrics column sits on.
enum LyricsSide: String, CaseIterable {
    case left, right
}

/// Window state shared by both panels and the menu bar item. Main thread only.
/// Deliberately not @MainActor so SwiftUI helpers outside `body` can read it on any SDK.
final class DockModel: ObservableObject {
    /// True while the full player is showing. Also gates the spectrum analyzer.
    @Published var isExpanded = false

    /// Now Playing, Music or Settings. Kept between openings.
    @Published var mode: PanelMode = .player

    /// The service the Music tab shows. Saved.
    @Published var musicService: MusicService {
        didSet { UserDefaults.standard.set(musicService.rawValue, forKey: Keys.musicService) }
    }

    /// Why the player is being held open.
    enum HoldReason: Hashable {
        /// A sign-in popup from one of the web players (the site's name).
        case popup(String)
        /// The Settings eyedropper is sampling a color outside VYNL.
        case eyedropper
    }

    /// Keeps the player open while something VYNL owns is in front of it (a sign-in popup, the
    /// eyedropper). True while any hold is active; change it with setHold and releaseHold.
    @Published private(set) var holdOpen = false

    /// The hold whose release last changed holdOpen to false. Set before holdOpen changes, so
    /// a holdOpen subscriber can see which hold just ended.
    private(set) var lastReleasedHold: HoldReason?

    private var holds: Set<HoldReason> = []
    private var pendingReleases: [HoldReason: DispatchWorkItem] = [:]

    /// Pinned: the player stays open when you click another app.
    @Published var isPinned: Bool {
        didSet { UserDefaults.standard.set(isPinned, forKey: Keys.isPinned) }
    }

    /// The lyrics column beside the Now Playing tab. On by default.
    @Published var showsLyrics: Bool {
        didSet { UserDefaults.standard.set(showsLyrics, forKey: Keys.showsLyrics) }
    }

    /// Right by default.
    @Published var lyricsSide: LyricsSide {
        didSet { UserDefaults.standard.set(lyricsSide.rawValue, forKey: Keys.lyricsSide) }
    }

    /// For songs LRCLIB doesn't have, write down what VYNL hears. On by default.
    @Published var transcribesLyrics: Bool {
        didSet { UserDefaults.standard.set(transcribesLyrics, forKey: Keys.transcribesLyrics) }
    }

    /// On Default (no EQ), animate the spectrum from an unmuted listening tap. Until it's set,
    /// it follows whether system audio permission is known to work, so it never causes a
    /// surprise permission prompt.
    @Published var spectrumInDefault: Bool {
        didSet { UserDefaults.standard.set(spectrumInDefault, forKey: Keys.spectrumInDefault) }
    }

    init() {
        let defaults = UserDefaults.standard
        isPinned = defaults.bool(forKey: Keys.isPinned)
        showsLyrics = defaults.object(forKey: Keys.showsLyrics) as? Bool ?? true
        lyricsSide = defaults.string(forKey: Keys.lyricsSide).flatMap(LyricsSide.init(rawValue:)) ?? .right
        transcribesLyrics = defaults.object(forKey: Keys.transcribesLyrics) as? Bool ?? true
        musicService = defaults.string(forKey: Keys.musicService).flatMap(MusicService.init(rawValue:)) ?? .soundCloud
        spectrumInDefault = defaults.object(forKey: Keys.spectrumInDefault) as? Bool
            ?? defaults.bool(forKey: Keys.eqHasHeardAudio)
    }

    /// Starts or ends one hold. Starting a hold cancels a pending delayed release of it.
    func setHold(_ reason: HoldReason, _ active: Bool) {
        pendingReleases.removeValue(forKey: reason)?.cancel()
        if active {
            holds.insert(reason)
        } else {
            holds.remove(reason)
        }
        updateHoldOpen(releasing: reason)
    }

    /// Ends a hold after a delay, unless setHold(reason, true) comes first.
    func releaseHold(_ reason: HoldReason, after delay: TimeInterval) {
        pendingReleases.removeValue(forKey: reason)?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingReleases.removeValue(forKey: reason)
            self.holds.remove(reason)
            self.updateHoldOpen(releasing: reason)
        }
        pendingReleases[reason] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func updateHoldOpen(releasing reason: HoldReason) {
        let held = !holds.isEmpty
        guard held != holdOpen else { return }
        if !held {
            lastReleasedHold = reason
        }
        holdOpen = held
    }

    private enum Keys {
        static let isPinned = "isPinned"
        static let showsLyrics = "showsLyrics"
        static let lyricsSide = "lyricsSide"
        static let transcribesLyrics = "transcribesLyrics"
        static let musicService = "musicService"
        static let spectrumInDefault = "spectrumInDefault"
        /// Written by EQController once the EQ has heard audio (permission works).
        static let eqHasHeardAudio = "eqHasHeardAudio"
    }
}
