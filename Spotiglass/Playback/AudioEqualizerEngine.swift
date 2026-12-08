import Combine
import CoreAudio
import Foundation

/// Orchestrates the realtime 10-band graphic equalizer that filters Spotify
/// Web Playback SDK audio through a bundled CoreAudio HAL plugin virtual
/// output device (``SpotiglassEQDriver.driver``).
///
/// **Privacy posture.** This engine NEVER requests microphone or audio
/// recording permission. The audio path is a virtual *output* device —
/// output scope only, no input capture of any kind. The
/// `scripts/eq-mic-permission-audit.sh` audit (wired into `make test`)
/// continuously enforces that, naming the specific banned APIs in its
/// own source so they live in exactly one place in the codebase.
///
/// The view layer (``EqualizerSettingsView``) interacts with the engine via
/// the same Swift API surface that shipped in commit `2fdd179` (start, stop,
/// apply, setPreamp, setBandGain), so the resurrected UI works unchanged.
/// What changed beneath the surface: instead of an AVAudioEngine tap on the
/// system process audio, coefficient updates now travel through a
/// shared-memory seqlock (``EQCoefficientPublisher``) into a bundled CoreAudio
/// `AudioServerPlugIn` that applies vDSP biquads in its IO callback at the
/// device's native sample rate.
///
/// The pieces that load and drive the actual `.driver` bundle live in
/// ``EqualizerHALPluginController``; this engine is the SwiftUI-facing front
/// end and the place that translates dB gains into biquad coefficients.
enum EqualizerRouteState: Equatable {
    case disabled
    case starting(targetUID: String?)
    /// The errors are reported when they happen and looked up when shown, so they follow a
    /// language switch (#571, #608).
    case live(targetUID: String, error: DisplayError?)
    case failed(error: DisplayError?, isEngaged: Bool)

    var isLive: Bool {
        if case .live = self { return true }
        return false
    }

    /// Whether the EQ is engaged or still needs a route attempt. A failed
    /// target swap stays engaged so a later output selection can retry it.
    var isEngaged: Bool {
        switch self {
        case .starting, .live:
            return true
        case .failed(_, let isEngaged):
            return isEngaged
        case .disabled:
            return false
        }
    }

    /// The state for the playback log (#590), without the user-facing message. `target`
    /// describes the target device; its UID can be a Bluetooth hardware address, so it never goes
    /// into the log.
    func logDescription(target: (String) -> String = AudioOutputTrace.describe(uid:)) -> String {
        switch self {
        case .disabled: "off"
        case .starting(let targetUID): "starting(target \(targetUID.map(target) ?? "none"))"
        case .live(let targetUID, let error): "live(target \(target(targetUID))\(error == nil ? "" : ", with error"))"
        case .failed(_, let isEngaged): "failed(\(isEngaged ? "still engaged" : "released"))"
        }
    }

    var targetUID: String? {
        switch self {
        case .starting(let targetUID):
            return targetUID
        case .live(let targetUID, _):
            return targetUID
        case .disabled, .failed:
            return nil
        }
    }

    var error: DisplayError? {
        switch self {
        case .live(_, let error): return error
        case .failed(let error, _): return error
        case .disabled, .starting: return nil
        }
    }
}

@MainActor
final class AudioEqualizerEngine: ObservableObject {
    /// One authoritative lifecycle/readiness state for both UI status and
    /// system-output reconciliation. The driver is not considered live until
    /// its router worker reports a matching ready target.
    @Published private(set) var routeState: EqualizerRouteState = .disabled {
        didSet {
            updateRouteHealthTimer()
            if routeState != oldValue {
                AudioOutputTrace.shared.log(
                    reason: "equalizer route \(oldValue.logDescription()) -> \(routeState.logDescription())")
            }
        }
    }

    /// Whether the last start attempt stopped on the user's background-item
    /// approval. This is a pending user action rather than a second reading of
    /// whether the route is live, so it is tracked separately from
    /// ``routeState`` instead of being inferred from its message.
    @Published private(set) var requiresBackgroundApproval: Bool = false

