import AppKit

/// Reads and controls Apple's Music app through AppleScript, like SpotifyBridge does for
/// Spotify: what's playing (polled while VYNL follows Apple Music), play/pause/skip/seek, and
/// searching and playing songs in your library. macOS asks once for permission to control Music.
/// Polling never launches Music. Main thread only. The scripts themselves run on
/// `AppleScriptQueue`, never on main.
final class MusicAppBridge: NSObject {
    static let bundleID = "com.apple.Music"

    /// A song in your Music library, from a search.
    struct LibraryTrack: Identifiable, Equatable, Sendable {
        let id: String // persistent ID
        let title: String
        let artist: String
        let album: String
        let duration: TimeInterval
    }

    var onUpdate: ((NowPlayingInfo?) -> Void)?

    /// True after macOS refused to let VYNL control Music (-1743), until a script works again.
    /// VYNL tries again every 30 s, so allowing it in System Settings works without a relaunch.
    var isAutomationBlocked: Bool { deniedAt != nil }

    private static let deniedRetryInterval: TimeInterval = 30
    /// How long polls stay off after Music quits or says it stopped.
    private static let quietAfterQuit: TimeInterval = 3
    private static let artworkRetryInterval: TimeInterval = 5
    /// Library search and play may open Music and search a big library, so they get longer.
    private static let libraryTimeout = 10

    private static let statusScript = """
    tell application "Music"
        set playerState to player state as string
        if playerState is "stopped" then return {"stopped"}
        set t to current track
        set trackDuration to 0
        try
            set trackDuration to duration of t
        end try
        return {playerState, name of t, artist of t, album of t, trackDuration, player position, persistent ID of t}
    end tell
    """

    private static let artworkScript = """
    tell application "Music"
        set t to current track
        return {persistent ID of t, raw data of artwork 1 of t}
    end tell
    """

    private var timer: Timer?
    private var pollInFlight = false
    private var lastReportWasNil = false
    private var deniedAt: Date?
    private var terminatedAt: Date?
    private var stoppedNoticeAt: Date?
    /// The track whose artwork is on show (set only when the image decoded).
    private var artworkTrackID: String?
    private var artwork: NSImage?
    private var artworkKey = 0
    /// The track whose artwork is being fetched.
    private var artworkInFlight: String?
    /// A track whose artwork failed, and when to try again.
    private var failedArtwork: (trackID: String, retryAt: Date)?

    static var isRunning: Bool {
        AppleScriptQueue.isRunning(bundleID)
    }

    func start() {
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            self?.poll()
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(musicChanged(_:)),
            name: Notification.Name("com.apple.Music.playerInfo"),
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
    func nextTrack() { run("next track") }
    func previousTrack() { run("previous track") }
    func seek(to seconds: TimeInterval) { run("set player position to \(seconds)") }

    // MARK: - Library

    /// Songs in your library matching `query` (title, artist or album), at most `limit`.
    /// Opens Music if it isn't running: you asked to search it.
    static func searchLibrary(_ query: String, limit: Int = 40) async throws -> [LibraryTrack] {
        let text = appleScriptString(query)
        let source = """
        tell application "Music"
            set found to search library playlist 1 for \(text)
            set results to {}
            set total to count of found
            if total > \(limit) then set total to \(limit)
            repeat with i from 1 to total
                set t to item i of found
                set trackDuration to 0
                try
                    set trackDuration to duration of t
                end try
                set end of results to {persistent ID of t, name of t, artist of t, album of t, trackDuration}
            end repeat
            return results
        end tell
        """
        let result = await withCheckedContinuation { (continuation: CheckedContinuation<Result<[LibraryTrack], AppleScriptQueue.Failure>, Never>) in
            AppleScriptQueue.shared.run(source, timeout: libraryTimeout, parse: parseLibrary) { result in
                continuation.resume(returning: result)
            }
        }
        switch result {
        case .success(let tracks): return tracks
        case .failure(let failure): throw BridgeError.script(failure)
        }
    }

    /// Plays one library song in the Music app.
    static func play(persistentID: String) async throws {
        let source = """
        tell application "Music" to play (some track of library playlist 1 whose persistent ID is \(appleScriptString(persistentID)))
        """
        let result = await withCheckedContinuation { (continuation: CheckedContinuation<Result<Void, AppleScriptQueue.Failure>, Never>) in
            AppleScriptQueue.shared.run(source, timeout: libraryTimeout, parse: { _ in () }) { result in
                continuation.resume(returning: result)
            }
        }
        if case .failure(let failure) = result {
            throw BridgeError.script(failure)
        }
    }

    enum BridgeError: LocalizedError {
        case notAllowed
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .notAllowed:
                return "VYNL isn't allowed to control Music. Allow it in System Settings > Privacy & Security > Automation."
            case .failed(let message):
                return message
            }
        }

