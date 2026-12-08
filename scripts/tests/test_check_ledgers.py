r"""
Tests for scripts/check_ledgers.py (#351): the exemption ledgers may only shrink.

They replay what let the ledgers drift: entries for files that were deleted stayed listed,
two orphan-key entries stayed after the source started naming those keys directly
(palette.command.navigation.search.open.subtitle, palette.command.view.sidebar.toggle.title),
and nothing stopped a change from adding a file to the coverage allowlist to get past a
red gate.

Run from the repository root:  python3 -m unittest discover -s scripts/tests
"""
import json
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
CHECK = REPO / 'scripts' / 'check_ledgers.py'


class Ledgers(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.root)
        self.write('Spotiglass/Playback/Player.swift', 'struct Player {}\n')
        self.write('Spotiglass/Browsing/Rows.swift', 'let title = "rows.title"\n')
        self.write('Spotiglass/Localizable.xcstrings', json.dumps(
            {'sourceLanguage': 'en', 'version': '1.0',
             'strings': {'rows.title': {}, 'palette.command.queue.toggle.title': {}}}))
        self.coverage(['Spotiglass/Playback/Player.swift'])
        self.periphery([('Spotiglass/Playback/Player.swift', 'var.instance', 'unused')])
        self.write('scripts/localization-orphans.allowlist',
                   '# built at run time\npalette.command.queue.toggle.title\n')
        shutil.copy(CHECK, self.root / 'scripts' / 'check_ledgers.py')
        self.git('init', '-q')
        self.git('-c', 'user.name=t', '-c', 'user.email=t@t', 'commit', '-q', '--allow-empty', '-m', 'empty')
        self.commit('ledgers')

    def write(self, rel, text):
        p = self.root / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(text)

    def coverage(self, files):
        self.write('scripts/coverage-allowlist.json', json.dumps({'files': files}, indent=2) + '\n')

    def periphery(self, entries):
        self.write('scripts/periphery-baseline.json', json.dumps(
            [{'file': f, 'kind': k, 'name': n, 'hints': ['unused']} for f, k, n in entries], indent=2) + '\n')

    def git(self, *args):
        subprocess.run(['git', *args], cwd=self.root, check=True, capture_output=True)

    def commit(self, message):
        self.git('add', '-A')
        self.git('-c', 'user.name=t', '-c', 'user.email=t@t', 'commit', '-q', '-m', message)

    def check(self, *args):
        run = subprocess.run(['python3', str(self.root / 'scripts' / 'check_ledgers.py'), *args],
                             cwd=self.root, capture_output=True, text=True)
        return run.returncode, run.stdout

    def test_the_ledgers_as_they_are_pass_and_are_counted(self):
        code, out = self.check('--no-growth-from', 'HEAD')
        self.assertEqual(code, 0, out)
        self.assertIn('1 coverage-exempt files, 1 dead-code baseline entries, 1 run-time-only string keys', out)

    def test_an_entry_for_a_deleted_file_fails(self):
        (self.root / 'Spotiglass/Playback/Player.swift').unlink()
        code, out = self.check()
        self.assertEqual(code, 1)
        self.assertIn('coverage-allowlist.json: Spotiglass/Playback/Player.swift no longer exists', out)
        self.assertIn('periphery-baseline.json: Spotiglass/Playback/Player.swift no longer exists', out)

    def test_an_orphan_key_the_source_now_names_fails(self):
        self.write('Spotiglass/Browsing/Rows.swift', 'let t = "palette.command.queue.toggle.title"\n')
        code, out = self.check()
        self.assertEqual(code, 1)
        self.assertIn('palette.command.queue.toggle.title is named in Swift source now', out)

    def test_an_orphan_key_gone_from_the_catalog_fails(self):
        self.write('scripts/localization-orphans.allowlist', 'palette.command.gone.title\n')
        code, out = self.check()
        self.assertEqual(code, 1)
        self.assertIn('palette.command.gone.title is not in Spotiglass/Localizable.xcstrings', out)

    def test_a_duplicate_entry_fails(self):
        self.coverage(['Spotiglass/Playback/Player.swift', 'Spotiglass/Playback/Player.swift'])
        code, out = self.check()
        self.assertEqual(code, 1)
        self.assertIn('listed 2 times: Spotiglass/Playback/Player.swift', out)

    def test_adding_a_file_to_get_past_the_coverage_gate_fails(self):
        self.coverage(['Spotiglass/Browsing/Rows.swift', 'Spotiglass/Playback/Player.swift'])
        code, out = self.check('--no-growth-from', 'HEAD')
        self.assertEqual(code, 1)
        self.assertIn('coverage-allowlist.json: Spotiglass/Browsing/Rows.swift was added', out)

    def test_adding_a_dead_declaration_to_the_baseline_fails(self):
        self.periphery([('Spotiglass/Playback/Player.swift', 'var.instance', 'unused'),
                        ('Spotiglass/Browsing/Rows.swift', 'var.global', 'title')])
        code, out = self.check('--no-growth-from', 'HEAD')
        self.assertEqual(code, 1)
        self.assertIn('Spotiglass/Browsing/Rows.swift: var.global title was added', out)

    def test_swapping_one_entry_for_another_fails_even_at_the_same_count(self):
        self.coverage(['Spotiglass/Browsing/Rows.swift'])
        code, out = self.check('--no-growth-from', 'HEAD')
        self.assertEqual(code, 1)
        self.assertIn('Spotiglass/Browsing/Rows.swift was added', out)

    def test_removing_entries_passes(self):
        self.coverage([])
        self.periphery([])
        code, out = self.check('--no-growth-from', 'HEAD')
        self.assertEqual(code, 0, out)

    def test_a_new_run_time_key_may_be_added(self):
        self.write('Spotiglass/Localizable.xcstrings', json.dumps(
            {'sourceLanguage': 'en', 'version': '1.0',
             'strings': {'rows.title': {}, 'palette.command.queue.toggle.title': {},
                         'palette.command.queue.clear.title': {}}}))
        self.write('scripts/localization-orphans.allowlist',
                   'palette.command.queue.toggle.title\npalette.command.queue.clear.title\n')
        code, out = self.check('--no-growth-from', 'HEAD')
        self.assertEqual(code, 0, out)

    def test_a_base_without_the_check_is_the_starting_point(self):
        self.coverage(['Spotiglass/Browsing/Rows.swift', 'Spotiglass/Playback/Player.swift'])
        code, out = self.check('--no-growth-from', 'HEAD~1')
        self.assertEqual(code, 0, out)
        self.assertIn('has no ledger check yet', out)

    def test_an_unknown_ref_fails(self):
        code, out = self.check('--no-growth-from', 'no-such-ref')
        self.assertEqual(code, 1)
        self.assertIn('no-such-ref is not a commit here', out)


if __name__ == '__main__':
    unittest.main()
