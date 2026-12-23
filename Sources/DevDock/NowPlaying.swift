import AppKit
import Combine
import ImageIO

/// Cover art for the records. Covers arrive at 640 to 1200+ px (1.6 to 6 MB once decoded, for
/// each record that shows one), but the largest label is about 50 pt. Decodes a copy at most
/// 512 px on a side, right away, so the work stays on the calling thread (off the main thread
/// for downloads and the adapter). Any thread.
enum ArtworkDecoder {
    static let maxPixelSize = 512

    static func image(from data: Data) -> NSImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else {
            // A format ImageIO can't thumbnail: let AppKit try.
            return NSImage(data: data)
        }
        return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }
}

/// What's playing right now, from whichever app owns macOS Now Playing.
struct NowPlayingInfo {
    var title: String
    var artist: String
    var album: String
    /// Seconds; 0 when unknown (live streams).
    var duration: TimeInterval
    /// Seconds into the track at `elapsedAt`.
    var elapsed: TimeInterval
    var elapsedAt: Date
    var playbackRate: Double
    var isPlaying: Bool
    /// The app that's playing, e.g. com.spotify.client or com.google.Chrome, or one of
    /// VYNL's own players (`SourceIDs`).
    var sourceBundleID: String
    var artwork: NSImage?
    /// Changes whenever the artwork changes, so views can skip redundant image work.
    var artworkKey: Int

    func currentElapsed(at date: Date = Date()) -> TimeInterval {
        var seconds = elapsed
        if isPlaying {
            seconds += date.timeIntervalSince(elapsedAt) * (playbackRate > 0 ? playbackRate : 1)
        }
        if duration > 0 {
            seconds = min(seconds, duration)
        }
        return max(seconds, 0)
    }

    /// Whether the player would look the same showing either: same song, state, source and
    /// artwork, with positions less than a second apart.
    func isSameDisplay(as other: NowPlayingInfo, at date: Date = Date()) -> Bool {
        title == other.title
            && artist == other.artist
            && album == other.album
            && duration == other.duration
            && isPlaying == other.isPlaying
            && sourceBundleID == other.sourceBundleID
            && artworkKey == other.artworkKey
            && abs(currentElapsed(at: date) - other.currentElapsed(at: date)) < 1.0
    }
}

/// Commands for playback VYNL runs itself (the SoundCloud player and its web players).
enum InternalCommand {
    case togglePlayPause, nextTrack, previousTrack, seek(TimeInterval)
}

/// Which app Now Playing follows. Auto shows whatever macOS says is playing; the others stick
/// to one app's song and controls even when something else is also playing.
enum PlayerSource: String, CaseIterable, Identifiable {
    case auto, spotify, soundCloud, appleMusic

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: return "Auto"
        case .spotify: return "Spotify"
        case .soundCloud: return "SoundCloud"
        case .appleMusic: return "Apple Music"
        }
    }

    /// The desktop app to open when it isn't running.
    var appBundleID: String? {
        switch self {
        case .spotify: return SpotifyBridge.bundleID
        case .appleMusic: return MusicAppBridge.bundleID
        case .auto, .soundCloud: return nil
        }
    }
}

enum SourceIDs {
    /// VYNL's own SoundCloud player (native search with API keys).
    static let soundCloudPlayer = "vynl.soundcloud"
    /// soundcloud.com in VYNL's Music tab.
    static let soundCloudWeb = "vynl.soundcloud.web"
    /// Spotify's web player in VYNL's Music tab.
    static let spotifyWeb = "vynl.spotify.web"
    /// VYNL's own bundle ID. Its web players report to Now Playing under it.
    static var devDock: String? { Bundle.main.bundleIdentifier }

    /// Audio VYNL plays itself.
    static func isDevDock(_ bundleID: String) -> Bool {
        bundleID == soundCloudPlayer || bundleID == soundCloudWeb || bundleID == spotifyWeb
            || (devDock != nil && bundleID == devDock)
    }

    /// The service behind a source, for following and labeling.
    static func service(of bundleID: String) -> PlayerSource? {
        switch bundleID {
        case SpotifyBridge.bundleID, spotifyWeb: return .spotify
        case MusicAppBridge.bundleID: return .appleMusic
        case soundCloudPlayer, soundCloudWeb: return .soundCloud
        default: return devDock == bundleID ? .soundCloud : nil
        }
    }
}