    /// "Remove equalizer driver" is running: the helper deletes the driver and
    /// restarts Core Audio, which takes a few seconds (#606).
    @Published private(set) var isRemovingDriver = false
    /// The last removal finished; cleared when the equalizer starts again.
    @Published private(set) var driverWasRemoved = false

    /// Compatibility projections used by existing settings/playback surfaces.
    /// They intentionally derive from ``routeState`` rather than storing a
    /// second interpretation of whether the route is active.
    var lastError: DisplayError? { routeState.error }
    var isRunning: Bool { routeState.isLive }
    var isEngaged: Bool { routeState.isEngaged }

    private let pluginController: EqualizerHALPluginController
    private let coefficientPublisher: EQCoefficientPublisher
    private let sampleRateProvider: any EqualizerSampleRateProviding
    private var settingsCancellable: AnyCancellable?
    private weak var observedSettingsStore: SpotiglassSettingsStore?
    /// While the route is live, checks now and then that the driver is still
    /// processing, so a dead route never keeps the Mac's sound (#587).
    private var routeHealthTimer: Timer?
    private var consecutiveBrokenRouteReadings = 0
    private var lastObservedSettings: EqualizerSettings?
    /// Where the sound should go, picked while a route change was still running; applied once it
    /// ends. The latest pick wins: a target from Settings, or a device from the player's menu,
    /// Control Center or another app.
    private var forwardingTargetPickedDuringRouteChange: String?
    private var outputDevicePickedDuringRouteChange: AudioObjectID?
    /// Set once quitting has put the output back, so the release at the very end of the quit doesn't run it again.
    private var outputReleasedForQuit = false
    /// Waiting for the running route change to end, such as a driver removal pressed during "Starting…".
    private var routeChangeEndWaiters: [CheckedContinuation<Void, Never>] = []

    /// Where the slow parts of a route change run: the helper install, the
    /// wait for coreaudiod to list the EQ device and the wait for the router.
    /// They take seconds after an install (the helper restarts coreaudiod),
    /// and on the main actor they froze the whole app with a beachball (#604).
    /// One serial queue, so two route changes never touch the controller at once. Meanwhile the
    /// main actor only reads the controller's sample rate, which the controller guards with a lock.
    private let routeQueue = DispatchQueue(label: "com.isaaclins.spotiglass.equalizer.route", qos: .userInitiated)

    /// In-memory mirror of the most recently applied settings. The persisted
    /// copy lives in ``SpotiglassSettingsStore``; this mirror is what's used
    /// to recompute coefficients when individual sliders change.
    private var currentSettings: EqualizerSettings = EqualizerSettings()

    init(
        pluginController: EqualizerHALPluginController = .init(),
        coefficientPublisher: EQCoefficientPublisher = .init(),
        sampleRateProvider: (any EqualizerSampleRateProviding)? = nil
    ) {
        self.pluginController = pluginController
        self.coefficientPublisher = coefficientPublisher
        self.sampleRateProvider = sampleRateProvider ?? pluginController
        self.sampleRateProvider.activeSampleRateDidChange = { [weak self] _ in
            self?.publishCoefficients()
        }
    }

    // MARK: - Settings observation

    /// Keeps the running engine synchronized with the settings store, including
    /// changes loaded by its external-file watcher. The settings view writes to
    /// the store; this single subscription is the bridge that applies those
    /// values to the audio path and owns reload-driven lifecycle changes.
    func observe(settingsStore: SpotiglassSettingsStore) {
        settingsCancellable?.cancel()
        observedSettingsStore = settingsStore
        lastObservedSettings = settingsStore.settings.equalizer
        settingsCancellable = settingsStore.$settings
            .map(\.equalizer)
            .removeDuplicates()
            .sink { [weak self, weak settingsStore] settings in
                self?.reconcile(settings: settings, in: settingsStore)
            }
        reconcile(settings: settingsStore.settings.equalizer, in: settingsStore)
    }

