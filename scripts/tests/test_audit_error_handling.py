"""
Tests for scripts/audit-error-handling.sh (#607) and the driver half of
scripts/eq-mic-permission-audit.sh.

Each rule gets a fixture built from a real site on main that the audit issue
named (try? cache.loadPinnedItems, a catch that only sets a flag, the driver's
(void)AudioObjectSetPropertyData, error.localizedDescription in the settings
store, ...). The audit must fail on it as new code, naming the file, line and
rule; let it through once it is in the baseline; and fail again when a second
copy appears or when the baseline lists a site that is gone.

Run from the repository root:  python3 -m unittest discover -s scripts/tests
"""
import json
import shutil
import subprocess
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
AUDIT = REPO / 'scripts' / 'audit_error_handling.py'
MIC_AUDIT = REPO / 'scripts' / 'eq-mic-permission-audit.sh'
BASELINE = 'scripts/error-handling-baseline.json'


class Fixture(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.root)
        (self.root / 'scripts').mkdir()
        self.write(BASELINE, '[]\n')

    def write(self, rel, text):
        p = self.root / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(textwrap.dedent(text))

    def audit(self, *args):
        r = subprocess.run([sys.executable, str(AUDIT), '--root', str(self.root), *args],
                           capture_output=True, text=True)
        return r.returncode, r.stdout + r.stderr

    def assertFinding(self, rel, line, rule):
        code, out = self.audit()
        self.assertEqual(code, 1, out)
        self.assertIn('%s:%d: [%s]' % (rel, line, rule), out)

    def assertClean(self):
        code, out = self.audit()
        self.assertEqual(code, 0, out)


