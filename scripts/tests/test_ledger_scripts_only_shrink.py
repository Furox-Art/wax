r"""
Tests for the scripts that maintain the coverage allowlist and the dead-code baseline (#351).

Both used to regenerate their list from scratch: update-coverage-allowlist.sh wrote every
file below 80 % into the allowlist and check-periphery.sh --update-baseline wrote every
current finding into the baseline, which is how new entries got past the gates. Nothing
failed on an entry that had gone stale either. These tests replay that with a fake `xcrun`
(coverage report) and fake `xcodebuild`/`periphery` (findings) first on PATH, so they run
on Linux too.

Run from the repository root:  python3 -m unittest discover -s scripts/tests
"""
import json
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]

FAKE_XCRUN = '#!/usr/bin/env bash\ncat "$FAKE_COVERAGE_REPORT"\n'
FAKE_XCODEBUILD = '#!/usr/bin/env bash\nexit 0\n'
FAKE_PERIPHERY = '#!/usr/bin/env bash\ncat "$FAKE_PERIPHERY_FINDINGS"\n'


class Checkout(unittest.TestCase):
    """A throwaway checkout with copies of the real scripts and fake tools on PATH."""

    scripts = ()

    def setUp(self):
        self.root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.root)
        for name in self.scripts:
            self.write('scripts/' + name, (REPO / 'scripts' / name).read_text())
            os.chmod(self.root / 'scripts' / name, 0o755)
        self.bin = self.root / 'fake-bin'
        for name, body in (('xcrun', FAKE_XCRUN), ('xcodebuild', FAKE_XCODEBUILD),
                           ('periphery', FAKE_PERIPHERY)):
            self.write('fake-bin/' + name, body)
            os.chmod(self.bin / name, 0o755)

    def write(self, rel, text):
        path = self.root / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)

    def run_script(self, name, *args, **env):
        run = subprocess.run([str(self.root / 'scripts' / name), *args], cwd=self.root,
                             capture_output=True, text=True,
                             env={**os.environ, 'PATH': '%s:%s' % (self.bin, os.environ['PATH']), **env})
        return run.returncode, run.stdout + run.stderr


class CoverageAllowlist(Checkout):
    scripts = ('check-coverage-per-file.sh', 'update-coverage-allowlist.sh')

    def setUp(self):
        super().setUp()
        for rel in ('Spotiglass/App/SpotiglassApp.swift', 'Spotiglass/Views/Big.swift',
                    'Spotiglass/Views/Near.swift', 'Spotiglass/Views/Fresh.swift'):
            self.write(rel, '// swift\n')
        (self.root / 'build/cov.xcresult').mkdir(parents=True)

    def report(self, coverage):
        self.write('report.json', json.dumps({'targets': [{'name': 'Wax.app', 'files': [
            {'path': '/runner/work/wax/Spotiglass/' + rel, 'lineCoverage': value}
            for rel, value in coverage.items()]}]}))

    def allowlist(self, files):
        self.write('scripts/coverage-allowlist.json', json.dumps({'files': files}, indent=2) + '\n')

    def listed(self):
        return json.loads((self.root / 'scripts/coverage-allowlist.json').read_text())['files']

    def gate(self):
        return self.run_script('check-coverage-per-file.sh',
                               FAKE_COVERAGE_REPORT=str(self.root / 'report.json'))

    def update(self):
        return self.run_script('update-coverage-allowlist.sh',
                               FAKE_COVERAGE_REPORT=str(self.root / 'report.json'))

    def test_an_allowlisted_file_well_above_the_threshold_fails_the_gate(self):
        self.report({'Views/Big.swift': 0.91, 'Views/Near.swift': 0.83})
        self.allowlist(['Spotiglass/Views/Big.swift', 'Spotiglass/Views/Near.swift'])
        code, out = self.gate()
        self.assertEqual(code, 1, out)
        self.assertIn('FILES_ALLOWLISTED_AT_THRESHOLD=1', out)
        self.assertIn('91.0%  Spotiglass/Views/Big.swift', out)
        self.assertNotIn('Spotiglass/Views/Near.swift', out.split('remove them')[-1])

    def test_an_allowlisted_file_inside_the_margin_passes_the_gate(self):
        self.report({'Views/Near.swift': 0.849})
        self.allowlist(['Spotiglass/Views/Near.swift'])
        code, out = self.gate()
        self.assertEqual(code, 0, out)

    def test_the_app_entry_point_is_gated_like_any_other_file(self):
        self.report({'App/SpotiglassApp.swift': 0.4})
        self.allowlist([])
        code, out = self.gate()
        self.assertEqual(code, 1, out)
        self.assertIn('Spotiglass/App/SpotiglassApp.swift', out)

    def test_update_removes_files_at_the_margin_and_files_that_are_gone(self):
        self.report({'Views/Big.swift': 0.85, 'Views/Near.swift': 0.84})
        self.allowlist(['Spotiglass/Views/Big.swift', 'Spotiglass/Views/Near.swift',
                        'Spotiglass/Views/Deleted.swift'])
        code, out = self.update()
        self.assertEqual(code, 0, out)
        self.assertEqual(self.listed(), ['Spotiglass/Views/Near.swift'])

    def test_update_never_adds_a_file_below_the_threshold(self):
        # The old script wrote every file below 80 % into the list, so a new file
        # without tests went straight past the gate.
        self.report({'Views/Fresh.swift': 0.1, 'App/SpotiglassApp.swift': 0.5,
                     'Views/Near.swift': 0.6})
        self.allowlist(['Spotiglass/Views/Near.swift'])
        code, out = self.update()
        self.assertEqual(code, 0, out)
        self.assertEqual(self.listed(), ['Spotiglass/Views/Near.swift'])