    private func reconcile(settings: EqualizerSettings, in settingsStore: SpotiglassSettingsStore?) {
        guard let settingsStore else { return }
        let previousSettings = lastObservedSettings
        lastObservedSettings = settings

        if settings.enabled {
            apply(settings: settings)
            switch routeState {
            case .live(_, _):
                if let previousSettings,
                    previousSettings.forwardingTargetUID != settings.forwardingTargetUID,
                    let forwardingTargetUID = settings.forwardingTargetUID,
                    !forwardingTargetUID.isEmpty
                {
                    Task { @MainActor [weak self] in await self?.setForwardingTarget(uid: forwardingTargetUID) }
                }
            case .starting:
                // The running route change owns the lifecycle until it ends;
                // a target picked meanwhile is applied after it.
                if let previousSettings, previousSettings.forwardingTargetUID != settings.forwardingTargetUID {
                    forwardingTargetPickedDuringRouteChange = settings.forwardingTargetUID
                    outputDevicePickedDuringRouteChange = nil
                }
            case .failed(_, true):
                // An engaged-but-not-ready route owns lifecycle changes until
                // it reaches a terminal state.
                return
            case .disabled, .failed(_, false):
                Task { @MainActor [weak self, weak settingsStore] in
                    // The switch and the target may have changed again before this ran.
                    guard let self, let settingsStore, settingsStore.settings.equalizer.enabled else { return }
                    do {
                        try await start(forwardingTargetUID: settingsStore.settings.equalizer.forwardingTargetUID)
                    } catch {
                        SpotiglassLog.error(
                            .playback, "Switching the equalizer on failed: \(SpotiglassLog.describe(error))")
                        putPersistedSwitchBack(in: settingsStore)
                    }
                }
            }
        } else {
            switch routeState {
            case .disabled, .starting, .failed(_, false):
                return
            case .live, .failed(_, true):
                do {
                    try stop()
                } catch {
                    // A transactional disable failure leaves the virtual device as
                    // the possible system default. Keep the persisted switch on so
                    // the UI cannot claim that audio was restored.
                    putPersistedSwitchBack(in: settingsStore)
                }
            }
        }
    }

    /// Puts the persisted switch where the route actually is: off once the
    /// equalizer has given up, on while a failed stop may still have the sound
    /// on the EQ device.
    ///
    /// Most callers run inside the store's change: `$settings` fires before the
    /// new value is stored, so a write made right away was overwritten by the
    /// change that triggered it. A failed switch-on stayed on, with "Starting…"
    /// under it, while the file on disk said off (#587). The write waits until
    /// that change has landed and checks again then, in case the listener
    /// flipped the switch meanwhile.
    private func putPersistedSwitchBack(in settingsStore: SpotiglassSettingsStore) {
        Task { @MainActor [weak self, weak settingsStore] in
            guard let self, let settingsStore else { return }
            let engaged = routeState.isEngaged
            guard settingsStore.settings.equalizer.enabled != engaged else { return }
            do {
                try settingsStore.mutate { $0.equalizer.enabled = engaged }
            } catch {
                SpotiglassLog.error(
                    .settings,
                    "Could not persist the EQ switch as \(engaged ? "on" : "off") after the route changed: \(SpotiglassLog.describe(error))"
                )
            }
        }
    }

    // MARK: - Lifecycle

    /// Installs the HAL plugin (if needed), routes the system default output
    /// to it, and publishes the current coefficient frame so the IO callback
    /// has values to apply on the next audio cycle.
    ///
    /// `forwardingTargetUID` lets the caller restore a previously-picked
    /// output device (from `EqualizerSettings.forwardingTargetUID`) so the
    /// user's pick survives a disable→enable cycle instead of resetting to
    /// the built-in speaker.
    ///
    /// The install and the waits run on ``routeQueue``; the route reads
    /// "starting" meanwhile and the rest of the app keeps working (#604).
    func start(forwardingTargetUID: String? = nil) async throws {
        guard !routeState.isLive, !isStarting, !isRemovingDriver else { return }
        driverWasRemoved = false
        routeState = .starting(targetUID: nil)
        defer { followSettingsChangedDuringRouteChange() }
        let controller = pluginController
        do {
            let targetUID = try await onRouteQueue {
                try controller.enable(preferredForwardingUID: forwardingTargetUID)
            }
            requiresBackgroundApproval = false
            routeState = .live(targetUID: targetUID, error: nil)
            publishCoefficients()
        } catch {
            requiresBackgroundApproval = Self.isBackgroundApprovalFailure(error)
            routeState = .failed(
                error: reportFailure(error, while: "turning the equalizer on"),
                isEngaged: false
            )
            throw error
        }
    }