class RulesFailOnNewCode(Fixture):
    def test_try_without_reason(self):
        self.write('Spotiglass/Pinning/PinStore.swift', '''\
            func load() {
                pinned = (try? cache.loadPinnedItems()) ?? []
            }
            ''')
        self.assertFinding('Spotiglass/Pinning/PinStore.swift', 2, 'try-reason')

    def test_try_with_reason_on_same_line_or_line_above_passes(self):
        self.write('Spotiglass/Pinning/PinStore.swift', '''\
            func load() {
                try? handle.close() // try?: the file is moved next; a failed close only leaks a descriptor
                // try?: best-effort cleanup, nothing depends on it
                try? FileManager.default.removeItem(at: url)
            }
            ''')
        self.assertClean()

    def test_an_unrelated_comment_is_not_a_reason(self):
        self.write('Spotiglass/Pinning/PinStore.swift', '''\
            func load() {
                // Load the pins.
                pinned = (try? cache.loadPinnedItems()) ?? []
            }
            ''')
        self.assertFinding('Spotiglass/Pinning/PinStore.swift', 3, 'try-reason')

    def test_try_inside_a_string_or_comment_is_ignored_but_not_inside_interpolation(self):
        self.write('Spotiglass/Views/Help.swift', '''\
            let help = "use try? sparingly" // a try? here is fine
            let shown = "\\(try? store.load())"
            ''')
        code, out = self.audit()
        self.assertEqual(code, 1, out)
        self.assertIn('Spotiglass/Views/Help.swift:2: [try-reason]', out)
        self.assertNotIn('Help.swift:1:', out)

    def test_catch_that_drops_the_error(self):
        self.write('Spotiglass/Settings/Store.swift', '''\
            func save() {
                do {
                    try settingsStore.mutate { $0.volume = 1 }
                } catch {
                    didFail = true
                }
            }
            ''')
        self.assertFinding('Spotiglass/Settings/Store.swift', 4, 'catch-drops-error')

    def test_empty_catch_fails_even_with_a_comment(self):
        self.write('Spotiglass/Playback/Lyrics.swift', '''\
            func scroll() async {
                do { try await Task.sleep(for: .seconds(1)) } catch {
                    // Cancellation is the normal path.
                }
            }
            ''')
        self.assertFinding('Spotiglass/Playback/Lyrics.swift', 2, 'catch-drops-error')

    def test_catch_that_logs_rethrows_or_hands_on_passes(self):
        self.write('Spotiglass/Services/Client.swift', '''\
            func a() throws {
                do { try x() } catch { SpotiglassLog.error(.api, "x failed: \\(SpotiglassLog.describe(error))") }
                do { try x() } catch { throw MyError.wrapped }
                do { try x() } catch { logRequestFailure(error: error) }
                do { try x() } catch { continuation.resume(throwing: error) }
                do { try x() } catch { completion(.failure(error)) }
                do { try x() } catch is CancellationError { return }
            }
            ''')
        self.assertClean()

    def test_print_in_swift(self):
        self.write('SpotiglassEQPrivilegedHelper/main.swift', 'print("helper started")\n')
        self.assertFinding('SpotiglassEQPrivilegedHelper/main.swift', 1, 'print-logging')
        self.write('SpotiglassEQPrivilegedHelper/main.swift', 'NSLog("helper started")\n')
        self.assertFinding('SpotiglassEQPrivilegedHelper/main.swift', 1, 'print-logging')

    def test_print_in_driver_unless_behind_the_debug_flag(self):
        self.write('SpotiglassEQDriver/Plugin.cpp', '''\
            #if defined(SPOTIGLASS_EQ_DEBUG)
            fprintf(stderr, "StartIO\\n");
            #endif
            static void f() { snprintf(buf, sizeof buf, "%d", 1); }
            ''')
        self.assertClean()
        self.write('SpotiglassEQDriver/Plugin.cpp', '''\
            #if defined(SPOTIGLASS_EQ_DEBUG)
            #else
            fprintf(stderr, "StartIO\\n");
            #endif
            ''')
        self.assertFinding('SpotiglassEQDriver/Plugin.cpp', 3, 'print-logging')

    def test_blocking_wait_in_the_app(self):
        self.write('Spotiglass/Playback/Eq.swift', '''\
            func waitForDevice() {
                Thread.sleep(forTimeInterval: 0.05)
                _ = semaphore.wait(timeout: .now() + 30)
                try await sleep(delay)
            }
            ''')
        code, out = self.audit()
        self.assertEqual(code, 1, out)
        self.assertIn('Spotiglass/Playback/Eq.swift:2: [blocking-wait]', out)
        self.assertIn('Spotiglass/Playback/Eq.swift:3: [blocking-wait]', out)
        self.assertNotIn('Eq.swift:4:', out)  # an async sleep doesn't block

    def test_module_qualified_print_is_still_print(self):
        self.write('SpotiglassEQPrivilegedHelper/main.swift', 'Swift.print("helper started")\n')
        self.assertFinding('SpotiglassEQPrivilegedHelper/main.swift', 1, 'print-logging')

    def test_debug_block_only_counts_when_the_flag_is_required(self):
        self.write('SpotiglassEQDriver/Plugin.cpp', '''\
            #if defined(SPOTIGLASS_EQ_DEBUG) || defined(NDEBUG)
            fprintf(stderr, "StartIO\\n");
            #endif
            #if defined(SPOTIGLASS_EQ_DEBUG) && VERBOSE
            fprintf(stderr, "Mix\\n");
            #endif
            ''')
        code, out = self.audit()
        self.assertEqual(code, 1, out)
        self.assertIn('SpotiglassEQDriver/Plugin.cpp:2: [print-logging]', out)
        self.assertNotIn('Plugin.cpp:5:', out)

    def test_wait_wrapped_over_lines(self):
        self.write('Spotiglass/Playback/Eq.swift', '''\
            func waitForDevice() {
                _ = semaphore.wait(
                    timeout: .now() + 30
                )
            }
            ''')
        self.assertFinding('Spotiglass/Playback/Eq.swift', 2, 'blocking-wait')

    def test_catch_pattern_wrapped_over_lines(self):
        self.write('Spotiglass/Services/Client.swift', '''\
            func a() {
                do { try x() } catch let error as NSError
                    where error.code == 7 {}
            }
            ''')
        self.assertFinding('Spotiglass/Services/Client.swift', 2, 'catch-drops-error')

    def test_an_injected_log_closure_is_logging(self):
        # AppBundleMigration logs through its `log: (String) -> Void` parameter.
        self.write('Spotiglass/Infrastructure/AppBundleMigration.swift', '''\
            func migrate() {
                do { try move() } catch {
                    log("Wax bundle rename deferred: \\(error)")
                }
            }
            ''')
        self.assertClean()

    def test_driver_print_wrapped_over_lines(self):
        self.write('SpotiglassEQDriver/Plugin.cpp', '''\
            static void f() {
                fprintf(
                    stderr, "StartIO\\n");
            }
            ''')
        self.assertFinding('SpotiglassEQDriver/Plugin.cpp', 2, 'print-logging')

    def test_module_qualified_sleep_and_status_drop(self):
        self.write('Spotiglass/Playback/Eq.swift', '''\
            func settle() {
                Darwin.usleep(50_000)
                _ = CoreAudio.AudioObjectSetPropertyData(id, &address, 0, nil, size, &value)
            }
            ''')
        code, out = self.audit()
        self.assertEqual(code, 1, out)
        self.assertIn('Spotiglass/Playback/Eq.swift:2: [blocking-wait]', out)
        self.assertIn('Spotiglass/Playback/Eq.swift:3: [ignored-status]', out)

    def test_catch_pattern_wrapped_over_many_lines(self):
        self.write('Spotiglass/Services/Client.swift', '''\
            func a() {
                do { try x() } catch let error as NSError
                    where error.domain == NSCocoaErrorDomain
                        && error.code == 7
                        && retries > 0
                        && !cancelled {
                    return
                }
            }
            ''')
        self.assertFinding('Spotiglass/Services/Client.swift', 2, 'catch-drops-error')

    def test_logging_a_nested_cleanup_error_does_not_cover_the_outer_one(self):
        self.write('Spotiglass/Persistence/Store.swift', '''\
            func save() {
                do { try write() } catch {
                    do { try removeTemporaryFile() } catch {
                        SpotiglassLog.error(.persistence, "cleanup failed: \\(SpotiglassLog.describe(error))")
                    }
                }
            }
            ''')
        code, out = self.audit()
        self.assertEqual(code, 1, out)
        self.assertIn('Spotiglass/Persistence/Store.swift:2: [catch-drops-error]', out)
        self.assertNotIn('Store.swift:3:', out)

    def test_core_audio_call_as_a_whole_statement_drops_its_status(self):
        # Deleting the (void) from the driver's AudioObjectSetPropertyData must not
        # count as fixing it.
        self.write('SpotiglassEQDriver/EQRouter.cpp', '''\
            static void stop(Router* router) {
                if (router->started)
                    AudioDeviceStop(router->device, router->ioProc);
                AudioObjectSetPropertyData(
                    target, &addr, 0, nullptr, sizeof(want), &want);
                OSStatus status =
                    AudioDeviceStart(router->device, router->ioProc);
                if (AudioDeviceStop(router->device, router->ioProc) != noErr) { log(); }
                WriteRouterStatus("ready", uid, 0);
                if (router->started) AudioDeviceStop(router->device, router->ioProc);
                if (ok) { gPlugin.host->PropertiesChanged(gPlugin.host, id, 1, &addr); }
                (void)AudioDeviceStart(router->device, router->ioProc);
                return AudioDeviceStart(router->device, router->ioProc);
            }
            ''')
        code, out = self.audit()
        self.assertEqual(code, 1, out)
        self.assertIn('SpotiglassEQDriver/EQRouter.cpp:3: [ignored-status]', out)
        self.assertIn('SpotiglassEQDriver/EQRouter.cpp:4: [ignored-status]', out)
        self.assertIn('SpotiglassEQDriver/EQRouter.cpp:10: [ignored-status]', out)
        self.assertIn('SpotiglassEQDriver/EQRouter.cpp:11: [ignored-status]', out)
        self.assertIn('SpotiglassEQDriver/EQRouter.cpp:12: [ignored-status]', out)
        for line in (7, 8, 9, 13):
            self.assertNotIn('EQRouter.cpp:%d:' % line, out)

    def test_formatting_the_error_is_not_logging_it(self):
        # SpotiglassLog.describe(error) only builds a string; a catch that puts it
        # on screen still drops the error.
        self.write('Spotiglass/Settings/SettingsView.swift', '''\
            func save() {
                do { try store.save() } catch {
                    message = SpotiglassLog.describe(error)
                }
            }
            ''')
        self.assertFinding('Spotiglass/Settings/SettingsView.swift', 2, 'catch-drops-error')

    def test_the_helper_and_the_log_file_log_with_their_own_loggers(self):
        # The privileged helper logs with helperLog and the log file sink with
        # diagnostics (both os.Logger), as in their real catches on main.
        self.write('SpotiglassEQPrivilegedHelper/main.swift', '''\
            func clean() {
                do { try fileManager.removeItem(at: temporaryURL) } catch {
                    helperLog.error("Could not remove the temporary copy: \\(String(describing: error), privacy: .public)")
                }
            }
            ''')
        self.write('Spotiglass/Infrastructure/SpotiglassLog.swift', '''\
            func rotate() {
                do { try moveItem(url, earlierURL) } catch {
                    diagnostics.error("Could not move the log aside (\\(String(describing: error), privacy: .public))")
                }
            }
            ''')
        self.assertClean()

    def test_localized_description_shown_but_fine_inside_a_log_call(self):
        self.write('Spotiglass/Settings/SpotiglassSettingsStore.swift', '''\
            func save() {
                SpotiglassLog.error(
                    .settings,
                    "Could not save: \\(error.localizedDescription)"
                )
                lastError = error.localizedDescription
            }
            ''')
        code, out = self.audit()
        self.assertEqual(code, 1, out)
        self.assertIn('SpotiglassSettingsStore.swift:6: [localized-text]', out)
        self.assertNotIn('SpotiglassSettingsStore.swift:4: [localized-text]', out)
        # In the log it is still the error written raw (#974).
        self.assertIn('SpotiglassSettingsStore.swift:4: [raw-error-log]', out)

    def test_raw_error_in_a_log_line(self):
        # Real sites from #974: each wrote the error as it prints, so a MusicKit or Spotify
        # request print with its token went into spotiglass.log.
        self.write('Spotiglass/Services/AppleMusicPinAliases.swift', '''\
            func lookUp() async {
                do {
                    try await search()
                } catch {
                    SpotiglassLog.error(SpotiglassLog.pinning, "Album identity search failed: \\(error.localizedDescription)")
                    SpotiglassLog.error(.playback, "sound watch for \\(command) stopped: \\(error)")
                    SpotiglassLog.error(.api, "Spotify request failed: \\(String(describing: error))")
                }
                do {
                    try await transfer()
                } catch let transferError where retryable(transferError) {
                    SpotiglassLog.error(
                        .playback, "transferPlayback PUT failed play=\\(play) error=\\(transferError)")
                } catch let refusal {
                    SpotiglassLog.error(.playback, "refused (\\(refusal as NSError))")
                }
            }
            ''')
        code, out = self.audit()
        self.assertEqual(code, 1, out)
        for line in (5, 6, 7, 13, 15):
            self.assertIn('AppleMusicPinAliases.swift:%d: [raw-error-log]' % line, out)

    def test_error_through_describe_in_a_log_line_passes(self):
        self.write('Spotiglass/Services/AppleMusicPinAliases.swift', '''\
            func lookUp() async {
                do {
                    try await search()
                } catch let failure {
                    SpotiglassLog.error(
                        SpotiglassLog.pinning,
                        "Album identity search failed (\\(errorCount) so far): \\(SpotiglassLog.describe(failure))")
                    SpotiglassLog.info(.api, "Lyrics failed (\\(Self.logKind(of: failure)))")
                    SpotiglassLog.error(.playback, "\\(failureText) (OSStatus \\(status))")
                }
            }
            ''')
        self.assertClean()

    def test_reporting_the_error_is_handling_it(self):
        # The browser's load used to set `.error(displayError(for:))` and log nothing (#608).
        self.write('Spotiglass/Browsing/Load.swift', '''\
            func load() async {
                do {
                    try await api.load()
                } catch {
                    detailState = .error(Self.reportedError(error, while: "loading playlist songs"))
                }
                do {
                    try await api.save()
                } catch {
                    toast = ErrorReporting.report(error, while: "saving", in: .browsing, showing: message)
                }
            }
            ''')
        self.assertClean()

    def test_an_error_held_as_text_in_a_view_model(self):
        # SpotiglassSettingsStore.lastError and the equalizer's save sheet before #608.
        self.write('Spotiglass/Settings/Store.swift', '''\
            final class Store: ObservableObject {
                @Published var lastError: String?
                @Published private(set) var saveFailure: LocalizedText?
                private static var genericFailureMessage: String { "x" }
                var errorDescription: String? { nil }
                let shown: DisplayError?
            }
            ''')
        code, out = self.audit()
        self.assertEqual(code, 1, out)
        self.assertIn('Spotiglass/Settings/Store.swift:2: [string-error]', out)
        self.assertIn('Spotiglass/Settings/Store.swift:3: [string-error]', out)
        self.assertNotIn('Store.swift:4:', out)
        self.assertNotIn('Store.swift:5:', out)
        self.assertNotIn('Store.swift:6:', out)

    def test_a_view_state_error_held_as_text(self):
        self.write('Spotiglass/Settings/Sheet.swift', '''\
            struct Sheet: View {
                @State private var saveSheetError: String?
                @Binding var error: String?
                var body: some View { EmptyView() }
            }
            ''')
        code, out = self.audit()
        self.assertEqual(code, 1, out)
        self.assertIn('Sheet.swift:2: [string-error]', out)
        self.assertIn('Sheet.swift:3: [string-error]', out)

    def test_text_errors_outside_views_and_models_are_wire_data(self):
        # An OAuth response's `error` field is what the server sent, not a screen.
        self.write('Spotiglass/Auth/TokenResponse.swift', '''\
            struct TokenErrorResponse: Decodable {
                let error: String
            }
            ''')
        self.assertClean()

    def test_a_failure_held_as_text_under_any_name(self):
        # The pins store and the shortcut rows before #770 (#772): neither name says error.
        self.write('Spotiglass/Pinning/PinnedItemsStore.swift', '''\
            final class PinnedItemsStore: ObservableObject {
                @Published private(set) var fileNotice: LocalizedText?
                func load() {
                    do {
                        try read()
                    } catch {
                        fileNotice = LocalizedText(SpotiglassL10n.string("browser.pinned.notSaved"), comparedByKey: "x")
                    }
                }
            }
            ''')
        self.write('Spotiglass/CommandPalette/KeymapStore.swift', '''\
            final class KeymapStore: ObservableObject {
                @Published private(set) var unusableRows: [Row] = []
                var unusableRowsText: LocalizedText? {
                    guard !unusableRows.isEmpty else { return nil }
                    return LocalizedText(SpotiglassL10n.format("keymap.unusableRows", unusableRows.count))
                }
                private func apply(_ rows: [Row]) {
                    var unusable: [Row] = []
                    for row in rows {
                        do {
                            try check(row)
                        } catch {
                            unusable.append(row)
                        }
                    }
                    unusableRows = unusable
                }
            }
            ''')
        code, out = self.audit()
        self.assertEqual(code, 1, out)
        self.assertIn('Spotiglass/Pinning/PinnedItemsStore.swift:2: [string-error]', out)
        self.assertIn('Spotiglass/CommandPalette/KeymapStore.swift:3: [string-error]', out)
        self.assertEqual(out.count('[string-error]'), 2, out)

    def test_text_set_next_to_an_error_log_is_a_failure(self):
        self.write('Spotiglass/Settings/Store.swift', '''\
            final class Store: ObservableObject {
                @Published private(set) var backupNotice: LocalizedText?
                func save() {
                    guard copied else {
                        SpotiglassLog.error(.settings, "could not copy the file")
                        backupNotice = LocalizedText(SpotiglassL10n.string("settings.notSaved"))
                        return
                    }
                }
            }
            ''')
        self.assertFinding('Spotiglass/Settings/Store.swift', 2, 'string-error')

    def test_a_plain_literal_set_in_a_catch_is_a_failure(self):
        # LocalizedText takes a string literal; the literal is the failure's text.
        self.write('Spotiglass/Pinning/PinnedItemsStore.swift', '''\
            final class PinnedItemsStore: ObservableObject {
                @Published private(set) var fileNotice: LocalizedText?
                @Published private(set) var lastFile: String = ""
                func load() {
                    do {
                        try read()
                    } catch {
                        lastFile = ""  // cleared, "nothing" to show
                        fileNotice = "Couldn't read the pins"
                    }
                }
            }
            ''')
        code, out = self.audit()
        self.assertEqual(code, 1, out)
        self.assertIn('Spotiglass/Pinning/PinnedItemsStore.swift:2: [string-error]', out)
        self.assertEqual(out.count('[string-error]'), 1, out)

    def test_failure_text_on_the_next_line_or_behind_an_observer(self):
        self.write('Spotiglass/Pinning/PinnedItemsStore.swift', '''\
            final class PinnedItemsStore: ObservableObject {
                @Published private(set) var fileNotice: LocalizedText?
                var keptCopyNotice: LocalizedText? {
                    didSet { objectWillChange.send() }
                }
                func load() {
                    do {
                        try read()
                    } catch {
                        SpotiglassLog.error(.pins, "could not read: \\(error)")
                        fileNotice =
                            LocalizedText(SpotiglassL10n.string("browser.pinned.notSaved"))
                        keptCopyNotice = "Kept a copy"
                    }
                }
            }
            ''')
        code, out = self.audit()
        self.assertEqual(code, 1, out)
        self.assertIn('Spotiglass/Pinning/PinnedItemsStore.swift:2: [string-error]', out)
        self.assertIn('Spotiglass/Pinning/PinnedItemsStore.swift:3: [string-error]', out)
        self.assertEqual(out.count('[string-error]'), 2, out)

    def test_rows_added_with_plus_equals_are_collected_failures(self):
        self.write('Spotiglass/CommandPalette/KeymapStore.swift', '''\
            final class KeymapStore: ObservableObject {
                @Published private(set) var unusableRows: [Row] = []
                var unusableRowsText: LocalizedText? {
                    unusableRows.isEmpty ? nil : LocalizedText(SpotiglassL10n.format("keymap.unusableRows", unusableRows.count))
                }
                private func apply(_ rows: [Row]) {
                    var unusable: [Row] = []
                    for row in rows {
                        do {
                            try check(row)
                        } catch {
                            unusable += [row]
                        }
                    }
                    unusableRows = unusable
                }
            }
            ''')
        code, out = self.audit()
        self.assertEqual(code, 1, out)
        self.assertIn('Spotiglass/CommandPalette/KeymapStore.swift:3: [string-error]', out)
        self.assertEqual(out.count('[string-error]'), 1, out)

    def test_a_catch_local_copied_into_its_property_is_a_failure(self):
        self.write('Spotiglass/Browse/Store.swift', '''\
            final class Store: ObservableObject {
                @Published var title: String
                init(title: String) {
                    self.title = title
                }
                func load() {
                    do {
                        try read()
                    } catch {
                        SpotiglassLog.error(.api, "read failed")
                        let title = "Read failed"
                        self.title = title
                    }
                }
            }
            ''')
        code, out = self.audit()
        self.assertEqual(code, 1, out)
        self.assertIn('Spotiglass/Browse/Store.swift:2: [string-error]', out)
        self.assertEqual(out.count('[string-error]'), 1, out)

    def test_typed_locals_and_weak_self_writes_are_tracked(self):
        self.write('Spotiglass/Pinning/PinnedItemsStore.swift', '''\
            final class PinnedItemsStore: ObservableObject {
                @Published private(set) var fileNotice: LocalizedText?
                @Published private(set) var keptCopyNotice: LocalizedText?
                func load() {
                    do {
                        try read()
                    } catch {
                        SpotiglassLog.error(.pins, "could not read")
                        let message: LocalizedText = "Couldn't read the pins"
                        fileNotice = message
                    }
                    Task { [weak self] in
                        do {
                            try await copy()
                        } catch {
                            SpotiglassLog.error(.pins, "could not copy")
                            self?.keptCopyNotice = "Kept a copy"
                        }
                    }
                }
            }
            ''')
        code, out = self.audit()
        self.assertEqual(code, 1, out)
        self.assertIn('Spotiglass/Pinning/PinnedItemsStore.swift:2: [string-error]', out)
        self.assertIn('Spotiglass/Pinning/PinnedItemsStore.swift:3: [string-error]', out)
        self.assertEqual(out.count('[string-error]'), 2, out)

    def test_nested_blocks_and_report_wrappers_are_not_failures(self):
        # Text in an `if` past a function-level warning isn't that warning's failure; a
        # nested cancellation stays exempt inside an outer catch; a type's own wrapper
        # around ErrorReporting.report returns the DisplayError the rule asks for.
        self.write('Spotiglass/Settings/Store.swift', '''\
            final class Store: ObservableObject {
                @Published var title: String = ""
                @Published var notice: String?
                @Published var lastError: DisplayError?
                var bannerTitle: String? { lastError?.title }
                func refresh(_ items: [Item]) {
                    SpotiglassLog.warning(.settings, "refreshing after a stale read")
                    if !items.isEmpty {
                        title = "Updated"
                    }
                }
                func save() async {
                    do {
                        try await write()
                    } catch {
                        do {
                            try await retry()
                        } catch is CancellationError {
                            notice = "Cancelled"
                        }
                        lastError = reportFileError(error, while: "saving")
                    }
                }
            }
            ''')
        self.assertClean()

    def test_only_report_calls_that_return_a_display_error_are_exempt(self):
        # `reportText(...)` could return a String: only ErrorReporting.report, the
        # known wrappers and report...Error(...) hand back a DisplayError (#925).
        self.write('Spotiglass/Settings/Store.swift', '''\
            final class Store: ObservableObject {
                @Published var notice: String?
                @Published var lastError: DisplayError?
                var lastMessage: String? { lastError?.title }
                func save() {
                    do {
                        try write()
                    } catch {
                        lastError = reportSaveError(error, while: "saving")
                        notice = reportText(error, while: "saving")
                    }
                }
            }
            ''')
        code, out = self.audit()
        self.assertEqual(code, 1, out)
        self.assertIn('Spotiglass/Settings/Store.swift:2: [string-error]', out)
        # Reading the DisplayError reportSaveError(...) returned is the fix, not text.
        self.assertNotIn('Store.swift:4:', out)

    def test_a_log_in_one_switch_case_does_not_cover_its_siblings(self):
        # Cases share the switch's braces, not its path: text set in a sibling of a
        # logged case is not failure text, text set in the logged case is (#925).
        self.write('Spotiglass/Browse/Store.swift', '''\
            final class Store: ObservableObject {
                @Published var title: String = ""
                @Published var notice: String?
                func show(_ state: State) {
                    switch state {
                    case .loaded(let name):
                        title = "Loaded \\(name)"
                        if case .pinned = kind {
                            title = "Pinned"
                        }
                    case .failed:
                        SpotiglassLog.error(.api, "load failed")
                        notice = "Couldn't load"
                    @unknown default:
                        title = "Unknown"
                    }
                }
            }
            ''')
        code, out = self.audit()
        self.assertEqual(code, 1, out)
        self.assertIn('Spotiglass/Browse/Store.swift:3: [string-error]', out)
        self.assertNotIn('Store.swift:2:', out)

    def test_a_local_in_a_logged_case_does_not_reach_its_siblings(self):
        # `text` declared in the logged case is not the `text` bound by a sibling
        # case: copying the sibling's isn't copying a failure (#925).
        self.write('Spotiglass/Browse/Store.swift', '''\
            final class Store: ObservableObject {
                @Published var notice: String?
                func show(_ state: State) {
                    switch state {
                    case .failed:
                        SpotiglassLog.error(.api, "load failed")
                        let text = "Couldn't load"
                        retry(label: text)
                    case .loaded(let text):
                        notice = text
                    }
                }
            }
            ''')
        self.assertClean()

    def test_a_case_after_a_bare_guard_is_not_a_switch_label(self):
        self.write('Spotiglass/Browse/Store.swift', '''\
            final class Store: ObservableObject {
                @Published var notice: String?
                func show(_ state: State) {
                    switch state {
                    case .failed(let error):
                        SpotiglassLog.error(.api, "load failed")
                        guard
                            case .offline = error
                        else { return }
                        notice = "Couldn't load"
                    default:
                        break
                    }
                }
            }
            ''')
        self.assertFinding('Spotiglass/Browse/Store.swift', 2, 'string-error')

    def test_a_condition_line_starting_with_case_is_not_a_switch_label(self):
        # swift-format breaks `if let x = y, case .a = x {` before `case`: that line
        # continues a condition, so the logged case still reaches past it (#925).
        self.write('Spotiglass/Browse/Store.swift', '''\
            final class Store: ObservableObject {
                @Published var notice: String?
                func show(_ state: State) {
                    switch state {
                    case .failed(let error):
                        SpotiglassLog.error(.api, "load failed")
                        if let failure = error as? APIError,
                            case .offline = failure
                        {
                            retry()
                        }
                        notice = "Couldn't load"
                    default:
                        break
                    }
                }
            }
            ''')
        self.assertFinding('Spotiglass/Browse/Store.swift', 2, 'string-error')

    def test_text_copied_from_a_display_error_into_a_stored_property_is_a_failure(self):
        # Reading the DisplayError's text in a getter is fine; storing a copy of it
        # from a catch keeps the failure as text again (#925).
        self.write('Spotiglass/Browse/Store.swift', '''\
            final class Store: ObservableObject {
                @Published var error: DisplayError?
                @Published var notice: String?
                func load() {
                    do {
                        try read()
                    } catch {
                        self.error = ErrorReporting.report(error, while: "loading", in: .browsing)
                        notice = self.error?.title
                    }
                }
            }
            ''')
        self.assertFinding('Spotiglass/Browse/Store.swift', 3, 'string-error')

    def test_locals_counters_and_cancellation_are_not_failures(self):
        # A catch-local `title` only logged is not the model's `title`; a retry counter
        # isn't text; an init copying its parameter isn't a copy of that local; a
        # cancelled task isn't a failure, even when it logs.
        self.write('Spotiglass/Browse/Store.swift', '''\
            final class Store: ObservableObject {
                @Published var title: String = ""
                @Published var notice: String?
                @Published var error: DisplayError?
                private var retryCount = 0
                private var retryDelay = 0.0
                var retryLabel: String { "\\(retryCount) after \\(retryDelay)" }
                init(title: String) {
                    self.title = title
                }
                class func make() -> Store {
                    let label: String = "x"
                    return Store(label)
                }
                func load() async {
                    do {
                        try await read()
                    } catch is CancellationError {
                        if verbose {
                            SpotiglassLog.warning(.api, "cancelled")
                            notice = "Cancelled"
                        }
                    } catch {
                        let title = "Read failed"
                        retryCount += 1
                        retryDelay += 0.5
                        SpotiglassLog.error(.api, "\\(title): \\(SpotiglassLog.describe(error))")
                        self.error = ErrorReporting.report(error, while: "loading", in: .browsing)
                    }
                }
            }
            ''')
        self.assertClean()

    def test_text_read_from_a_display_error_is_not_a_failure(self):
        # Holding the DisplayError is what the rule asks for; text read from it is fine.
        self.write('Spotiglass/Browse/Store.swift', '''\
            final class Store: ObservableObject {
                @Published var error: DisplayError?
                var bannerTitle: String? { error?.title }
                func load() {
                    do {
                        try read()
                    } catch {
                        self.error = ErrorReporting.report(error, while: "loading", in: .browsing)
                    }
                }
            }
            ''')
        self.assertClean()

    def test_plain_text_in_a_view_model_is_not_a_failure(self):
        # A catch that also resets the query, and text shown next to an info log, are not
        # failures (the palette's search keeps its query through a failed search).
        self.write('Spotiglass/CommandPalette/Palette.swift', '''\
            final class Palette: ObservableObject {
                @Published var query: String = ""
                private var cachedQuery: String?
                @Published var title: String = ""
                @Published var error: DisplayError?
                var heading: String { cachedQuery ?? query }
                func search(_ text: String) async {
                    do {
                        try await run(text)
                        title = "Results"
                        SpotiglassLog.info(.api, "searched")
                    } catch {
                        cachedQuery = text
                        self.error = ErrorReporting.report(error, while: "searching", in: .browsing)
                    }
                }
                func describe() -> String {
                    let message: String = "x"
                    return message
                }
            }
            ''')
        self.assertClean()

    def test_ignored_core_audio_status(self):
        self.write('SpotiglassEQDriver/SpotiglassEQPlugin.cpp', '''\
            static void sync() {
                (void)AudioObjectSetPropertyData(
                    target, &addr, 0, nullptr, sizeof(want), &want
                );
                (void)fmt;
            }
            ''')
        self.assertFinding('SpotiglassEQDriver/SpotiglassEQPlugin.cpp', 2, 'ignored-status')
        self.write('Spotiglass/Playback/Output.swift', '_ = AudioObjectSetPropertyData(id, &address, 0, nil, size, &value)\n')
        self.assertFinding('Spotiglass/Playback/Output.swift', 1, 'ignored-status')


