import AppKit
import Combine
import Sparkle

@MainActor
final class UpdateCoordinator: NSObject, ObservableObject, SPUUpdaterDelegate, SPUStandardUserDriverDelegate {
    @Published private(set) var enabled: Bool = false
    @Published private(set) var automaticallyChecks: Bool = false
    @Published private(set) var automaticallyDownloads: Bool = false
    @Published private(set) var allowsAutomaticDownloads: Bool = false
    @Published private(set) var canCheck: Bool = false
    @Published private(set) var updateAvailable: Bool = false

    private let feedURL: () -> URL
    private let permitsUpdate: (SUAppcastItem) -> Bool
    private let reserveForUpdate: () -> Bool
    private let releaseUpdateReservation: () -> Void
    private var updaterController: SPUStandardUpdaterController?
    private var observations: Set<AnyCancellable> = []

    init(feedURL: @escaping () -> URL, permitsUpdate: @escaping (SUAppcastItem) -> Bool,
         reserveForUpdate: @escaping () -> Bool, releaseUpdateReservation: @escaping () -> Void) {
        self.feedURL = feedURL
        self.permitsUpdate = permitsUpdate
        self.reserveForUpdate = reserveForUpdate
        self.releaseUpdateReservation = releaseUpdateReservation
        super.init()
    }

    func start() {
        guard UpdatePolicy.isValidPublicKey(Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey")),
              UpdatePolicy.canReplaceApp(at: Bundle.main.bundleURL) else { return }

        let standard = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: self)
        updaterController = standard
        let updater: SPUUpdater = standard.updater
        updater.sendsSystemProfile = false
        do {
            try updater.start()
        } catch {
            updaterController = nil
            return
        }
        enabled = true

        updater.publisher(for: \.canCheckForUpdates)
            .removeDuplicates()
            .sink { [weak self] value in self?.canCheck = value }
            .store(in: &observations)
        updater.publisher(for: \.automaticallyChecksForUpdates)
            .removeDuplicates()
            .sink { [weak self] value in self?.automaticallyChecks = value }
            .store(in: &observations)
        updater.publisher(for: \.automaticallyDownloadsUpdates)
            .removeDuplicates()
            .sink { [weak self] value in self?.automaticallyDownloads = value }
            .store(in: &observations)
        updater.publisher(for: \.allowsAutomaticUpdates)
            .removeDuplicates()
            .sink { [weak self] value in self?.allowsAutomaticDownloads = value }
            .store(in: &observations)
    }

    func setAutomaticDownloads(_ enabled: Bool) {
        updaterController?.updater.automaticallyDownloadsUpdates = enabled
    }

    func setAutomaticChecks(_ enabled: Bool) {
        updaterController?.updater.automaticallyChecksForUpdates = enabled
    }

    func checkForUpdates() {
        guard canCheck, let updater = updaterController?.updater,
              reserveForUpdate() else { return }
        updater.checkForUpdates()
    }

    func feedURLString(for updater: SPUUpdater) -> String? {
        feedURL().absoluteString
    }

    func updater(_ updater: SPUUpdater, shouldProceedWithUpdate item: SUAppcastItem, updateCheck: SPUUpdateCheck) throws {
        guard item.signingValidationStatus == .succeeded else {
            throw failure("アップデート情報の署名を確認できませんでした。")
        }
        guard permitsUpdate(item) else {
            throw failure("アップデートの形式または配布元を確認できませんでした。")
        }
    }

    func updater(_ updater: SPUUpdater, shouldDownloadReleaseNotesForUpdate item: SUAppcastItem) -> Bool {
        false
    }

    // Scheduled checks use a button in the status popover rather than bringing
    // a window into focus during a call. Only a manual check presents the UI.
    nonisolated var supportsGentleScheduledUpdateReminders: Bool { true }

    nonisolated func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool) -> Bool {
        false
    }

    nonisolated func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        MainActor.assumeIsolated {
            updateAvailable = true
        }
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        updateAvailable = false
        releaseUpdateReservation()
    }

    private func failure(_ message: String) -> NSError {
        NSError(domain: "SparkleUpdatePolicy", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