    /// Restores the previous default output device. The `.driver` itself
    /// remains installed; ``EqualizerHALPluginController/uninstall()`` is the
    /// way to fully remove the plugin from disk.
    ///
    /// If restoration fails, the error is surfaced and ``isRunning`` remains
    /// true because the EQ may still be the system default output.
    func stop() throws {
        let stateBeforeStop = routeState
        do {
            try pluginController.disable()
            routeState = .disabled
        } catch {
            // Keep the active state until the controller confirms that the
            // system default output was restored. This is the recovery path
            // for a failed transactional disable.
            let shown = reportFailure(error, while: "turning the equalizer off")
            switch stateBeforeStop {
            case .live(let targetUID, _):
                routeState = .live(targetUID: targetUID, error: shown)
            case .failed(_, let isEngaged):
                routeState = .failed(error: shown, isEngaged: isEngaged)
            default:
                routeState = .failed(error: shown, isEngaged: false)
            }
            throw error
        }
    }

    // MARK: - Driver removal and quitting (#606)

    /// Whether there is a driver to remove: on disk or still loaded.
    var isDriverPresent: Bool { pluginController.isDriverPresent }

    /// Settings › Equalizer › "Remove equalizer driver". Switches the
    /// equalizer off, puts the Mac's output back on a device that plays, then
    /// has the helper delete the driver and restart Core Audio. The button
    /// shows progress at once; the helper round trip runs off the main thread.
    func removeDriver(settingsStore: SpotiglassSettingsStore?) {
        // Screenshot mode shows the pane on a sample setup; it never touches the real driver.
        guard !isRemovingDriver, !ScreenshotMode.isActive else { return }
        isRemovingDriver = true
        driverWasRemoved = false
        if let settingsStore, settingsStore.settings.equalizer.enabled {
            // The store's observer stops the route as part of this change.
            do {
                try settingsStore.mutate { $0.equalizer.enabled = false }
            } catch {
                SpotiglassLog.error(
                    .settings,
                    "Could not save the EQ switch as off before removing the driver: \(SpotiglassLog.describe(error))")
            }
        }
        guard isStarting else {
            releaseOutputAndRemoveDriver()
            return
        }
        // A switch-on or output change is still running on the route queue and
        // owns the controller until it ends (#604). It sees the switch off then
        // and stops; the removal goes on after that.
        Task { @MainActor [weak self] in
            guard let self else { return }
            // Checked again here: the change may have ended before this task ran.
            if isStarting { await withCheckedContinuation { routeChangeEndWaiters.append($0) } }
            releaseOutputAndRemoveDriver()
        }
    }

    private func releaseOutputAndRemoveDriver() {
        do {
            if routeState.isEngaged {
                do {
                    try stop()
                } catch {
                    // The device the sound was on before the EQ is gone (unplugged
                    // headphones): the release below moves it to another output.
                    SpotiglassLog.info(
                        .playback,
                        "Removing the equalizer driver: switching it off failed (\(SpotiglassLog.describe(error))), moving the sound to another output"
                    )
                }
            }
            try pluginController.releaseOutputForRemoval()
            // The output is off the EQ device now. Saying so before anything else
            // runs keeps a failed stop from putting the switch back on.
            routeState = .disabled
        } catch {
            SpotiglassLog.error(.playback, "Equalizer driver left installed: the output could not leave the EQ device")
            finishDriverRemoval(with: error)
            return
        }
        let controller = pluginController
        Task.detached(priority: .userInitiated) {
            let result = Result { try controller.removeInstalledDriver() }
            await MainActor.run { [weak self] in
                guard let self else { return }
                if case .failure(let error) = result {
                    self.finishDriverRemoval(with: error)
                } else {
                    self.finishDriverRemoval(with: nil)
                }
            }
        }
    }

