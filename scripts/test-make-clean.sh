#!/usr/bin/env bash
# Replays #383: `make clean` used to delete DerivedData and then every
# Keychain item for the Spotify login, so cleaning build output signed you out.
#
# Runs the real Makefile targets with a fake `security` first on PATH. The fake
# pretends two refresh tokens are stored and logs every call, so the test sees
# exactly what each target would have done to the Keychain without touching it.
# Every build folder `make clean` removes (DERIVED_DATA, SPEED_DERIVED_DATA,
# PERIPHERY_DERIVED_DATA) points at a temp folder, so the real build output is
# left alone: `make test` runs this, and the speed and dead-code scan builds must
# survive it. A fake `rm`, also first on PATH, refuses and reports any delete
# outside that temp folder, so a build folder added to `clean` without an
# override here fails the test instead of deleting the real one (#901).
#
# Needs only bash and make, so it runs on Linux too.
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap '/bin/rm -rf "$work"' EXIT

mkdir -p "$work/bin"
cat >"$work/bin/security" <<'FAKE'
#!/usr/bin/env bash
echo "$*" >>"$FAKE_SECURITY_LOG"
if [[ "${1:-}" == "delete-generic-password" ]]; then
  if [[ -n "${FAKE_SECURITY_FAIL:-}" ]]; then
    exit "$FAKE_SECURITY_FAIL" # e.g. 36: the Keychain refused (locked, access denied)
  fi
  left="$(cat "$FAKE_SECURITY_ITEMS")"
  if (( left > 0 )); then
    echo $((left - 1)) >"$FAKE_SECURITY_ITEMS"
    exit 0
  fi
  exit 44 # errSecItemNotFound, what the real tool returns once nothing is left
fi
exit 1
FAKE
chmod +x "$work/bin/security"

cat >"$work/bin/rm" <<'FAKE'
#!/usr/bin/env bash
# Deletes only inside FAKE_RM_ROOT; anything else is logged and left alone.
allowed=()
refused=0
for arg in "$@"; do
  case "$arg" in
    -*) allowed+=("$arg"); continue ;;
  esac
  path="$arg"
  [[ "$path" == /* ]] || path="$PWD/$path"
  if [[ "$path" == "$FAKE_RM_ROOT"/* ]]; then
    allowed+=("$arg")
  else
    echo "$arg" >>"$FAKE_RM_REFUSED"
    refused=1
  fi
done
/bin/rm "${allowed[@]}"
exit "$refused"
FAKE
chmod +x "$work/bin/rm"

export FAKE_SECURITY_LOG="$work/security.log"
export FAKE_SECURITY_ITEMS="$work/items"
export FAKE_RM_ROOT="$work"
export FAKE_RM_REFUSED="$work/rm-refused"
export PATH="$work/bin:$PATH"

fail=0
reset() {
  : >"$FAKE_SECURITY_LOG"
  echo 2 >"$FAKE_SECURITY_ITEMS"
  for folder in DerivedData DerivedData-speed DerivedData-periphery; do
    mkdir -p "$work/$folder/Build"
    touch "$work/$folder/Build/stale.o"
  done
}
run_make() {
  # Run the nested make in an empty environment. Under `make test` the parent's
  # flags and command-line variables arrive through MAKEFLAGS (`make test
  # PATH=...` put the real `security` back in front of the fake), and an
  # exported shell function named `security` would win over any file on PATH.
  # Either way the test itself would sign you out for real.
  env -i PATH="$PATH" HOME="$HOME" \
    FAKE_SECURITY_LOG="$FAKE_SECURITY_LOG" FAKE_SECURITY_ITEMS="$FAKE_SECURITY_ITEMS" \
    FAKE_SECURITY_FAIL="${FAKE_SECURITY_FAIL:-}" \
    FAKE_RM_ROOT="$FAKE_RM_ROOT" FAKE_RM_REFUSED="$FAKE_RM_REFUSED" \
    make -s -C "$repo" "$@" DERIVED_DATA="$work/DerivedData" \
    SPEED_DERIVED_DATA="$work/DerivedData-speed" \
    PERIPHERY_DERIVED_DATA="$work/DerivedData-periphery"
}

# make clean: build output gone, login untouched.
reset
if ! run_make clean >/dev/null 2>&1 || [[ -s "$FAKE_RM_REFUSED" ]]; then
  echo "FAIL: make clean in this test would delete outside its temp folder (or failed):" >&2
  cat "$FAKE_RM_REFUSED" >&2 2>/dev/null || true
  fail=1
fi
for folder in DerivedData DerivedData-speed DerivedData-periphery; do
  if [[ -e "$work/$folder" ]]; then
    echo "FAIL: make clean left $folder behind" >&2
    fail=1
  fi
done
if grep -q '^delete-generic-password' "$FAKE_SECURITY_LOG"; then
  echo "FAIL: make clean deleted Keychain items (signs you out of Spotify):" >&2
  grep '^delete-generic-password' "$FAKE_SECURITY_LOG" >&2
  fail=1
fi
if [[ "$(cat "$FAKE_SECURITY_ITEMS")" != 2 ]]; then
  echo "FAIL: make clean changed the stored login" >&2
  fail=1
fi

# make sign-out: every stored login item gone, build output untouched.
reset
run_make sign-out >/dev/null
if [[ "$(cat "$FAKE_SECURITY_ITEMS")" != 0 ]]; then
  echo "FAIL: make sign-out left $(cat "$FAKE_SECURITY_ITEMS") login item(s) in the Keychain" >&2
  fail=1
fi
service="$(awk -F':= ' '/^KEYCHAIN_SERVICE/ { print $2 }' "$repo/Makefile")"
if grep '^delete-generic-password' "$FAKE_SECURITY_LOG" | grep -v -- "-s $service\$" >/dev/null; then
  echo "FAIL: make sign-out deleted something other than service $service:" >&2
  cat "$FAKE_SECURITY_LOG" >&2
  fail=1
fi
if [[ ! -e "$work/DerivedData/Build/stale.o" ]]; then
  echo "FAIL: make sign-out removed build output" >&2
  fail=1
fi

# make sign-out when the Keychain refuses: must fail, not report success with
# the login still stored (the auth-reset recipe chains it with &&).
reset
export FAKE_SECURITY_FAIL=36
if run_make sign-out >/dev/null 2>&1; then
  echo "FAIL: make sign-out succeeded although the Keychain refused to delete the login" >&2
  fail=1
fi
if [[ "$(cat "$FAKE_SECURITY_ITEMS")" != 2 ]]; then
  echo "FAIL: make sign-out changed the login although every delete was refused" >&2
  fail=1
fi
unset FAKE_SECURITY_FAIL

if (( fail )); then
  exit 1
fi
echo "OK: make clean keeps the Spotify login; make sign-out removes it and fails loudly when it cannot"