/// Names and icons for the source tag.
@MainActor
enum MediaSource {
    private static let knownNames: [String: String] = [
        "com.spotify.client": "Spotify",
        "com.apple.Music": "Apple Music",
        "com.apple.podcasts": "Podcasts",
        "com.apple.TV": "TV",
        "com.apple.Safari": "Safari",
        "com.google.Chrome": "Chrome",
        "company.thebrowser.Browser": "Arc",
        "com.brave.Browser": "Brave",
        "org.mozilla.firefox": "Firefox",
        "com.microsoft.edgemac": "Edge",
        "com.operasoftware.Opera": "Opera",
    ]

    private static let browsers: Set<String> = [
        "com.apple.Safari", "com.google.Chrome", "company.thebrowser.Browser",
        "com.brave.Browser", "org.mozilla.firefox", "com.microsoft.edgemac", "com.operasoftware.Opera",
    ]

    static func displayName(for bundleID: String) -> String {
        if SourceIDs.isDevDock(bundleID) {
            return SourceIDs.service(of: bundleID) == .spotify ? "Spotify" : "SoundCloud"
        }
        if let name = knownNames[bundleID] {
            return name
        }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            return url.deletingPathExtension().lastPathComponent
        }
        return bundleID.isEmpty ? "Unknown" : bundleID
    }

    static func symbol(for bundleID: String) -> String {
        switch SourceIDs.service(of: bundleID) {
        case .spotify: return "dot.radiowaves.left.and.right"
        case .soundCloud: return "cloud.fill"
        case .appleMusic: return "music.note"
        case .auto, nil: return browsers.contains(bundleID) ? "globe" : "music.note"
        }
    }
}

/// Merges the ways VYNL learns what's playing:
/// 1. mediaremote-adapter, which sees whichever player macOS considers current (Spotify,
///    SoundCloud in a browser, Apple Music, YouTube) and can control it.
/// 2. Spotify's and Music's AppleScript, polled while VYNL follows that app (and Spotify's when
///    the adapter isn't bundled).
/// 3. VYNL's own SoundCloud player ("internal"), which reports exact state itself.
/// `followed` picks which of these the player shows; controls go to whichever app that is.
/// Main thread only.
final class NowPlayingService: ObservableObject {
    enum Backend {
        case starting, adapter, spotify
    }

    @Published private(set) var info: NowPlayingInfo?
    @Published private(set) var backend: Backend = .starting
    /// Which app to follow (Settings, or the source tag's menu). Saved.
    @Published var followed: PlayerSource {
        didSet {
            UserDefaults.standard.set(followed.rawValue, forKey: Self.followedKey)
            updateBridges()
            refresh()
        }
    }

    /// Routes controls to VYNL's SoundCloud player while it's the one showing (set by PlayerStore).
    var onInternalCommand: ((InternalCommand) -> Void)?
    /// Controls for VYNL's own web players when macOS isn't routing commands to them (set by PlayerStore).
    var onWebCommand: ((PlayerSource, InternalCommand) -> Void)?
    /// Called when macOS reports audio from VYNL itself, so PlayerStore can work out which of its
    /// web players it is and set `ownWebSource`.
    var onOwnWebAudio: (() -> Void)?
    /// Which of VYNL's web players is making the sound VYNL reports: Spotify or SoundCloud.
    var ownWebSource: PlayerSource = .soundCloud {
        didSet {
            if ownWebSource != oldValue {
                refresh()
            }
        }
    }

    /// Whether any source really reports playback: the adapter, VYNL's SoundCloud player or the
    /// Spotify and Music bridges. Only real reports count, not the instant flip after a button
    /// press, and not just the followed app. The EQ watchdog reads this.
    var isAnythingPlaying: Bool {
        (externalRaw?.isPlaying ?? false)
            || (internalInfo?.isPlaying ?? false)
            || (spotifyInfo?.isPlaying ?? false)
            || (musicInfo?.isPlaying ?? false)
    }

    private static let followedKey = "followedSource"
    /// How long a play/pause flip shows before the player confirms it.
    private static let optimisticWindow: TimeInterval = 1.5
    private static let firstAdapterRetryDelay: TimeInterval = 2
    private static let maxAdapterRetryDelay: TimeInterval = 300