    private func finishDriverRemoval(with error: Error?) {
        isRemovingDriver = false
        guard let error else {
            driverWasRemoved = true
            requiresBackgroundApproval = false
            routeState = .disabled
            SpotiglassLog.info(.playback, "Equalizer driver removed")
            return
        }
        requiresBackgroundApproval = Self.isBackgroundApprovalFailure(error)
        routeState = .failed(
            error: reportFailure(error, while: "removing the equalizer driver"),
            isEngaged: pluginController.outputIsOnEqualizerDevice
        )
    }

    /// Quitting with the equalizer on: the EQ device only filters while Wax is
    /// open to drive it, and a Mac whose default output is the EQ device after
    /// Wax is deleted or the Mac restarts can end up silent. The output goes
    /// back to the real device; the switch stays on, so the next launch puts
    /// the equalizer back.
    func releaseOutputForQuit() {
        guard !outputReleasedForQuit else { return }
        guard routeState.isEngaged || pluginController.outputIsOnEqualizerDevice else { return }
        let released = pluginController.releaseOutputFromEqualizerDevice(
            fallbackUID: routeState.targetUID ?? pluginController.currentForwardingTargetUID()
        )
        outputReleasedForQuit = true
        SpotiglassLog.info(.playback, "Quitting with the equalizer on; output restored: \(released)")
    }

    /// Quitting while a route change still runs (#604). Releasing the output right away would run
    /// next to it, and the change could put the sound back on the EQ device just before Wax quits.
    /// The release waits until no route change runs any more (one started by a pick made meanwhile
    /// included), then runs on the main actor like any other quit, and `done` follows it. Returns
    /// false when no route change runs, so quitting can go on.
    func releaseOutputForQuitAfterRouteChange(_ done: @escaping @MainActor () -> Void) -> Bool {
        guard isStarting else { return false }
        Task { @MainActor [weak self] in
            guard let self else { return done() }
            while isStarting { await withCheckedContinuation { routeChangeEndWaiters.append($0) } }
            releaseOutputForQuit()
            done()
        }
        return true
    }

    // MARK: - Coefficient updates

    /// Replaces the in-memory mirror and pushes a fresh coefficient frame.
    /// Called by the settings observer when a preset or external document edit
    /// changes the persisted equalizer curve.
    func apply(settings: EqualizerSettings) {
        currentSettings = settings
        publishCoefficients()
    }

    /// Per-slider granular update. Only mutates the in-memory mirror; the
    /// `settings.json` write is the view's responsibility.
    func setPreamp(dB: Float) {
        currentSettings.preamp = EqualizerSettings.clampPreamp(Double(dB))
        publishCoefficients()
    }

    func setBandGain(_ index: Int, dB: Float) {
        guard currentSettings.bands.indices.contains(index) else { return }
        currentSettings.bands[index] = EqualizerSettings.clampGain(Double(dB))
        publishCoefficients()
    }

    // MARK: - Forwarding-target picker

    /// Lists output-only hardware devices the EQ can forward to. Excludes
    /// the Wax EQ device itself. Used by the Settings UI dropdown.
    func availableForwardingTargets() -> [AudioDeviceEnumerator.Device] {
        pluginController.availableForwardingTargets()
    }

    /// Updates where EQ-processed audio is sent. While active, the route stays
    /// non-live until the driver's background watcher confirms the new target.
    /// Before activation this only stores the user's preference for enable().
    func setForwardingTarget(uid: String) async {
        if isStarting {
            // Writing the target file now would swap the router under the running change.
            forwardingTargetPickedDuringRouteChange = uid
            outputDevicePickedDuringRouteChange = nil
            return
        }
        guard routeState.isLive else {
            pluginController.setForwardingTarget(uid: uid)
            return
        }
        let previousTarget = routeState.targetUID
        routeState = .starting(targetUID: previousTarget)
        defer { followSettingsChangedDuringRouteChange() }
        let controller = pluginController
        do {
            let targetUID = try await onRouteQueue { try controller.setForwardingTargetAndWait(uid: uid) }
            routeState = .live(targetUID: targetUID, error: nil)
        } catch {
            turnOffAfterRouteFailure(error)
        }
    }