class Baseline(Fixture):
    SITE = '''\
        func load() {
            pinned = (try? cache.loadPinnedItems()) ?? []
        }
        '''

    def baseline(self):
        return json.loads((self.root / BASELINE).read_text())

    def test_known_site_passes_but_a_new_copy_does_not(self):
        self.write('Spotiglass/Pinning/PinStore.swift', self.SITE)
        self.audit('--write-full-baseline')
        self.assertClean()
        self.write('Spotiglass/Pinning/PinStore.swift', '''\
            func load() {
                pinned = (try? cache.loadPinnedItems()) ?? []
            }
            func reload() {
                pinned = (try? cache.loadPinnedItems()) ?? []
            }
            ''')
        self.assertFinding('Spotiglass/Pinning/PinStore.swift', 5, 'try-reason')

    def test_baseline_entry_for_another_file_does_not_cover_this_one(self):
        self.write('Spotiglass/Pinning/PinStore.swift', self.SITE)
        self.audit('--write-full-baseline')
        self.write('Spotiglass/Pinning/OtherStore.swift', self.SITE)
        self.assertFinding('Spotiglass/Pinning/OtherStore.swift', 2, 'try-reason')

    def test_fixed_site_left_in_the_baseline_fails_until_removed(self):
        self.write('Spotiglass/Pinning/PinStore.swift', self.SITE)
        self.audit('--write-full-baseline')
        self.write('Spotiglass/Pinning/PinStore.swift', '''\
            func load() throws {
                pinned = try cache.loadPinnedItems()
            }
            ''')
        code, out = self.audit()
        self.assertEqual(code, 1, out)
        self.assertIn('baseline entry no longer matches anything', out)
        code, out = self.audit('--update-baseline')
        self.assertEqual(code, 0, out)
        self.assertEqual(self.baseline(), [])

    def test_update_baseline_never_adds_a_site(self):
        self.write('Spotiglass/Pinning/PinStore.swift', self.SITE)
        code, out = self.audit('--update-baseline')
        self.assertEqual(code, 1, out)
        self.assertEqual(self.baseline(), [])

    def test_moving_code_around_does_not_matter(self):
        self.write('Spotiglass/Pinning/PinStore.swift', self.SITE)
        self.audit('--write-full-baseline')
        self.write('Spotiglass/Pinning/PinStore.swift', '\n\n\n// Pins.\n' + textwrap.dedent(self.SITE))
        self.assertClean()

    def test_no_growth_from_a_git_ref(self):
        git = ['git', '-C', str(self.root), '-c', 'user.name=t', '-c', 'user.email=t@t']
        subprocess.run(git + ['init', '-q'], check=True)
        subprocess.run(git + ['add', '-A'], check=True)
        subprocess.run(git + ['commit', '-qm', 'base'], check=True)
        # Someone silences a new site by adding it to the baseline by hand.
        self.write('Spotiglass/Pinning/PinStore.swift', self.SITE)
        self.audit('--write-full-baseline')
        code, out = self.audit()
        self.assertEqual(code, 0, out)
        code, out = self.audit('--no-growth-from', 'HEAD')
        self.assertEqual(code, 1, out)
        self.assertIn('added to the baseline', out)

    def test_no_growth_from_a_ref_that_does_not_exist_fails(self):
        # A broken fetch in CI must not switch the check off.
        git = ['git', '-C', str(self.root), '-c', 'user.name=t', '-c', 'user.email=t@t']
        subprocess.run(git + ['init', '-q'], check=True)
        subprocess.run(git + ['commit', '-q', '--allow-empty', '-m', 'base'], check=True)
        code, out = self.audit('--no-growth-from', 'no-such-ref')
        self.assertEqual(code, 1, out)
        self.assertIn('no-such-ref is not a commit', out)

    def test_no_growth_from_a_commit_without_a_baseline_yet_passes(self):
        # The change that adds the audit compares with a base that has no baseline.
        git = ['git', '-C', str(self.root), '-c', 'user.name=t', '-c', 'user.email=t@t']
        subprocess.run(git + ['init', '-q'], check=True)
        subprocess.run(git + ['commit', '-q', '--allow-empty', '-m', 'base'], check=True)
        code, out = self.audit('--no-growth-from', 'HEAD')
        self.assertEqual(code, 0, out)


