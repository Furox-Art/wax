#!/usr/bin/env bash
# Shrink coverage-allowlist.json after a coverage run: removes every listed file
# that is at the threshold plus COVERAGE_STALE_MARGIN (default 5, the point where
# check-coverage-per-file.sh calls it stale) or no longer exists. It never adds a file; the
# list may only shrink (#351), so a new file below the threshold needs tests.
# Usage: ./scripts/update-coverage-allowlist.sh [path/to/cov.xcresult] [allowlist]
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

BUNDLE="${1:-build/cov.xcresult}"
THRESHOLD="${COVERAGE_THRESHOLD:-80}"
STALE_MARGIN="${COVERAGE_STALE_MARGIN:-5}"
OUT="${2:-scripts/coverage-allowlist.json}"

if [[ ! -d "$BUNDLE" ]]; then
  echo "✗ Missing $BUNDLE" >&2
  exit 1
fi

JSON="$(mktemp)"
trap 'rm -f "$JSON"' EXIT
xcrun xccov view --report --json "$BUNDLE" > "$JSON"

python3 - "$JSON" "$THRESHOLD" "$OUT" "$STALE_MARGIN" <<'PY'
import json
import sys
from pathlib import Path

data = json.loads(Path(sys.argv[1]).read_text())
threshold = (float(sys.argv[2]) + float(sys.argv[4])) / 100.0
out = Path(sys.argv[3])

app_target = None
for target in data.get("targets", []):
    if "Wax.app" in target.get("name", "") or target.get("name", "").endswith("Spotiglass"):
        if "Tests" not in target.get("name", ""):
            app_target = target
            break
if app_target is None:
    print("✗ Could not find the app target in the coverage report", file=sys.stderr)
    sys.exit(2)

coverage: dict[str, float] = {}
for entry in app_target.get("files", []):
    path = entry.get("path", "")
    if "/Spotiglass/" not in path or not path.endswith(".swift"):
        continue
    rel = "Spotiglass/" + path.split("/Spotiglass/", 1)[-1]
    cov = entry.get("lineCoverage")
    if cov is None:
        total = entry.get("executableLines", 0) or 1
        cov = entry.get("coveredLines", 0) / total
    coverage[rel] = cov

raw = json.loads(out.read_text()) if out.is_file() else {"files": []}
listed = raw["files"] if isinstance(raw, dict) else raw
kept = sorted(
    path for path in set(listed)
    if Path(path).is_file() and coverage.get(path, 0.0) + 1e-9 < threshold
)
out.write_text(json.dumps({"files": kept}, indent=2) + "\n")
removed = len(set(listed)) - len(kept)
print(f"Removed {removed} file(s) at {threshold*100:.0f}% or more, or gone; {len(kept)} remain in {out}")
PY
