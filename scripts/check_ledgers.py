#!/usr/bin/env python3
r"""
The exemption ledgers may only shrink (#351).

Three files list things a gate is allowed to walk past:

  scripts/coverage-allowlist.json         files exempt from the 80 % per-file coverage gate
  scripts/periphery-baseline.json         unused declarations the dead-code scan tolerates
  scripts/localization-orphans.allowlist  catalog keys only built at run time

A baseline is how a strict check gets adopted on code that already exists, but it is
only healthy while it shrinks. This check fails when:

  * an entry is listed twice;
  * an entry points at something that is gone: a coverage or dead-code entry for a file
    that no longer exists, or an orphan key that is not in Localizable.xcstrings or that
    Swift source now names directly (then the audit finds it without the list);
  * with --no-growth-from GIT_REF, the coverage allowlist or the dead-code baseline lists
    something the copy at GIT_REF did not. Fix the file instead: write the tests, delete
    the declaration, or mark one that must stay with `// periphery:ignore` and a reason
    where it is declared.

The orphan-key list is checked for stale entries only. Its keys are real strings that
the command palette builds from parts at run time, so a new palette command legitimately
adds two of them; nothing is skipped by listing one.

Whether an allowlisted file has since reached 80 % needs a coverage run, so
scripts/check-coverage-per-file.sh checks that; scripts/check-periphery.sh fails on
baseline findings the scan no longer reports.

Run from the repository root:  python3 scripts/check_ledgers.py [--no-growth-from REF]
"""
import argparse
import json
import subprocess
import sys
from collections import Counter
from pathlib import Path

COVERAGE = 'scripts/coverage-allowlist.json'
PERIPHERY = 'scripts/periphery-baseline.json'
ORPHANS = 'scripts/localization-orphans.allowlist'
CATALOG = 'Spotiglass/Localizable.xcstrings'
# The change that adds this check sets the starting point: a commit without it has no
# ledger rule to compare against.
THIS_SCRIPT = 'scripts/check_ledgers.py'


def coverage_entries(text):
    raw = json.loads(text)
    return list(raw['files'] if isinstance(raw, dict) else raw)


def periphery_entries(text):
    return [(r.get('file', ''), r.get('kind', ''), r.get('name', '')) for r in json.loads(text)]


def orphan_entries(text):
    keys = []
    for line in text.splitlines():
        line = line.split('#', 1)[0].strip()
        if line:
            keys.append(line)
    return keys


def describe_periphery(entry):
    return '%s: %s %s' % entry


def git_show(root, ref, rel):
    shown = subprocess.run(['git', 'show', '%s:%s' % (ref, rel)], cwd=root,
                           capture_output=True, text=True)
    return shown.stdout if shown.returncode == 0 else None


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('--root', default='.', help='repository root (default: current directory)')
    ap.add_argument('--no-growth-from', metavar='GIT_REF',
                    help='fail if the coverage allowlist or dead-code baseline lists anything the copy at GIT_REF did not')
    args = ap.parse_args(argv)
    root = Path(args.root).resolve()

    problems = []

    def read(rel):
        path = root / rel
        return path.read_text() if path.is_file() else None

    coverage_text, periphery_text, orphans_text = read(COVERAGE), read(PERIPHERY), read(ORPHANS)
    coverage = coverage_entries(coverage_text) if coverage_text is not None else []
    periphery = periphery_entries(periphery_text) if periphery_text is not None else []
    orphans = orphan_entries(orphans_text) if orphans_text is not None else []

    for rel, entries, show in ((COVERAGE, coverage, str), (PERIPHERY, periphery, describe_periphery),
                               (ORPHANS, orphans, str)):
        for entry, count in sorted(Counter(entries).items()):
            if count > 1:
                problems.append('%s: listed %d times: %s' % (rel, count, show(entry)))

    for path in sorted(set(coverage)):
        if not (root / path).is_file():
            problems.append('%s: %s no longer exists; remove it from the list' % (COVERAGE, path))

    for entry in sorted(set(periphery)):
        if not (root / entry[0]).is_file():
            problems.append('%s: %s no longer exists; remove the entry (%s)'
                            % (PERIPHERY, entry[0], describe_periphery(entry)))

    if orphans:
        catalog_text = read(CATALOG)
        catalog = set(json.loads(catalog_text).get('strings', {})) if catalog_text else set()
        swift = '\n'.join(p.read_text(errors='replace') for p in sorted((root / 'Spotiglass').rglob('*.swift')))
        for key in sorted(set(orphans)):
            if key not in catalog:
                problems.append('%s: %s is not in %s any more; remove it from the list' % (ORPHANS, key, CATALOG))
            elif '"%s"' % key in swift:
                problems.append('%s: %s is named in Swift source now, so the audit finds it; remove it from the list'
                                % (ORPHANS, key))

    if args.no_growth_from:
        ref = args.no_growth_from
        resolves = subprocess.run(['git', 'rev-parse', '--verify', '--quiet', ref + '^{commit}'],
                                  cwd=root, capture_output=True).returncode == 0
        if not resolves:
            problems.append('--no-growth-from: %s is not a commit here, so the ledgers cannot be compared' % ref)
        elif git_show(root, ref, THIS_SCRIPT) is None:
            print('note: %s has no ledger check yet, so this change sets the starting point' % ref)
        else:
            old_coverage = git_show(root, ref, COVERAGE)
            old = set(coverage_entries(old_coverage)) if old_coverage is not None else set()
            for path in sorted(set(coverage) - old):
                problems.append('%s: %s was added; bring the file to the threshold with tests instead'
                                % (COVERAGE, path))
            old_periphery = git_show(root, ref, PERIPHERY)
            old = set(periphery_entries(old_periphery)) if old_periphery is not None else set()
            for entry in sorted(set(periphery) - old):
                problems.append('%s: %s was added; delete the declaration or wire it up, or mark it '
                                '`// periphery:ignore` with the reason where it is declared'
                                % (PERIPHERY, describe_periphery(entry)))

    print('Exemption ledgers: %d coverage-exempt files, %d dead-code baseline entries, %d run-time-only string keys'
          % (len(coverage), len(periphery), len(orphans)))
    if problems:
        print()
        for problem in problems:
            print('✗ ' + problem)
        print('\nFAIL: %d ledger problem(s). The ledgers may only shrink; see docs/building-and-testing.md, '
              '"Exemption ledgers".' % len(problems))
        return 1
    print('✓ no stale or added entries')
    return 0


if __name__ == '__main__':
    sys.exit(main())
