import AppKit

/// The one place VYNL runs AppleScript. NSAppleScript isn't thread-safe and a slow or hung app
/// (Spotify, Music) can take seconds to answer, so every script compiles and runs on this one
/// serial queue, never on the main thread. Every script body is wrapped in
/// `with timeout of … seconds`. Results are parsed on the queue into plain values, then handed
/// back on the main thread.
final class AppleScriptQueue: @unchecked Sendable {
    static let shared = AppleScriptQueue()

    enum Failure: Error {
        /// The app wasn't running (or was quitting) right before the `tell`, so nothing ran.
        case notRunning
        /// AppleScript reported an error. -1743: Automation was denied. -1712: timed out.
        case script(code: Int, message: String?)

        /// The user said no to "VYNL wants to control …".
        var isNotAllowed: Bool {
            if case .script(let code, _) = self {
                return code == -1743
            }
            return false
        }
    }

    private let queue = DispatchQueue(label: "com.spencermarchant.vynl.applescript", qos: .userInitiated)
    /// Compiled scripts by source, for the ones that run over and over. Only touched on `queue`.
    private var compiled: [String: NSAppleScript] = [:]

    private init() {}

    /// Whether an app with this bundle ID is running and not quitting. Safe on any thread.
    static func isRunning(_ bundleID: String) -> Bool {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).contains { !$0.isTerminated }
    }

    /// Runs `body` on the AppleScript queue and calls `completion` on the main thread.
    /// - Parameters:
    ///   - timeout: seconds before an Apple event gives up (error -1712).
    ///   - bundleID: when set, the script runs only if that app is running and not quitting,
    ///     checked on the queue right before the `tell`. A `tell` to a closed app launches it.
    ///   - cache: keep the compiled script (for fixed scripts that run on every poll).
    ///   - parse: turns the result into plain values; runs on the queue.
    func run<T: Sendable>(
        _ body: String,
        timeout: Int = 3,
        onlyIfRunning bundleID: String? = nil,
        cache: Bool = false,
        parse: @escaping (NSAppleEventDescriptor) -> T,
        completion: @escaping (Result<T, Failure>) -> Void
    ) {
        let source = "with timeout of \(timeout) seconds\n\(body)\nend timeout"
        queue.async {
            let result = self.execute(source, onlyIfRunning: bundleID, cache: cache).map(parse)
            DispatchQueue.main.async {
                completion(result)
            }
        }
    }

    // MARK: - Private (queue only)

    private func execute(_ source: String, onlyIfRunning bundleID: String?, cache: Bool) -> Result<NSAppleEventDescriptor, Failure> {
        // Never `tell` an app that isn't running: that would launch it.
        if let bundleID, !Self.isRunning(bundleID) {
            return .failure(.notRunning)
        }
        let script: NSAppleScript
        if cache, let cached = compiled[source] {
            script = cached
        } else {
            guard let made = NSAppleScript(source: source) else {
                return .failure(.script(code: 0, message: nil))
            }
            var error: NSDictionary?
            guard made.compileAndReturnError(&error) else {
                return .failure(Self.failure(from: error))
            }
            if cache {
                compiled[source] = made
            }
            script = made
        }
        // Compiling can take a moment; check again right before the `tell`.
        if let bundleID, !Self.isRunning(bundleID) {
            return .failure(.notRunning)
        }
        var error: NSDictionary?
        let result = script.executeAndReturnError(&error)
        if let error {
            return .failure(Self.failure(from: error))
        }
        return .success(result)
    }

    private static func failure(from error: NSDictionary?) -> Failure {
        .script(
            code: (error?[NSAppleScript.errorNumber] as? Int) ?? 0,
            message: error?[NSAppleScript.errorMessage] as? String
        )
    }
}