    private let adapter = MediaRemoteAdapter()
    private let spotify = SpotifyBridge()
    private let music = MusicAppBridge()
    /// The adapter's last real report (or Spotify's, in fallback mode).
    private var externalRaw: NowPlayingInfo?
    /// A play/pause flip shown right away after the button, until the adapter reports or it expires.
    private var optimisticPlaying: (value: Bool, until: Date)?
    private var optimisticExpiry: DispatchWorkItem?
    private var internalInfo: NowPlayingInfo?
    /// When VYNL's SoundCloud player last played or changed songs.
    private var internalUpdatedAt: Date?
    /// From the bridges, while following those apps.
    private var spotifyInfo: NowPlayingInfo?
    private var musicInfo: NowPlayingInfo?
    /// The last SoundCloud song seen, for following SoundCloud while something else plays, and
    /// when it was last seen playing (or changing).
    private var lastSoundCloudInfo: NowPlayingInfo?
    private var lastSoundCloudSeenAt: Date?
    /// The same for Spotify's web player in VYNL, for following Spotify.
    private var lastSpotifyWebInfo: NowPlayingInfo?
    private var lastSpotifyWebSeenAt: Date?
    /// In Spotify fallback mode, the adapter is tried again after this long (doubling each time).
    private var adapterRetryDelay = NowPlayingService.firstAdapterRetryDelay
    private var adapterRetry: DispatchWorkItem?
    private var wakeObserver: NSObjectProtocol?

    init() {
        followed = UserDefaults.standard.string(forKey: Self.followedKey).flatMap(PlayerSource.init(rawValue:)) ?? .auto
    }

