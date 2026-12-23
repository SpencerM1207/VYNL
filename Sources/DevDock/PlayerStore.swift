import Combine
import Foundation

/// Owns every service and wires them together.
@MainActor
final class PlayerStore {
    let dock = DockModel()
    let output: OutputDeviceMonitor
    let nowPlaying: NowPlayingService
    let eq: EQController
    let spectrum: SpectrumAnalyzer
    let soundCloud = SoundCloudService()
    let soundCloudPlayer = SoundCloudPlayer()
    let soundCloudWeb = MusicWebSession.soundCloud()
    let spotifyWeb = MusicWebSession.spotify()
    let appleMusic = AppleMusicSearch()
    let appearance = AppearanceSettings()
    let lyrics: LyricsController

    private var cancellables = Set<AnyCancellable>()
    /// Bumped by every identifyOwnWebAudio call, so an older, slower probe can't overwrite a newer answer.
    private var webProbeGeneration = 0

    init() {
        let output = OutputDeviceMonitor()
        let nowPlaying = NowPlayingService()
        let eq = EQController(output: output)
        self.output = output
        self.nowPlaying = nowPlaying
        self.eq = eq
        spectrum = SpectrumAnalyzer(eq: eq)
        lyrics = LyricsController(nowPlaying: nowPlaying)
        eq.isMusicPlaying = { [weak nowPlaying] in
            nowPlaying?.isAnythingPlaying ?? false
        }
    }

    func start() {
        // VYNL's own SoundCloud playback shows on the record and takes the controls.
        let nowPlaying = self.nowPlaying
        let player = soundCloudPlayer
        player.onInfoChange = { [weak nowPlaying] info in
            nowPlaying?.setInternal(info)
        }
        player.willStartPlayback = { [weak nowPlaying] in
            nowPlaying?.pauseExternalPlayback()
        }
        nowPlaying.onInternalCommand = { [weak player] command in
            player?.handle(command)
        }
        // VYNL's web players: label their sound and press their buttons.
        nowPlaying.onOwnWebAudio = { [weak self] in
            self?.identifyOwnWebAudio()
        }
        nowPlaying.onWebCommand = { [weak self] service, command in
            guard let self else { return }
            (service == .spotify ? self.spotifyWeb : self.soundCloudWeb).perform(command)
        }
        // A sign-in popup from either site keeps the player open behind it.
        soundCloudWeb.onPopupChange = { [weak self] open in
            self?.popupChanged("soundcloud", open: open)
        }
        spotifyWeb.onPopupChange = { [weak self] open in
            self?.popupChanged("spotify", open: open)
        }

        output.start()
        lyrics.start(dock: dock)
        nowPlaying.start()
        eq.start()
        // The spectrum only runs while the Now Playing tab is open, from the EQ engine while it
        // runs, or on Default from the shared listening tap if that's turned on.
        let visible = Publishers.CombineLatest(dock.$isExpanded, dock.$mode)
            .map { expanded, mode in expanded && mode == .player }
        let defaultVisualizer = Publishers.CombineLatest(eq.$preset, dock.$spectrumInDefault)
            .map { preset, enabled in preset.isBypass && enabled }
        Publishers.CombineLatest3(visible, eq.$isRunning, defaultVisualizer)
            .map { visible, running, visualizer -> SpectrumAnalyzer.Source in
                guard visible else { return .none }
                if running { return .equalizer }
                return visualizer ? .system : .none
            }
            .removeDuplicates()
            .sink { [weak self] source in
                self?.spectrum.setSource(source)
            }
            .store(in: &cancellables)
    }

    func stop() {
        eq.shutdown()
        nowPlaying.stop()
    }

    // MARK: - Private

    private func popupChanged(_ site: String, open: Bool) {
        dock.setHold(.popup(site), open)
    }

    /// macOS reports all of VYNL's web audio under one name. Ask the two sites which one is
    /// playing. WebKit can lag the adapter, so if neither says so yet, ask again after 0.3 s and
    /// 1 s before giving up and keeping the last answer. A newer call supersedes older ones.
    private func identifyOwnWebAudio() {
        webProbeGeneration += 1
        let generation = webProbeGeneration
        Task { [weak self] in
            for delay in [0.0, 0.3, 1.0] {
                if delay > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                }
                guard let self, self.webProbeGeneration == generation else { return }
                let spotifyPlaying = await self.spotifyWeb.isPlaying()
                let soundCloudPlaying = await self.soundCloudWeb.isPlaying()
                guard self.webProbeGeneration == generation else { return }
                if spotifyPlaying && !soundCloudPlaying {
                    self.nowPlaying.ownWebSource = .spotify
                    return
                } else if soundCloudPlaying {
                    self.nowPlaying.ownWebSource = .soundCloud
                    return
                }
                // Neither site is playing. If VYNL's own SoundCloud player is the only thing
                // playing, it covers this case itself: leave ownWebSource alone.
                if self.soundCloudPlayer.isPlaying { return }
            }
        }
    }
}
