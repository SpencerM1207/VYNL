import AppKit

/// Reads and controls the Spotify desktop app through AppleScript: polled while VYNL follows
/// Spotify, and as the fallback when mediaremote-adapter isn't available. macOS asks once for
/// permission to control Spotify. Polling never launches Spotify.
/// Main thread only. The scripts themselves run on `AppleScriptQueue`, never on main.
final class SpotifyBridge: NSObject {
    static let bundleID = "com.spotify.client"

    var onUpdate: ((NowPlayingInfo?) -> Void)?

    /// True after macOS refused to let VYNL control Spotify (-1743), until a script works again.
    /// VYNL tries again every 30 s, so allowing it in System Settings works without a relaunch.
    var isAutomationBlocked: Bool { deniedAt != nil }

    private static let deniedRetryInterval: TimeInterval = 30
    /// How long polls stay off after Spotify quits or says it stopped.
    private static let quietAfterQuit: TimeInterval = 3
    private static let artworkRetryInterval: TimeInterval = 5

    private static let statusScript = """
    tell application "Spotify"
        set trackState to player state as string
        if trackState is "stopped" then return {"stopped"}
        set t to current track
        return {trackState, name of t, artist of t, album of t, duration of t, player position, artwork url of t}
    end tell
    """

    private var timer: Timer?
    private var pollInFlight = false
    private var lastReportWasNil = false
    private var deniedAt: Date?
    private var terminatedAt: Date?
    private var stoppedNoticeAt: Date?
    /// The artwork on show and the URL it came from (set only after it decoded).
    private var artworkURL: String?
    private var artwork: NSImage?
    private var artworkKey = 0
    /// A download in flight.
    private var pendingArtworkURL: String?
    /// A URL that failed to load, and when to try it again.
    private var failedArtwork: (url: String, retryAt: Date)?

