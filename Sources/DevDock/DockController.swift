import AppKit
import Combine
import QuartzCore
import SwiftUI

/// Owns both panels and the collapsed/expanded state machine.
///
/// Expanding: the player panel starts at the record's frame, becomes key, and grows to full
/// size while the record hides. Collapsing: it shrinks back, orders out (keyboard focus returns
/// to the app you were in), and the record reappears. The record goes wherever you drag it
/// (remembered in RecordPosition); the player always opens from there.
@MainActor
final class DockController: NSObject {
    private enum Phase {
        case collapsed, expanding, expanded, collapsing
    }

    private static let animationDuration: TimeInterval = 0.22

    /// Shown when you right-click the record. Set by AppDelegate.
    var contextMenu: NSMenu?

    private let store: PlayerStore
    private let recordPanel: DockPanel
    private let playerPanel: ExpandedPanel
    private var phase: Phase = .collapsed
    private var hotKey: GlobalHotKey?
    /// Watches clicks outside VYNL while the player is open, so clicking empty desktop closes it too.
    private var outsideClickMonitor: Any?
    /// The player lost key status during the expand animation; re-checked when it finishes.
    private var resignedWhileExpanding = false
    /// The displays changed during an animation; re-placed when it finishes.
    private var needsScreenRecheck = false
    /// When a VYNL window other than the record and player (a sign-in popup) last closed while
    /// it had the keyboard. Decides whether the player takes focus back.
    private var popupClosedWhileKeyAt: Date?
    private var cancellables = Set<AnyCancellable>()