    /// Makes a hardware selection the EQRouter's target and restores the
    /// virtual device as macOS's default output. This is the user-selection
    /// path used by the playback device menu while EQ is engaged.
    func selectOutputDevice(_ outputDeviceID: AudioObjectID) async {
        guard routeState.isEngaged else { return }
        if isStarting {
            // With the route change off the main actor the menu stays usable meanwhile; the
            // pick is applied once that change has ended instead of being dropped (#604).
            outputDevicePickedDuringRouteChange = outputDeviceID
            forwardingTargetPickedDuringRouteChange = nil
            return
        }
        let previousTarget = routeState.targetUID
        routeState = .starting(targetUID: previousTarget)
        defer { followSettingsChangedDuringRouteChange() }
        let controller = pluginController
        do {
            let targetUID = try await onRouteQueue {
                try controller.routeEqualizerThroughOutputDevice(outputDeviceID)
            }
            routeState = .live(targetUID: targetUID, error: nil)
        } catch {
            turnOffAfterRouteFailure(error)
        }
    }

    /// Handles a default-output change made outside the EQ settings. A
    /// hardware default is adopted as the forwarding target, then the virtual
    /// EQ device is restored as the system default.
    func reconcileSystemDefaultOutputDevice(_ outputDeviceID: AudioObjectID) async {
        // A change that arrives while a route change runs is kept for when it ends (#604).
        guard routeState.isLive || isStarting else { return }
        guard let virtualDeviceID = pluginController.lookupSpotiglassEQDeviceID(),
            outputDeviceID != virtualDeviceID
        else { return }
        await selectOutputDevice(outputDeviceID)
    }

    /// The UID currently written to the target file (whatever the driver
    /// is forwarding to right now). Lets the Settings dropdown reflect the
    /// real on-disk state instead of just the last persisted preference.
    func currentForwardingTargetUID() -> String? {
        pluginController.currentForwardingTargetUID()
    }

    // MARK: - Route health (#587)

    /// Puts the Mac's output back when the live route has stopped processing:
    /// the router gave up on its target or the EQ device disappeared.
    func checkRouteHealth() {
        guard case .live(let targetUID, _) = routeState else {
            consecutiveBrokenRouteReadings = 0
            return
        }
        guard pluginController.routeIsBroken(targetUID: targetUID) else {
            consecutiveBrokenRouteReadings = 0
            return
        }
        // One reading can land in the moment coreaudiod re-lists its devices;
        // a working route must not be torn down for that.
        consecutiveBrokenRouteReadings += 1
        guard consecutiveBrokenRouteReadings >= 2 else { return }
        consecutiveBrokenRouteReadings = 0
        let released = pluginController.releaseOutputFromEqualizerDevice(fallbackUID: targetUID)
        let shown = ErrorReporting.report(
            nil,
            while: "routing sound through the equalizer (it stopped processing)",
            in: .playback,
            context: [
                .public("target", AudioOutputTrace.describe(uid: targetUID)), .public("outputRestored", released),
            ],
            showing: ErrorMessage(message: SpotiglassL10n.string("eq.error.routerStopped"))
        )
        // Still engaged when the output could not be moved, so a later stop retries it.
        routeState = .failed(error: shown, isEngaged: !released)
        if released, let observedSettingsStore { putPersistedSwitchBack(in: observedSettingsStore) }
    }

    /// The equalizer is off (or could not start) but the output may still sit
    /// on the EQ device from an earlier failed run. Puts it back.
    func releaseStrandedOutput() {
        guard !routeState.isEngaged else { return }
        pluginController.releaseStrandedOutput()
    }

    private func turnOffAfterRouteFailure(_ error: Error) {
        // The controller has already tried to take the output off the EQ
        // device. If it did, the equalizer is off and the line says why; if
        // not, it stays engaged so a later stop retries the restore.
        let stillOnEqualizerDevice = pluginController.outputIsOnEqualizerDevice
        routeState = .failed(
            error: reportFailure(error, while: "changing the equalizer's route"),
            isEngaged: stillOnEqualizerDevice
        )
        // A failed forwarding-target change arrives here from inside a settings change.
        if !stillOnEqualizerDevice, let observedSettingsStore {
            putPersistedSwitchBack(in: observedSettingsStore)
        }
    }