    func start() {
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            self?.poll()
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(spotifyChanged(_:)),
            name: Notification.Name("com.spotify.client.PlaybackStateChanged"),
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(appTerminated(_:)),
            name: NSWorkspace.didTerminateApplicationNotification,
            object: nil
        )
        poll()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        DistributedNotificationCenter.default().removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        lastReportWasNil = false
    }

    func playPause() { run("playpause") }
    func pause() { run("pause") }
    func nextTrack() { run("next track") }
    func previousTrack() { run("previous track") }
    func seek(to seconds: TimeInterval) { run("set player position to \(seconds)") }

    // MARK: - Private

    private struct Status: Sendable {
        let state: String
        let title: String
        let artist: String
        let album: String
        let durationMilliseconds: Double
        let position: Double
        let artworkURL: String?
        /// When the position was read.
        let readAt: Date
    }

    @objc private func spotifyChanged(_ notification: Notification) {
        // Spotify posts "Stopped" as it quits. Asking it anything now could relaunch it.
        if (notification.userInfo?["Player State"] as? String) == "Stopped" {
            stoppedNoticeAt = Date()
            report(nil)
            return
        }
        stoppedNoticeAt = nil
        poll()
    }

    @objc private func appTerminated(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              app.bundleIdentifier == Self.bundleID
        else { return }
        terminatedAt = Date()
        report(nil)
    }

    /// Spotify refused Automation less than 30 s ago.
    private var automationOnHold: Bool {
        guard let deniedAt else { return false }
        return Date().timeIntervalSince(deniedAt) < Self.deniedRetryInterval
    }

    /// Spotify just quit or said it stopped.
    private var isQuiet: Bool {
        let now = Date()
        if let terminatedAt, now.timeIntervalSince(terminatedAt) < Self.quietAfterQuit { return true }
        if let stoppedNoticeAt, now.timeIntervalSince(stoppedNoticeAt) < Self.quietAfterQuit { return true }
        return false
    }

    private func poll() {
        guard timer != nil, !pollInFlight else { return }
        // Never use `tell application` when Spotify is closed: that would launch it.
        guard !isQuiet, !automationOnHold, AppleScriptQueue.isRunning(Self.bundleID) else {
            report(nil)
            return
        }
        pollInFlight = true
        AppleScriptQueue.shared.run(
            Self.statusScript,
            onlyIfRunning: Self.bundleID,
            cache: true,
            parse: Self.parseStatus
        ) { [weak self] result in
            guard let self else { return }
            self.pollInFlight = false
            guard self.timer != nil else { return }
            switch result {
            case .success(let status):
                self.scriptSucceeded()
                guard let status else {
                    self.report(nil)
                    return
                }
                self.loadArtwork(from: status.artworkURL)
                self.report(NowPlayingInfo(
                    title: status.title,
                    artist: status.artist,
                    album: status.album,
                    duration: status.durationMilliseconds / 1000,
                    elapsed: status.position,
                    elapsedAt: status.readAt,
                    playbackRate: 1,
                    isPlaying: status.state == "playing",
                    sourceBundleID: Self.bundleID,
                    artwork: self.artwork,
                    artworkKey: self.artworkKey
                ))
            case .failure(let failure):
                self.scriptFailed(failure)
                self.report(nil)
            }
        }
    }

    /// Runs on the AppleScript queue. nil when Spotify is stopped.
    private static func parseStatus(_ result: NSAppleEventDescriptor) -> Status? {
        // AppleScript lists are 1-based.
        let state = result.atIndex(1)?.stringValue ?? "stopped"
        guard state != "stopped", result.numberOfItems >= 7 else { return nil }
        return Status(
            state: state,
            title: result.atIndex(2)?.stringValue ?? "",
            artist: result.atIndex(3)?.stringValue ?? "",
            album: result.atIndex(4)?.stringValue ?? "",
            durationMilliseconds: result.atIndex(5)?.doubleValue ?? 0,
            position: result.atIndex(6)?.doubleValue ?? 0,
            artworkURL: result.atIndex(7)?.stringValue,
            readAt: Date()
        )
    }

    /// Skips repeated "nothing playing" reports so the service doesn't redo work every second.
    private func report(_ info: NowPlayingInfo?) {
        if info == nil {
            if lastReportWasNil { return }
            lastReportWasNil = true
        } else {
            lastReportWasNil = false
        }
        onUpdate?(info)
    }

    private func scriptSucceeded() {
        deniedAt = nil
    }

    private func scriptFailed(_ failure: AppleScriptQueue.Failure) {
        guard failure.isNotAllowed else { return }
        if deniedAt == nil {
            NSLog("VYNL: not allowed to control Spotify. Enable it in System Settings > Privacy & Security > Automation.")
        }
        deniedAt = Date()
    }

    private func loadArtwork(from urlString: String?) {
        guard let urlString, !urlString.isEmpty, let url = URL(string: urlString) else {
            // No artwork for this track: don't keep showing the last one's.
            pendingArtworkURL = nil
            if artwork != nil || artworkURL != nil {
                artwork = nil
                artworkURL = nil
                artworkKey += 1
            }
            return
        }
        guard urlString != artworkURL, urlString != pendingArtworkURL else { return }
        if let failedArtwork, failedArtwork.url == urlString, Date() < failedArtwork.retryAt { return }
        pendingArtworkURL = urlString
        URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
            let image = data.flatMap { ArtworkDecoder.image(from: $0) }
            DispatchQueue.main.async {
                guard let self, self.pendingArtworkURL == urlString else { return }
                self.pendingArtworkURL = nil
                if let image {
                    self.failedArtwork = nil
                    self.artworkURL = urlString
                    self.artwork = image
                    self.artworkKey += 1
                } else {
                    self.failedArtwork = (urlString, Date().addingTimeInterval(Self.artworkRetryInterval))
                    // The art on show belongs to another track.
                    guard self.artwork != nil || self.artworkURL != nil else { return }
                    self.artwork = nil
                    self.artworkURL = nil
                    self.artworkKey += 1
                }
                self.poll()
            }
        }.resume()
    }

    private func run(_ command: String) {
        guard !automationOnHold, AppleScriptQueue.isRunning(Self.bundleID) else { return }
        AppleScriptQueue.shared.run(
            "tell application \"Spotify\" to \(command)",
            onlyIfRunning: Self.bundleID,
            parse: { _ in () }
        ) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success: self.scriptSucceeded()
            case .failure(let failure): self.scriptFailed(failure)
            }
            self.poll()
        }
    }
}