        static func script(_ failure: AppleScriptQueue.Failure) -> BridgeError {
            switch failure {
            case .notRunning:
                return .failed("Music isn't open.")
            case .script(let code, let message):
                if code == -1743 {
                    return .notAllowed
                }
                return .failed(message ?? "Music didn't respond.")
            }
        }
    }

    // MARK: - Private

    private struct Status: Sendable {
        let state: String
        let title: String
        let artist: String
        let album: String
        let duration: Double
        let position: Double
        let trackID: String?
        /// When the position was read.
        let readAt: Date
    }

    private struct ArtworkResult: Sendable {
        let trackID: String?
        let data: Data?
    }

    @objc private func musicChanged(_ notification: Notification) {
        // Music posts "Stopped" as it quits. Asking it anything now could relaunch it.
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

    /// Music refused Automation less than 30 s ago.
    private var automationOnHold: Bool {
        guard let deniedAt else { return false }
        return Date().timeIntervalSince(deniedAt) < Self.deniedRetryInterval
    }

    /// Music just quit or said it stopped.
    private var isQuiet: Bool {
        let now = Date()
        if let terminatedAt, now.timeIntervalSince(terminatedAt) < Self.quietAfterQuit { return true }
        if let stoppedNoticeAt, now.timeIntervalSince(stoppedNoticeAt) < Self.quietAfterQuit { return true }
        return false
    }

    private func poll() {
        guard timer != nil, !pollInFlight else { return }
        // Never use `tell application` when Music is closed: that would launch it.
        guard !isQuiet, !automationOnHold, Self.isRunning else {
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
                self.loadArtwork(for: status.trackID)
                self.report(NowPlayingInfo(
                    title: status.title,
                    artist: status.artist,
                    album: status.album,
                    duration: status.duration,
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

    /// Runs on the AppleScript queue. nil when Music is stopped.
    private static func parseStatus(_ result: NSAppleEventDescriptor) -> Status? {
        // AppleScript lists are 1-based.
        let state = result.atIndex(1)?.stringValue ?? "stopped"
        guard state != "stopped", result.numberOfItems >= 7 else { return nil }
        return Status(
            state: state,
            title: result.atIndex(2)?.stringValue ?? "",
            artist: result.atIndex(3)?.stringValue ?? "",
            album: result.atIndex(4)?.stringValue ?? "",
            duration: result.atIndex(5)?.doubleValue ?? 0,
            position: result.atIndex(6)?.doubleValue ?? 0,
            trackID: result.atIndex(7)?.stringValue,
            readAt: Date()
        )
    }

    /// Runs on the AppleScript queue.
    private static func parseLibrary(_ result: NSAppleEventDescriptor) -> [LibraryTrack] {
        var tracks: [LibraryTrack] = []
        let count = result.numberOfItems
        guard count > 0 else { return [] }
        for index in 1...count {
            guard let item = result.atIndex(index), item.numberOfItems >= 5 else { continue }
            tracks.append(LibraryTrack(
                id: item.atIndex(1)?.stringValue ?? "",
                title: item.atIndex(2)?.stringValue ?? "",
                artist: item.atIndex(3)?.stringValue ?? "",
                album: item.atIndex(4)?.stringValue ?? "",
                duration: item.atIndex(5)?.doubleValue ?? 0
            ))
        }
        return tracks.filter { !$0.id.isEmpty }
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
            NSLog("VYNL: not allowed to control Music. Enable it in System Settings > Privacy & Security > Automation.")
        }
        deniedAt = Date()
    }

    /// Artwork comes as raw image data, fetched once per track. A failure (say, a track with no
    /// artwork) is tried again no sooner than 5 s later.
    private func loadArtwork(for trackID: String?) {
        guard let trackID, !trackID.isEmpty, trackID != artworkTrackID, trackID != artworkInFlight else { return }
        if let failedArtwork, failedArtwork.trackID == trackID, Date() < failedArtwork.retryAt { return }
        artworkInFlight = trackID
        AppleScriptQueue.shared.run(
            Self.artworkScript,
            onlyIfRunning: Self.bundleID,
            cache: true,
            parse: { ArtworkResult(trackID: $0.atIndex(1)?.stringValue, data: $0.atIndex(2)?.data) }
        ) { [weak self] result in
            guard let self else { return }
            self.artworkInFlight = nil
            var image: NSImage?
            // The current track can change between the two scripts: label the art with the
            // track it actually came from.
            var imageTrackID = trackID
            switch result {
            case .success(let artwork):
                self.scriptSucceeded()
                image = artwork.data.flatMap { ArtworkDecoder.image(from: $0) }
                if let id = artwork.trackID, !id.isEmpty {
                    imageTrackID = id
                }
            case .failure(let failure):
                self.scriptFailed(failure)
            }
            if let image {
                self.failedArtwork = nil
                self.artworkTrackID = imageTrackID
                self.artwork = image
                self.artworkKey += 1
            } else {
                self.failedArtwork = (trackID, Date().addingTimeInterval(Self.artworkRetryInterval))
                // The art on show belongs to another track.
                guard self.artwork != nil || self.artworkTrackID != nil else { return }
                self.artworkTrackID = nil
                self.artwork = nil
                self.artworkKey += 1
            }
            self.poll()
        }
    }

    private func run(_ command: String) {
        guard !automationOnHold, Self.isRunning else { return }
        AppleScriptQueue.shared.run(
            "tell application \"Music\" to \(command)",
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

    /// A quoted AppleScript string literal.
    private static func appleScriptString(_ text: String) -> String {
        let escaped = text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }
}