class DeadCodeBaseline(Checkout):
    scripts = ('check-periphery.sh',)

    def setUp(self):
        super().setUp()
        self.write('Spotiglass/Old.swift', '// swift\n')
        self.write('Spotiglass/New.swift', '// swift\n')
        self.old = self.finding('Old.swift', 'var.instance', 'unused')
        self.new = self.finding('New.swift', 'function.method.instance', 'helper()')

    def finding(self, file, kind, name):
        return {'location': str(self.root / 'Spotiglass' / file) + ':3:9', 'kind': kind,
                'name': name, 'hints': ['unused']}

    def baseline(self, findings):
        self.write('scripts/periphery-baseline.json', json.dumps([
            {'file': 'Spotiglass/' + Path(f['location'].split(':')[0]).name, 'kind': f['kind'],
             'name': f['name'], 'hints': ['unused']} for f in findings], indent=2) + '\n')

    def baselined(self):
        return [(r['file'], r['name']) for r in
                json.loads((self.root / 'scripts/periphery-baseline.json').read_text())]

    def scan(self, findings, *args):
        self.write('findings.json', json.dumps(findings))
        return self.run_script('check-periphery.sh', *args,
                               FAKE_PERIPHERY_FINDINGS=str(self.root / 'findings.json'))

    def test_the_baseline_as_reported_passes(self):
        self.baseline([self.old])
        code, out = self.scan([self.old])
        self.assertEqual(code, 0, out)

    def test_a_baseline_finding_the_scan_no_longer_reports_fails(self):
        self.baseline([self.old])
        code, out = self.scan([])
        self.assertEqual(code, 1, out)
        self.assertIn('1 baseline findings are gone', out)

    def test_a_new_finding_fails(self):
        self.baseline([self.old])
        code, out = self.scan([self.old, self.new])
        self.assertEqual(code, 1, out)
        self.assertIn('1 new findings', out)

    def test_update_removes_gone_findings_and_never_records_new_ones(self):
        # --update-baseline used to write every current finding, so a new dead
        # declaration could be recorded instead of fixed.
        self.baseline([self.old])
        code, out = self.scan([self.new], '--update-baseline')
        self.assertEqual(code, 0, out)
        self.assertEqual(self.baselined(), [])
        self.assertIn('removed 1, 0 remain', out)


if __name__ == '__main__':
    unittest.main()
