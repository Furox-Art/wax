"""Build, release and screenshot scripts fail when a step fails, and leave nothing behind (#600).

Each test injects one failure by putting a stub of the failing tool in front of the real one and
checks the script stops, says so, and cleans up after itself.
"""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[2]
ON_MACOS = sys.platform == 'darwin'


def write_tool(folder, name, body):
    tool = folder / name
    tool.write_text(f'#!/bin/sh\n{body}\n')
    tool.chmod(0o755)


class Scratch(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.bin = self.tmp / 'bin'
        self.bin.mkdir()

    def env(self, **extra):
        env = dict(os.environ, PATH=f'{self.bin}:{os.environ["PATH"]}')
        env.update(extra)
        return env


class DriverTargets(Scratch):
    """`make embed-driver` and `make sign-driver` run from a scratch folder against the real Makefile."""

    def make(self, target, *args):
        (self.tmp / 'build' / 'SpotiglassEQDriver.driver' / 'Contents').mkdir(parents=True, exist_ok=True)
        # -o skips the Xcode and driver builds the targets depend on.
        return subprocess.run(['make', '-f', str(REPO / 'Makefile'), '-C', str(self.tmp),
                               '-o', 'build', '-o', 'build-driver', target, *args],
                              capture_output=True, text=True, env=self.env())

    def test_embed_driver_fails_when_signing_the_app_fails(self):
        write_tool(self.bin, 'codesign', 'echo "nonexistent-identity: no identity found" >&2; exit 1')
        result = self.make('embed-driver', f'DEBUG_APP={self.tmp}/Wax.app', 'LOCAL_SIGN_IDENTITY=nonexistent-identity')
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertNotIn('embedded', result.stdout)
        self.assertIn('no identity found', result.stderr)

    def test_embed_driver_fails_when_the_copy_fails(self):
        self.make('embed-driver', f'DEBUG_APP={self.tmp}/Wax.app', 'UNSIGNED=1')  # creates the driver folder
        shutil.rmtree(self.tmp / 'build')
        result = subprocess.run(['make', '-f', str(REPO / 'Makefile'), '-C', str(self.tmp), '-o', 'build',
                                 '-o', 'build-driver', 'embed-driver', f'DEBUG_APP={self.tmp}/Wax.app', 'UNSIGNED=1'],
                                capture_output=True, text=True, env=self.env())
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertNotIn('embedded', result.stdout)

    def test_embed_driver_still_succeeds_when_every_step_works(self):
        result = self.make('embed-driver', f'DEBUG_APP={self.tmp}/Wax.app', 'UNSIGNED=1')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('embedded', result.stdout)
        self.assertTrue((self.tmp / 'Wax.app/Contents/Library/Audio/Plug-Ins/HAL/SpotiglassEQDriver.driver').is_dir())

    def test_sign_driver_fails_when_the_signature_cannot_be_read(self):
        # Signing "works", but reading the signature back fails and prints no TeamIdentifier line.
        write_tool(self.bin, 'codesign', 'case "$1" in -dv) echo "code object is not signed at all" >&2; exit 1 ;; esac')
        result = self.make('sign-driver', 'CODESIGN_IDENTITY=Someone')
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertNotIn('OK:', result.stdout)

    def test_sign_driver_fails_when_the_team_identifier_line_is_missing(self):
        write_tool(self.bin, 'codesign', 'case "$1" in -dv) echo "Identifier=SpotiglassEQDriver" >&2 ;; esac')
        result = self.make('sign-driver', 'CODESIGN_IDENTITY=Someone')
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn('ad-hoc', result.stderr)

    def test_sign_driver_passes_with_a_team_identifier(self):
        write_tool(self.bin, 'codesign', 'case "$1" in -dv) echo "TeamIdentifier=TEAM123456" >&2 ;; esac')
        result = self.make('sign-driver', 'CODESIGN_IDENTITY=Someone')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('OK:', result.stdout)


@unittest.skipUnless(ON_MACOS, 'release script uses BSD tools')
class ReleaseTempFolders(Scratch):
    """`scripts/sparkle-release.sh` from a scratch checkout, with the build and Apple's tools stubbed.

    The script puts /usr/bin first on PATH, so the Apple tools are stubbed as exported shell
    functions, which bash prefers over any PATH lookup. TMPDIR points at an empty folder that has
    to be empty again after the failed run.
    """

    def setUp(self):
        super().setUp()
        self.checkout = self.tmp / 'checkout'
        (self.checkout / 'scripts').mkdir(parents=True)
        shutil.copy2(REPO / 'scripts/sparkle-release.sh', self.checkout / 'scripts/sparkle-release.sh')
        project = self.checkout / 'Spotiglass.xcodeproj'
        project.mkdir()
        (project / 'project.pbxproj').write_text(
            '\t\t\t\tCURRENT_PROJECT_VERSION = 5;\n\t\t\t\tMARKETING_VERSION = 1.0.0;\n')
        driver = self.checkout / 'SpotiglassEQDriver'
        driver.mkdir()
        (driver / 'build-driver.sh').write_text('mkdir -p ../build/SpotiglassEQDriver.driver/Contents\n')
        tools = self.checkout / 'build/dmg-tools/bin'
        tools.mkdir(parents=True)
        write_tool(tools, 'python', 'exit 0')
        # dmgbuild makes a scratch image in TMPDIR before it fails.
        write_tool(tools, 'dmgbuild', 'mkdir -p "$TMPDIR/dmgbuild-scratch"; touch "$TMPDIR/dmgbuild-scratch/Wax.dmg"; exit 1')
        self.tmpdir = self.tmp / 'tmpdir'
        self.tmpdir.mkdir()

    def release(self, functions, **extra):
        env = self.env(TMPDIR=str(self.tmpdir), GENERATE_APPCAST='/usr/bin/false', **extra)
        env['BASH_FUNC_xcodebuild%%'] = '() { mkdir -p "$APP_SOURCE/Contents/MacOS"; }'
        for name, body in functions.items():
            env[f'BASH_FUNC_{name}%%'] = f'() {{ {body}\n}}'
        return subprocess.run(['/bin/bash', str(self.checkout / 'scripts/sparkle-release.sh'), '1.0.1', '6'],
                              capture_output=True, text=True, env=env, cwd=self.checkout)

    def assert_temp_folder_empty(self, result):
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(sorted(p.name for p in self.tmpdir.rglob('*')), [], result.stdout + result.stderr)

    def test_a_failed_installer_step_leaves_no_temp_files(self):
        result = self.release({'security': 'return 0'}, ALLOW_UNSIGNED_RELEASE='1')
        self.assertIn('ad-hoc signed', result.stderr)
        self.assert_temp_folder_empty(result)

    def test_a_failed_notarization_leaves_no_app_copy(self):
        result = self.release({
            'security': 'echo "  1) ABC \\"Developer ID Application: Someone (TEAM123456)\\""',
            'codesign': 'case "$1" in -dv) echo "TeamIdentifier=TEAM123456" >&2 ;; esac; return 0',
            'xcrun': 'case "$1 $2" in "notarytool history") return 0 ;; "notarytool submit") echo "Invalid" >&2; return 1 ;; esac',
        })
        self.assertIn('Submitting to Apple', result.stdout)
        self.assert_temp_folder_empty(result)


@unittest.skipUnless(ON_MACOS, 'needs the macOS defaults tool layout')
class ScreenshotMode(Scratch):
    """`scripts/screenshots.sh` from a scratch checkout with HOME, make, defaults and signing stubbed."""

    def setUp(self):
        super().setUp()
        self.checkout = self.tmp / 'checkout'
        for script in ('scripts/screenshots.sh', 'scripts/screenshot-mode/stage-app.sh'):
            (self.checkout / script).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(REPO / script, self.checkout / script)
        self.home = self.tmp / 'home'
        self.home.mkdir()
        self.made = self.tmp / 'make-ran'
        self.defaults_log = self.tmp / 'defaults.log'
        write_tool(self.bin, 'make', f'touch "{self.made}"; exit 1')

    def run_script(self, *args, **extra):
        env = self.env(HOME=str(self.home), SPOTIGLASS_MOCK_PORT='43979', **extra)
        env.pop('LOCAL_SIGN_IDENTITY', None)
        return subprocess.run([str(self.checkout / 'scripts/screenshots.sh'), *args],
                              capture_output=True, text=True, env=env)

    def stub_defaults(self, export_status=0, read_status=0, domains='domains) echo "com.apple.finder, com.isaaclins.spotiglass" ;;'):
        write_tool(self.bin, 'defaults', f'echo "$*" >>"{self.defaults_log}"\n'
                   f'case "$1" in read) exit {read_status} ;; export) exit {export_status} ;; {domains} esac\nexit 0')

    def defaults_calls(self):
        return self.defaults_log.read_text().splitlines() if self.defaults_log.exists() else []

    def test_a_bad_window_frame_is_refused_before_anything_starts(self):
        result = self.run_script('start', WINDOW_FRAME='1,2')
        self.assertEqual(result.returncode, 1)
        self.assertIn('WINDOW_FRAME', result.stderr)
        self.assertFalse(self.made.exists(), 'it built the app before checking WINDOW_FRAME')

    def test_a_bad_key_code_is_refused_with_a_message(self):
        result = self.run_script('key', 'nope')
        self.assertEqual(result.returncode, 1)
        self.assertIn('key code', result.stderr)
        self.assertFalse((self.checkout / 'build/screenshot-mode/key').exists())

    def test_an_unknown_modifier_is_refused_with_a_message(self):
        result = self.run_script('key', '40', 'command')
        self.assertEqual(result.returncode, 1)
        self.assertIn('modifier', result.stderr)

    def test_stop_never_deletes_the_real_defaults_without_a_backup(self):
        # A run whose backup is missing (the old script marked it saved after a failed export).
        state = self.home / 'Library/Application Support/Spotiglass Screenshot Mode'
        state.mkdir(parents=True)
        (state / 'owner').write_text(str(self.checkout) + '\n')
        (state / 'real-defaults.saved').write_text('')
        self.stub_defaults(export_status=0)
        result = self.run_script('stop')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn('delete com.isaaclins.spotiglass', self.defaults_calls())
        self.assertIn('left them as they are', result.stderr)

    def test_stop_puts_a_saved_backup_back(self):
        state = self.home / 'Library/Application Support/Spotiglass Screenshot Mode'
        state.mkdir(parents=True)
        (state / 'owner').write_text(str(self.checkout) + '\n')
        (state / 'real-defaults.saved').write_text('saved\n')
        (state / 'real-defaults.plist').write_text('<plist/>')
        self.stub_defaults(export_status=0)
        result = self.run_script('stop')
        self.assertEqual(result.returncode, 0, result.stderr)
        calls = self.defaults_calls()
        self.assertIn('delete com.isaaclins.spotiglass', calls)
        self.assertIn(f'import com.isaaclins.spotiglass {state}/real-defaults.plist', calls)
        self.assertFalse(state.exists())

    def stage_a_build(self):
        """Build and staging succeed; whatever is stubbed next decides how `start` goes on."""
        built = self.checkout / 'build/DerivedData/Build/Products/Debug/Wax.app/Contents/MacOS'
        built.mkdir(parents=True)
        (built.parent / 'Info.plist').write_text(
            '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict>'
            '<key>CFBundleIdentifier</key><string>com.isaaclins.spotiglass</string>'
            '<key>CFBundleExecutable</key><string>Wax</string></dict></plist>\n')
        (built / 'Wax').write_text('')
        write_tool(self.bin, 'make', f'touch "{self.made}"; exit 0')
        write_tool(self.bin, 'security', 'echo \'  1) ABC "Developer ID Application: Someone (TEAM123456)"\'; '
                   'echo "     1 valid identities found"')
        write_tool(self.bin, 'codesign', 'case "$*" in *-d*) echo "TeamIdentifier=TEAM123456" >&2 ;; esac; exit 0')
        write_tool(self.bin, 'open', f'touch "{self.tmp}/launched"; exit 0')

    def assert_refused_before_launch(self, result):
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn('could not back up', result.stderr)
        self.assertTrue(self.made.exists(), 'the failure has to come after the build to replay #600')
        self.assertFalse((self.tmp / 'launched').exists(), 'it launched the app without a backup')
        self.assertNotIn('delete com.isaaclins.spotiglass', self.defaults_calls())
        self.assertFalse((self.home / 'Library/Application Support/Spotiglass Screenshot Mode').exists(),
                         'it kept owning the backups after refusing')
        self.assertFalse((self.checkout / 'build/screenshot-mode/Wax.app').exists())

    def test_start_stops_when_the_backup_fails(self):
        # Only `defaults export` fails, for a domain that exists.
        self.stage_a_build()
        self.stub_defaults(export_status=1)
        self.assert_refused_before_launch(self.run_script('start', '--with-apple-music'))

    def test_start_stops_when_the_backup_fails_with_a_long_identity_listing(self):
        # #1023: `security` is still writing when the identity lookup has its match. A reader that
        # stops early closes the pipe, `security` dies of SIGPIPE, and under pipefail `start` ended
        # with 141 before it got to the backup. The listing is far bigger than a pipe's buffer, so
        # an early close always hits a write.
        listing = self.tmp / 'identities.txt'
        listing.write_text('  1) ABC "Developer ID Application: Someone (TEAM123456)"\n'
                           + ''.join(f'  {n}) DEF{n} "Apple Development: Someone ({n})"\n' for n in range(2, 20000))
                           + '     19999 valid identities found\n')
        self.stage_a_build()
        write_tool(self.bin, 'security', f'cat "{listing}"')
        self.stub_defaults(export_status=1)
        self.assert_refused_before_launch(self.run_script('start', '--with-apple-music'))

    def test_a_failed_read_of_existing_defaults_is_not_taken_for_none(self):
        # The read fails, but the domain list still names the real app: stopping later would
        # delete defaults that were never backed up.
        self.stage_a_build()
        self.stub_defaults(read_status=1, export_status=1)
        self.assert_refused_before_launch(self.run_script('start', '--with-apple-music'))

    def test_a_failed_read_and_domain_list_is_not_taken_for_none(self):
        self.stage_a_build()
        self.stub_defaults(read_status=1, export_status=1, domains='domains) exit 1 ;;')
        self.assert_refused_before_launch(self.run_script('start', '--with-apple-music'))

    def test_defaults_that_did_not_exist_are_deleted_again_at_stop(self):
        self.stage_a_build()
        self.stub_defaults(read_status=1, domains='domains) echo "com.apple.finder" ;;')
        # The checkout has no Spotify stand-in, so start stops at the mock, after the backup step.
        self.run_script('start', '--with-apple-music')
        state = self.home / 'Library/Application Support/Spotiglass Screenshot Mode'
        self.assertEqual((state / 'real-defaults.saved').read_text().strip(), 'absent')
        self.assertNotIn('export', ' '.join(self.defaults_calls()))
        result = self.run_script('stop')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('delete com.isaaclins.spotiglass', self.defaults_calls())
        self.assertFalse(state.exists())

    def test_shot_with_no_matching_window_shows_a_message(self):
        write_tool(self.bin, 'pgrep', 'echo "12345"')
        write_tool(self.bin, 'swift', 'echo "12345 Some Other Window"')
        write_tool(self.bin, 'screencapture', 'exit 0')
        result = self.run_script('shot', 'x', 'no such title')
        self.assertEqual(result.returncode, 1)
        self.assertIn('no matching window', result.stderr)

    def test_shot_by_title_without_the_app_says_only_that_it_is_not_running(self):
        write_tool(self.bin, 'pgrep', 'exit 1')
        result = self.run_script('shot', 'x', 'some title')
        self.assertEqual(result.returncode, 1)
        self.assertIn('app is not running', result.stderr)
        self.assertNotIn('no matching window', result.stderr)

    def test_a_failed_delete_of_the_run_defaults_keeps_the_marker_for_a_retry(self):
        state = self.home / 'Library/Application Support/Spotiglass Screenshot Mode'
        state.mkdir(parents=True)
        (state / 'owner').write_text(str(self.checkout) + '\n')
        (state / 'real-defaults.saved').write_text('absent\n')
        # The delete fails and the domain list still names the run's defaults.
        write_tool(self.bin, 'defaults', f'echo "$*" >>"{self.defaults_log}"\n'
                   'case "$1" in delete) exit 1 ;; domains) echo "com.isaaclins.spotiglass" ;; esac\nexit 0')
        result = self.run_script('stop')
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn('could not delete', result.stderr)
        self.assertEqual((state / 'real-defaults.saved').read_text().strip(), 'absent')
        # Once the delete works, the retry finishes the job.
        self.stub_defaults(domains='domains) echo "com.apple.finder" ;;')
        result = self.run_script('stop')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(state.exists())


if __name__ == '__main__':
    unittest.main()