    init(store: PlayerStore) {
        self.store = store
        recordPanel = DockPanel(
            contentRect: NSRect(origin: .zero, size: DockGeometry.collapsedSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        playerPanel = ExpandedPanel(
            contentRect: NSRect(origin: .zero, size: DockGeometry.playerSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        super.init()

        recordPanel.applyFloatingStyle()
        recordPanel.hasShadow = false // the record draws its own glow
        playerPanel.applyFloatingStyle()
        // The player follows you instead of living on every Space: with canJoinAllSpaces macOS
        // sometimes pinned it to one desktop, so it opened invisibly everywhere else.
        playerPanel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .ignoresCycle]

        let record = CollapsedRecordView(nowPlaying: store.nowPlaying, appearance: store.appearance, dock: store.dock)
        let recordHost = FirstMouseHostingView(rootView: ThemedRoot(appearance: store.appearance, content: record))
        recordHost.sizingOptions = []
        recordPanel.contentView = recordHost

        let player = ExpandedPlayerView(
            dock: store.dock,
            nowPlaying: store.nowPlaying,
            output: store.output,
            eq: store.eq,
            spectrum: store.spectrum,
            soundCloud: store.soundCloud,
            soundCloudPlayer: store.soundCloudPlayer,
            soundCloudWeb: store.soundCloudWeb,
            spotifyWeb: store.spotifyWeb,
            appleMusic: store.appleMusic,
            appearance: store.appearance,
            lyrics: store.lyrics,
            onCollapse: { [weak self] in self?.collapse() }
        )
        let playerHost = FirstMouseHostingView(rootView: ThemedRoot(appearance: store.appearance, content: player))
        playerHost.sizingOptions = []
        playerPanel.contentView = playerHost
    }

    func start() {
        recordPanel.onClick = { [weak self] in self?.expand() }
        recordPanel.onRightClick = { [weak self] event in self?.showContextMenu(for: event) }
        recordPanel.onDragEnded = { [weak self] in self?.recordDragEnded() }
        playerPanel.onEscape = { [weak self] in self?.collapse() }

        let center = NotificationCenter.default
        center.addObserver(
            self,
            selector: #selector(playerPanelDidResignKey(_:)),
            name: NSWindow.didResignKeyNotification,
            object: playerPanel
        )
        // A pinned player comes along when you switch desktops.
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(activeSpaceChanged(_:)),
            name: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(screensChanged(_:)),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
        // Notes whether a closing popup had the keyboard, so focus only comes back to the
        // player when it was inside VYNL.
        center.addObserver(
            self,
            selector: #selector(anyWindowWillClose(_:)),
            name: NSWindow.willCloseNotification,
            object: nil
        )

        hotKey = GlobalHotKey(
            keyCode: GlobalHotKey.toggleKeyCode,
            modifiers: GlobalHotKey.toggleModifiers
        ) { [weak self] in
            self?.hotKeyPressed()
        }
        if hotKey == nil {
            NSLog("VYNL: couldn't register Control-Option-M. Another app may already use it.")
        }

        // Switching tabs or music services, showing lyrics, or adding SoundCloud keys resizes the open player.
        // @Published fires before the value changes, so resize on the next turn of the run loop.
        store.dock.$mode
            .removeDuplicates()
            .sink { [weak self] _ in DispatchQueue.main.async { self?.resizeIfExpanded() } }
            .store(in: &cancellables)
        store.dock.$showsLyrics
            .removeDuplicates()
            .sink { [weak self] _ in DispatchQueue.main.async { self?.resizeIfExpanded() } }
            .store(in: &cancellables)
        store.dock.$musicService
            .removeDuplicates()
            .sink { [weak self] _ in DispatchQueue.main.async { self?.resizeIfExpanded() } }
            .store(in: &cancellables)
        store.soundCloud.$hasCredentials
            .removeDuplicates()
            .sink { [weak self] _ in DispatchQueue.main.async { self?.resizeIfExpanded() } }
            .store(in: &cancellables)
        // When the last hold ends: hand keyboard focus back to the player if it was inside VYNL
        // (the eyedropper, or a popup that had the keyboard). Otherwise the player lost focus
        // while held, so close it unless it's pinned or got the keyboard back (rule 6).
        store.dock.$holdOpen
            .removeDuplicates()
            .dropFirst()
            .filter { !$0 }
            .sink { [weak self] _ in
                DispatchQueue.main.async {
                    guard let self, self.phase == .expanded, !self.store.dock.holdOpen else { return }
                    let popupHadFocus = self.popupClosedWhileKeyAt.map { Date().timeIntervalSince($0) <= 1 } ?? false
                    self.popupClosedWhileKeyAt = nil
                    if self.store.dock.lastReleasedHold == .eyedropper || popupHadFocus {
                        self.showPlayerOnCurrentSpace()
                    } else if !self.store.dock.isPinned && !self.playerPanel.isKeyWindow {
                        self.collapse()
                    }
                }
            }
            .store(in: &cancellables)

        placeRecord(onScreenUnderMouse: true)
        recordPanel.orderFrontRegardless()
    }

    func toggle() {
        switch phase {
        case .collapsed:
            expand()
        case .expanded:
            collapse()
        case .expanding, .collapsing:
            break
        }
    }

    func expand() {
        guard phase == .collapsed else { return }
        phase = .expanding
        resignedWhileExpanding = false
        // A drag still in progress (hotkey or menu bar mid-drag) settles, without animating,
        // before the player opens from the record's frame.
        recordPanel.endDragIfNeeded()
        guard let screen = recordScreen else {
            phase = .collapsed
            return
        }

        let start = recordPanel.frame
        let end = DockGeometry.expandedFrame(anchoredTo: start, size: expandedSize, on: screen)

        playerPanel.alphaValue = 0
        playerPanel.setFrame(start, display: false)
        showPlayerOnCurrentSpace()
        recordPanel.orderOut(nil)
        store.dock.isExpanded = true

        animate(playerPanel, to: end, alpha: 1) { [weak self] in
            guard let self else { return }
            self.phase = .expanded
            self.playerPanel.invalidateShadow()
            self.startWatchingOutsideClicks()
            // Focus left during the animation and hasn't come back. Not collapsing merely
            // because the panel isn't key yet: the menu bar's Show Player can delay key status.
            if self.resignedWhileExpanding && !self.playerPanel.isKeyWindow
                && !self.store.dock.isPinned && !self.store.dock.holdOpen {
                self.resignedWhileExpanding = false
                self.collapse()
                return
            }
            self.resignedWhileExpanding = false
            self.recheckScreensIfNeeded()
        }
    }

    func collapse() {
        guard phase == .expanded else { return }
        phase = .collapsing
        stopWatchingOutsideClicks()

        // The record keeps its frame while hidden, so shrink back into it.
        let target = recordPanel.frame

        animate(playerPanel, to: target, alpha: 0) { [weak self] in
            guard let self else { return }
            self.playerPanel.orderOut(nil)
            self.recordPanel.orderFrontRegardless()
            self.store.dock.isExpanded = false
            self.phase = .collapsed
            self.recheckScreensIfNeeded()
        }
    }

    /// Back to the default spot under the menu bar (top left, or top right with the `side` default).
    func resetRecordPosition() {
        RecordPosition.clear()
        placeRecord(animated: phase == .collapsed, onScreenUnderMouse: false)
    }

    // MARK: - Private

    /// Brings the player forward on the Space you're on and gives it the keyboard.
    private func showPlayerOnCurrentSpace() {
        playerPanel.orderFrontRegardless()
        playerPanel.makeKey()
    }

    private var recordScreen: NSScreen? {
        DockGeometry.screen(containing: recordPanel.frame)
    }

    /// The saved spot if its display is connected, otherwise the default corner: of the display
    /// under the mouse at launch, and of the record's current display (or the nearest connected
    /// one) after that, so a display change doesn't move it to wherever the mouse is.
    private func placeRecord(animated: Bool = false, onScreenUnderMouse: Bool) {
        let frame: NSRect
        if let saved = RecordPosition.savedFrame(size: DockGeometry.collapsedSize) {
            frame = saved
        } else if let screen = onScreenUnderMouse ? DockGeometry.screenUnderMouse() : recordScreen {
            frame = DockGeometry.collapsedFrame(on: screen)
        } else {
            return
        }
        if animated {
            animate(recordPanel, to: frame, alpha: 1) {}
        } else {
            recordPanel.setFrame(frame, display: true)
        }
    }

    /// Keep the dropped record on screen, snap it to a nearby edge, and remember the spot.
    private func recordDragEnded() {
        guard let screen = recordScreen else { return }
        let settled = DockGeometry.settledRecordFrame(recordPanel.frame, on: screen)
        RecordPosition.save(settled, on: screen)
        guard settled != recordPanel.frame else { return }
        if phase == .collapsed {
            animate(recordPanel, to: settled, alpha: 1, duration: 0.16) {}
        } else {
            // The record is hidden (the drag ended because it ordered out); just move it.
            recordPanel.setFrame(settled, display: false)
        }
    }

    private var expandedSize: NSSize {
        DockGeometry.expandedSize(
            mode: store.dock.mode,
            musicService: store.dock.musicService,
            soundCloudNative: store.soundCloud.hasCredentials,
            showsLyrics: store.dock.showsLyrics
        )
    }

    private func resizeIfExpanded() {
        guard phase == .expanded, let screen = recordScreen else { return }
        let target = DockGeometry.expandedFrame(anchoredTo: recordPanel.frame, size: expandedSize, on: screen)
        guard target != playerPanel.frame else { return }
        animate(playerPanel, to: target, alpha: 1) { [weak self] in
            self?.playerPanel.invalidateShadow()
        }
    }

    /// Open but unfocused (pinned, and you clicked elsewhere): the hotkey focuses it.
    /// Otherwise it toggles.
    private func hotKeyPressed() {
        if phase == .expanded && !playerPanel.isKeyWindow {
            showPlayerOnCurrentSpace()
        } else {
            toggle()
        }
    }

    private func animate(
        _ panel: NSPanel,
        to frame: NSRect,
        alpha: CGFloat,
        duration: TimeInterval? = nil,
        completion: @escaping @MainActor () -> Void
    ) {
        let duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            ? 0
            : (duration ?? Self.animationDuration)
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            panel.animator().setFrame(frame, display: true)
            panel.animator().alphaValue = alpha
        }, completionHandler: {
            Task { @MainActor in completion() }
        })
    }

    /// Clicking another window already closes the player (it loses key status), but clicking
    /// empty desktop doesn't take key status away. A global monitor sees clicks in other apps
    /// and on the desktop only, never in VYNL's own windows, menus or sign-in popups.
    private func startWatchingOutsideClicks() {
        guard outsideClickMonitor == nil else { return }
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.phase == .expanded, !self.store.dock.isPinned, !self.store.dock.holdOpen else { return }
                self.collapse()
            }
        }
    }

    private func stopWatchingOutsideClicks() {
        if let outsideClickMonitor {
            NSEvent.removeMonitor(outsideClickMonitor)
        }
        outsideClickMonitor = nil
    }

    @objc private func playerPanelDidResignKey(_ notification: Notification) {
        if phase == .expanding {
            resignedWhileExpanding = true
            return
        }
        guard phase == .expanded, !store.dock.isPinned, !store.dock.holdOpen else { return }
        collapse()
    }

    @objc private func anyWindowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              window !== recordPanel, window !== playerPanel,
              window.isKeyWindow else { return }
        popupClosedWhileKeyAt = Date()
    }

    @objc private func activeSpaceChanged(_ notification: Notification) {
        guard phase == .expanded, !playerPanel.isOnActiveSpace else { return }
        playerPanel.orderFrontRegardless()
    }

    @objc private func screensChanged(_ notification: Notification) {
        switch phase {
        case .collapsed:
            placeRecord(onScreenUnderMouse: false)
        case .expanded:
            placeRecord(onScreenUnderMouse: false)
            guard let screen = recordScreen else { return }
            playerPanel.setFrame(
                DockGeometry.expandedFrame(anchoredTo: recordPanel.frame, size: expandedSize, on: screen),
                display: true
            )
            playerPanel.invalidateShadow()
        case .expanding, .collapsing:
            // Mid-animation: handled when the animation finishes.
            needsScreenRecheck = true
        }
    }

    /// Runs a display change that arrived during an animation, now that the phase has settled.
    private func recheckScreensIfNeeded() {
        guard needsScreenRecheck else { return }
        needsScreenRecheck = false
        screensChanged(Notification(name: NSApplication.didChangeScreenParametersNotification))
    }

    private func showContextMenu(for event: NSEvent) {
        guard let menu = contextMenu, let view = recordPanel.contentView else { return }
        NSMenu.popUpContextMenu(menu, with: event, for: view)
    }
}