    private func updateRouteHealthTimer() {
        if routeState.isLive {
            guard routeHealthTimer == nil else { return }
            let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.checkRouteHealth() }
            }
            RunLoop.main.add(timer, forMode: .common)
            routeHealthTimer = timer
        } else {
            routeHealthTimer?.invalidate()
            routeHealthTimer = nil
        }
    }

    // MARK: - Internals

    private func onRouteQueue<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            routeQueue.async { continuation.resume(with: Result(catching: work)) }
        }
    }

    /// The switch and the target can change while a route change runs off
    /// the main actor. Once it has ended, the route follows what they say now.
    private func followSettingsChangedDuringRouteChange() {
        let pickedTarget = forwardingTargetPickedDuringRouteChange
        let pickedDevice = outputDevicePickedDuringRouteChange
        forwardingTargetPickedDuringRouteChange = nil
        outputDevicePickedDuringRouteChange = nil
        defer {
            let waiters = routeChangeEndWaiters
            routeChangeEndWaiters = []
            for waiter in waiters { waiter.resume() }
        }
        if let settingsStore = observedSettingsStore, !settingsStore.settings.equalizer.enabled,
            routeState.isEngaged
        {
            do {
                try stop()
            } catch {
                SpotiglassLog.error(
                    .playback, "Switching the equalizer off after it started failed: \(SpotiglassLog.describe(error))")
                putPersistedSwitchBack(in: settingsStore)
            }
        }
        guard case .live(let targetUID, _) = routeState else {
            // The equalizer is off now (switched off meanwhile, or it could not start), and
            // putting the sound back chose the device from before. A device picked meanwhile is
            // where the sound should go, as if the equalizer had been off when it was picked.
            if let pickedDevice, !routeState.isEngaged { moveOutput(to: pickedDevice) }
            return
        }
        if let settingsStore = observedSettingsStore, !settingsStore.settings.equalizer.enabled { return }
        if let pickedDevice {
            Task { @MainActor [weak self] in await self?.selectOutputDevice(pickedDevice) }
        } else if let pickedTarget, !pickedTarget.isEmpty, pickedTarget != targetUID {
            Task { @MainActor [weak self] in await self?.setForwardingTarget(uid: pickedTarget) }
        }
    }

    private func moveOutput(to outputDeviceID: AudioObjectID) {
        guard outputDeviceID != pluginController.lookupSpotiglassEQDeviceID() else { return }
        do {
            try pluginController.setDefaultOutputDevice(to: outputDeviceID)
        } catch {
            SpotiglassLog.error(
                .playback,
                "Could not move the output to the device picked while the equalizer was starting: \(SpotiglassLog.describe(error))"
            )
        }
    }

    private var isStarting: Bool {
        if case .starting = routeState { return true }
        return false
    }

    private static func isBackgroundApprovalFailure(_ error: Error) -> Bool {
        guard let pluginError = error as? EqualizerHALPluginError else { return false }
        if case .driverInstallApprovalRequired = pluginError { return true }
        return false
    }

    /// Logs an equalizer failure once and returns the line Settings shows (#608). The OSStatus,
    /// the bundle name and helper diagnostics are kept off the settings pane, so the log is
    /// where a bug report picks them up (#186). The error is kept, not its sentence, so the
    /// line follows a language switch (#571).
    private func reportFailure(_ error: Error, while operation: String) -> DisplayError {
        var details: String?
        if let pluginError = error as? EqualizerHALPluginError {
            details = pluginError.diagnosticDetails
        } else if let installError = error as? EqualizerDriverInstallError {
            details = installError.diagnosticDetails
        }
        return ErrorReporting.report(
            error,
            while: operation,
            in: .playback,
            context: details.map { [.public("details", $0)] } ?? [],
            // The equalizer's own errors are sentences in the app's language; anything else
            // gets the general one, not a raw system sentence.
            showing: ErrorMessage(
                message: (error as? LocalizedError)?.errorDescription
                    ?? SpotiglassL10n.string("eq.error.coreAudioStatus"))
        )
    }

    private func publishCoefficients() {
        let sampleRate = sampleRateProvider.activeSampleRate
        let frame = EQCoefficientFrame.build(
            settings: currentSettings,
            sampleRateHz: sampleRate
        )
        coefficientPublisher.write(frame)
    }
}