class RealRepository(unittest.TestCase):
    def test_main_matches_its_baseline(self):
        r = subprocess.run([sys.executable, str(AUDIT), '--root', str(REPO)], capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)


class MicAuditCoversTheDriver(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.root)
        for d in ('Spotiglass', 'SpotiglassTests'):
            (self.root / d).mkdir()
        shutil.copytree(REPO / 'SpotiglassEQDriver', self.root / 'SpotiglassEQDriver',
                        ignore=shutil.ignore_patterns('build', '*.o'))

    def run_audit(self):
        r = subprocess.run(['bash', str(MIC_AUDIT)], cwd=self.root, capture_output=True, text=True)
        return r.returncode, r.stdout + r.stderr

    def test_reviewed_scope_checks_pass(self):
        code, out = self.run_audit()
        self.assertEqual(code, 0, out)

    def test_new_input_use_in_the_driver_fails(self):
        router = self.root / 'SpotiglassEQDriver' / 'EQRouter.cpp'
        router.write_text(router.read_text() + '\nstatic AudioObjectPropertyScope s = kAudioObjectPropertyScopeInput;\n')
        code, out = self.run_audit()
        self.assertEqual(code, 1, out)
        self.assertIn('SpotiglassEQDriver/EQRouter.cpp', out)

    def test_changing_an_allowlisted_line_needs_a_new_review(self):
        plugin = self.root / 'SpotiglassEQDriver' / 'SpotiglassEQPlugin.cpp'
        text = plugin.read_text()
        changed = text.replace('if (address->mScope == kAudioObjectPropertyScopeInput) {',
                               'if (address->mScope == kAudioObjectPropertyScopeInput || wantsInput) {')
        self.assertNotEqual(text, changed)
        plugin.write_text(changed)
        code, out = self.run_audit()
        self.assertEqual(code, 1, out)


if __name__ == '__main__':
    unittest.main()
