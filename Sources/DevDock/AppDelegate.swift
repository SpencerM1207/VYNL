import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var store: PlayerStore?
    private var dock: DockController?
    private var statusItem: StatusItemController?
    private var terminationSignal: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Before anything reads settings.
        LegacyMigration.run()
        let store = PlayerStore()
        let dock = DockController(store: store)
        let statusItem = StatusItemController(dock: dock, store: store)
        dock.contextMenu = statusItem.menu
        store.start()
        dock.start()
        self.store = store
        self.dock = dock
        self.statusItem = statusItem
        handleTerminationSignal()
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Tear down the audio tap so other apps are never left muted.
        store?.stop()
    }

    /// `pkill VYNL` (scripts/bundle.sh) sends SIGTERM, which would end the process
    /// without applicationWillTerminate: the EQ's tap and the now-playing helper process would be
    /// left behind. Turn it into a normal quit.
    private func handleTerminationSignal() {
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler {
            NSApp.terminate(nil)
        }
        source.resume()
        terminationSignal = source
    }
}