    func start() {
        spotify.onUpdate = { [weak self] info in
            guard let self else { return }
            self.spotifyInfo = info
            if self.backend == .spotify {
                self.externalRaw = info
            }
            self.refresh()
        }
        music.onUpdate = { [weak self] info in
            self?.musicInfo = info
            self?.refresh()
        }
        updateBridges()
        guard adapter.isInstalled else {
            useSpotifyFallback()
            return
        }
        adapter.onUpdate = { [weak self] info in
            self?.adapterReported(info)
        }
        adapter.onFailure = { [weak self] in
            self?.adapterFailed()
        }
        // After sleep, try the adapter again right away if VYNL fell back to Spotify.
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.retryAdapterNow()
        }
        adapter.start()
    }

    func stop() {
        adapter.stop()
        spotify.stop()
        music.stop()
        adapterRetry?.cancel()
        adapterRetry = nil
        clearOptimistic()
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
    }

    /// VYNL's SoundCloud player reports here.
    func setInternal(_ newInfo: NowPlayingInfo?) {
        if newInfo?.isPlaying == true || newInfo?.title != internalInfo?.title || newInfo?.isPlaying != internalInfo?.isPlaying {
            internalUpdatedAt = Date()
        }
        internalInfo = newInfo
        refresh()
    }

    /// Pauses another app (Spotify, a browser) before VYNL starts a SoundCloud track.
    func pauseExternalPlayback() {
        guard let external = externalRaw, external.isPlaying, !SourceIDs.isDevDock(external.sourceBundleID) else { return }
        if usesAdapter {
            adapter.send(.pause)
        } else {
            spotify.pause()
        }
    }

    /// Opens the followed app when nothing is playing in it.
    func openFollowedApp() {
        guard let bundleID = followed.appBundleID,
              let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
        else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }

    // MARK: - Controls

    func togglePlayPause() {
        switch target {
        case .internalPlayer:
            onInternalCommand?(.togglePlayPause)
        case .adapter:
            if let current = external {
                // Flip right away so the record and button respond before the player confirms.
                showOptimistic(playing: !current.isPlaying)
            }
            adapter.send(.togglePlayPause)
        case .spotifyApp:
            spotify.playPause()
        case .musicApp:
            music.playPause()
        case .web(let service):
            onWebCommand?(service, .togglePlayPause)
        case .none:
            // Following an app with nothing loaded: ask it to play.
            switch followed {
            case .spotify: spotify.playPause()
            case .appleMusic: music.playPause()
            case .auto, .soundCloud: break
            }
        }
    }

    func nextTrack() {
        switch target {
        case .internalPlayer: onInternalCommand?(.nextTrack)
        case .adapter: adapter.send(.nextTrack)
        case .spotifyApp: spotify.nextTrack()
        case .musicApp: music.nextTrack()
        case .web(let service): onWebCommand?(service, .nextTrack)
        case .none: break
        }
    }

    func previousTrack() {
        switch target {
        case .internalPlayer: onInternalCommand?(.previousTrack)
        case .adapter: adapter.send(.previousTrack)
        case .spotifyApp: spotify.previousTrack()
        case .musicApp: music.previousTrack()
        case .web(let service): onWebCommand?(service, .previousTrack)
        case .none: break
        }
    }

    func seek(to seconds: TimeInterval) {
        switch target {
        case .internalPlayer:
            onInternalCommand?(.seek(seconds))
        case .adapter:
            if var current = externalRaw {
                current.elapsed = seconds
                current.elapsedAt = Date()
                externalRaw = current
                refresh()
            }
            adapter.seek(to: seconds)
        case .spotifyApp:
            spotify.seek(to: seconds)
        case .musicApp:
            music.seek(to: seconds)
        case .web(let service):
            onWebCommand?(service, .seek(seconds))
        case .none:
            break
        }
    }

    // MARK: - Private

    /// Where commands for the song on show go.
    private enum Target {
        case internalPlayer, adapter, spotifyApp, musicApp, web(PlayerSource), none
    }

    private var target: Target {
        guard let info else { return .none }
        if info.sourceBundleID == SourceIDs.soundCloudPlayer {
            return .internalPlayer
        }
        // macOS sends commands to its current player, which is the adapter's report.
        if usesAdapter, let external, external.sourceBundleID == info.sourceBundleID {
            return .adapter
        }
        switch info.sourceBundleID {
        case SpotifyBridge.bundleID: return .spotifyApp
        case MusicAppBridge.bundleID: return .musicApp
        case SourceIDs.spotifyWeb: return .web(.spotify)
        case SourceIDs.soundCloudWeb: return .web(.soundCloud)
        default: return usesAdapter ? .adapter : .spotifyApp
        }
    }

    private var usesAdapter: Bool {
        backend != .spotify && adapter.isInstalled
    }

    /// The adapter's report, with VYNL's own web audio labeled as Spotify or SoundCloud, and a
    /// play/pause flip from the button shown until the player confirms it.
    private var external: NowPlayingInfo? {
        guard var info = externalRaw else { return nil }
        if info.sourceBundleID == SourceIDs.devDock {
            if let internalInfo, internalInfo.title == info.title {
                // VYNL's own SoundCloud widget, not one of the sites: don't let a stale
                // ownWebSource label it Spotify (it would then count as Spotify's web song).
                info.sourceBundleID = SourceIDs.soundCloudPlayer
            } else {
                info.sourceBundleID = ownWebSource == .spotify ? SourceIDs.spotifyWeb : SourceIDs.soundCloudWeb
            }
        }
        if let optimistic = optimisticPlaying, optimistic.until > Date(), optimistic.value != info.isPlaying {
            let flippedAt = optimistic.until.addingTimeInterval(-Self.optimisticWindow)
            info.elapsed = info.currentElapsed(at: flippedAt)
            info.elapsedAt = flippedAt
            info.isPlaying = optimistic.value
        }
        return info
    }

    /// In Auto, the SoundCloud player wins while it's playing or when nothing else is.
    private var showsInternal: Bool {
        guard let internalInfo else { return false }
        guard let external = externalRaw else { return true }
        return internalInfo.isPlaying || !external.isPlaying
    }

    private func refresh() {
        let now = Date()
        let external = self.external
        if let external {
            if SourceIDs.service(of: external.sourceBundleID) == .soundCloud {
                if external.isPlaying || lastSoundCloudSeenAt == nil || external.title != lastSoundCloudInfo?.title {
                    lastSoundCloudSeenAt = now
                }
                lastSoundCloudInfo = external
            } else if external.sourceBundleID == SourceIDs.spotifyWeb {
                if external.isPlaying || lastSpotifyWebSeenAt == nil || external.title != lastSpotifyWebInfo?.title {
                    lastSpotifyWebSeenAt = now
                }
                lastSpotifyWebInfo = external
            }
        }
        let newInfo: NowPlayingInfo?
        switch followed {
        case .auto:
            newInfo = showsInternal ? internalInfo : external
        case .spotify:
            // Something else took over macOS Now Playing: show VYNL's Spotify web song, paused.
            newInfo = Self.matching(external, .spotify)
                ?? spotifyInfo
                ?? lastSpotifyWebInfo.map { Self.paused($0, seenAt: lastSpotifyWebSeenAt ?? now) }
        case .appleMusic:
            newInfo = Self.matching(external, .appleMusic) ?? musicInfo
        case .soundCloud:
            if let internalInfo, internalInfo.isPlaying {
                newInfo = internalInfo
            } else if let current = Self.matching(external, .soundCloud) {
                newInfo = current
            } else {
                // Something else took over macOS Now Playing: show whichever SoundCloud song was
                // more recent, VYNL's player's or the last one seen elsewhere, paused.
                let last = lastSoundCloudInfo.map { Self.paused($0, seenAt: lastSoundCloudSeenAt ?? now) }
                if let internalInfo, let last {
                    let internalIsNewer = (internalUpdatedAt ?? .distantPast) >= (lastSoundCloudSeenAt ?? .distantPast)
                    newInfo = internalIsNewer ? internalInfo : last
                } else {
                    newInfo = internalInfo ?? last
                }
            }
        }
        // Bridges poll every second; only publish when something on screen would change.
        if !Self.sameDisplay(info, newInfo, at: now) {
            info = newInfo
        }
    }

    private static func sameDisplay(_ old: NowPlayingInfo?, _ new: NowPlayingInfo?, at date: Date) -> Bool {
        switch (old, new) {
        case (nil, nil): return true
        case let (old?, new?): return old.isSameDisplay(as: new, at: date)
        default: return false
        }
    }

    private static func matching(_ info: NowPlayingInfo?, _ service: PlayerSource) -> NowPlayingInfo? {
        guard let info, SourceIDs.service(of: info.sourceBundleID) == service else { return nil }
        return info
    }

    /// A song last seen at `seenAt`, frozen there and paused.
    private static func paused(_ info: NowPlayingInfo, seenAt: Date) -> NowPlayingInfo {
        var paused = info
        paused.elapsed = info.currentElapsed(at: seenAt)
        paused.elapsedAt = seenAt
        paused.isPlaying = false
        return paused
    }

    /// Shows `playing` for a moment after the play/pause button, before the player confirms it.
    private func showOptimistic(playing: Bool) {
        optimisticExpiry?.cancel()
        optimisticPlaying = (playing, Date().addingTimeInterval(Self.optimisticWindow))
        let expiry = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.optimisticPlaying = nil
            self.optimisticExpiry = nil
            self.refresh()
        }
        optimisticExpiry = expiry
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.optimisticWindow, execute: expiry)
        refresh()
    }

    private func clearOptimistic() {
        optimisticExpiry?.cancel()
        optimisticExpiry = nil
        optimisticPlaying = nil
    }

    private func adapterReported(_ info: NowPlayingInfo?) {
        if backend != .adapter {
            // The first message (even "nothing playing") means the adapter works.
            if backend == .spotify {
                NSLog("VYNL: mediaremote-adapter is working again.")
            }
            backend = .adapter
            adapterRetry?.cancel()
            adapterRetry = nil
            adapterRetryDelay = Self.firstAdapterRetryDelay
            updateBridges()
        }
        // Compare against the last real report, not the optimistic flip.
        let changedTrack = info?.title != externalRaw?.title || info?.isPlaying != externalRaw?.isPlaying
        externalRaw = info
        clearOptimistic()
        if let info, info.sourceBundleID == SourceIDs.devDock, changedTrack {
            onOwnWebAudio?()
        }
        refresh()
    }

    private func adapterFailed() {
        if backend == .spotify {
            // A retry didn't work: back off and try again later.
            adapter.stop()
            scheduleAdapterRetry()
        } else {
            useSpotifyFallback()
        }
    }

    /// Tries the adapter again after 2, 4, 8 … seconds, at most 5 minutes apart.
    private func scheduleAdapterRetry() {
        guard adapter.isInstalled else { return }
        adapterRetry?.cancel()
        let delay = adapterRetryDelay
        adapterRetryDelay = min(delay * 2, Self.maxAdapterRetryDelay)
        let retry = DispatchWorkItem { [weak self] in
            guard let self, self.backend == .spotify else { return }
            self.adapterRetry = nil
            self.adapter.restart()
        }
        adapterRetry = retry
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: retry)
    }

    private func retryAdapterNow() {
        guard backend == .spotify, adapter.isInstalled else { return }
        adapterRetry?.cancel()
        adapterRetry = nil
        adapter.restart()
    }

    /// Polls Spotify while following it (or as the fallback) and Music while following it.
    private func updateBridges() {
        if backend == .spotify || followed == .spotify {
            spotify.start()
        } else {
            spotify.stop()
            spotifyInfo = nil
        }
        if followed == .appleMusic {
            music.start()
        } else {
            music.stop()
            musicInfo = nil
        }
    }

    private func useSpotifyFallback() {
        guard backend != .spotify else { return }
        NSLog("VYNL: mediaremote-adapter unavailable; showing Spotify only.")
        adapter.stop()
        backend = .spotify
        externalRaw = nil
        clearOptimistic()
        updateBridges()
        refresh()
        scheduleAdapterRetry()
    }
}
