#!/usr/bin/env bash
# Runs the dead-code detector and fails only on findings that are not already
# in the baseline.
#
# `make scan` has existed for a long time and CI never ran it, so four dead
# declarations were eventually found by hand instead (#107, #105). Turning it on
# strict from day one would fail every build on a pre-existing backlog and get
# switched off again, so this gates on new findings and leaves the existing ones
# recorded in scripts/periphery-baseline.json to be worked down.
#
# The baseline may only shrink (#351): a finding it lists that the scan no
# longer reports fails too, and --update-baseline only removes those:
#   ./scripts/check-periphery.sh --update-baseline
# Print every finding in periphery's own format, baseline or not (`make scan`):
#   ./scripts/check-periphery.sh --all
#
# The build goes into this checkout's own folder (#899). Left to itself,
# periphery builds into ~/Library/Caches/com.github.peripheryapp/DerivedData-<hash>,
# and the hash comes from the project name, so every checkout of Wax on one Mac
# shares that folder: two scans at once fail with "database is locked", and a
# scan can read the index of another branch's code. The xcodebuild call below
# is the one periphery 2.21.2 runs itself (`periphery scan --verbose` prints
# it), only with a per-checkout -derivedDataPath, so the findings stay the same.
set -euo pipefail

cd "$(dirname "$0")/.."

PROJECT="Spotiglass.xcodeproj"
SCHEME="Spotiglass"
BASELINE="scripts/periphery-baseline.json"
DERIVED_DATA="${PERIPHERY_DERIVED_DATA:-build/DerivedData-periphery}"
UPDATE=0
ALL=0
case "${1:-}" in
  --update-baseline) UPDATE=1 ;;
  --all) ALL=1 ;;
  "") ;;
  *)
    echo "usage: $0 [--update-baseline | --all]" >&2
    exit 2
    ;;
esac

if ! command -v periphery >/dev/null 2>&1; then
  echo "error: periphery is not installed (CI uses 2.21.2 from https://github.com/peripheryapp/periphery/releases/tag/2.21.2)" >&2
  exit 2
fi

xcodebuild -project "$PROJECT" -scheme "$SCHEME" -parallelizeTargets \
  -derivedDataPath "$DERIVED_DATA" -quiet build \
  CODE_SIGNING_ALLOWED=NO ENABLE_BITCODE=NO DEBUG_INFORMATION_FORMAT=dwarf \
  COMPILER_INDEX_STORE_ENABLE=YES INDEX_ENABLE_DATA_STORE=YES >&2

# With --index-store-path (and --skip-build, which it implies; periphery warns
# unless it is spelled out) periphery reads this checkout's index and never
# touches its shared cache folder.
scan=(periphery scan --project "$PROJECT" --schemes "$SCHEME" --targets "$SCHEME"
  --skip-build --index-store-path "$DERIVED_DATA/Index.noindex/DataStore")

if ((ALL)); then
  exec "${scan[@]}"
fi

raw="$(mktemp)"
trap 'rm -f "$raw"' EXIT
"${scan[@]}" --format json >"$raw"

python3 - "$raw" "$BASELINE" "$UPDATE" <<'PY'
import json, os, sys

raw_path, baseline_path, update = sys.argv[1], sys.argv[2], sys.argv[3] == "1"
# Resolved on both sides: periphery may print a checkout under /tmp while the
# shell says /private/tmp, and then no finding would match the baseline.
root = os.path.realpath(os.getcwd()) + "/"

def identity(finding):
    """File, kind and name. Line numbers move with every unrelated edit, so
    including them would make the baseline expire on contact."""
    path = finding.get("location", "").split(":")[0]
    return {
        "file": os.path.realpath(path).replace(root, "") if path else "",
        "kind": finding.get("kind", ""),
        "name": finding.get("name", ""),
        "hints": sorted(finding.get("hints", [])),
    }

current = sorted(
    (identity(f) for f in json.load(open(raw_path))),
    key=lambda r: (r["file"], r["kind"], r["name"]),
)

baseline = json.load(open(baseline_path)) if os.path.exists(baseline_path) else []
def key(record):
    return (record["file"], record["kind"], record["name"])

current_keys = {key(r) for r in current}

if update:
    # Only ever removes: the baseline may only shrink (#351), so a new finding
    # is fixed in the code, never recorded here.
    kept = [r for r in baseline if key(r) in current_keys]
    with open(baseline_path, "w") as handle:
        json.dump(kept, handle, indent=2)
        handle.write("\n")
    print(f"baseline updated: removed {len(baseline) - len(kept)}, {len(kept)} remain")
    raise SystemExit(0)

baseline_keys = {key(r) for r in baseline}

new = [r for r in current if key(r) not in baseline_keys]
fixed = [r for r in baseline if key(r) not in current_keys]

print("Spotiglass dead-code scan")
print("=========================")
print(f"baseline: {len(baseline)}  current: {len(current)}")

if fixed:
    # A stale entry would let the same declaration come back unnoticed (#351).
    print(f"\n\u2717 {len(fixed)} baseline findings are gone. Thank you; remove them with:")
    print("    ./scripts/check-periphery.sh --update-baseline")
    for record in fixed:
        print(f"    - {record['file']}: {record['kind']} {record['name']}")

if new:
    print(f"\n\u2717 {len(new)} new findings:")
    for record in new:
        hints = ", ".join(record["hints"]) or "unused"
        print(f"    {record['file']}: {record['kind']} {record['name']} ({hints})")
    print("\nRemove the declaration, or wire it up. If it is genuinely needed and")
    print("unreferenced (protocol conformance, KVO), mark it `// periphery:ignore`")
    print("with the reason where it is declared; the baseline may only shrink.")
else:
    print("\n\u2713 0 new findings")

raise SystemExit(1 if new or fixed else 0)
PY
