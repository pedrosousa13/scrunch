import os
import ScrunchCore
import Sparkle

/// The in-app updater (#4): Sparkle 2's standard updater and its update window. Sparkle reads
/// its feed, key and services from Info.plist (app/project.yml). It downloads in its sandboxed
/// downloader service: the app itself has no network entitlement.
@MainActor
final class SparkleUpdater: Updater {
    private let controller = SPUStandardUpdaterController(
        startingUpdater: false, updaterDelegate: nil, userDriverDelegate: nil
    )
    private let log = Logger(subsystem: "me.pedrosousa.scrunch", category: "updates")
    private var started = false
    private var canCheckObservation: NSKeyValueObservation?
    var canCheckForUpdatesChanged: (@MainActor (Bool) -> Void)?

    /// False until Sparkle has started, and while Sparkle runs a check.
    var canCheckForUpdates: Bool {
        started && controller.updater.canCheckForUpdates
    }

    var automaticallyChecksForUpdates: Bool {
        get { controller.updater.automaticallyChecksForUpdates }
        set { controller.updater.automaticallyChecksForUpdates = newValue }
    }

    /// Starts Sparkle. Call it after `UpdateCheckSetting` has set the user's choice, so Sparkle
    /// never checks before the user turned checks on. A build with no public key fails here,
    /// quietly: Sparkle then installs nothing.
    func start() {
        do {
            try controller.updater.start()
        } catch {
            log.error("Sparkle did not start: \(error.localizedDescription, privacy: .public)")
            return
        }
        started = true
        // Sparkle changes canCheckForUpdates on the main thread.
        canCheckObservation = controller.updater.observe(\.canCheckForUpdates, options: [.initial]) {
            [weak self] _, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.canCheckForUpdatesChanged?(self.canCheckForUpdates)
            }
        }
    }

    func checkForUpdates() {
        controller.checkForUpdates(nil)
    }
}
