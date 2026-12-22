#!/usr/bin/env bash
# =============================================================================
#  selftest.sh — offline tests for the exit codes of drift-check.sh and
#  lane-parity-check.sh.
#
#  A stub `forge` is put first on PATH. It prints the output of one canned run and
#  exits with that run's code, so the real wrappers and _check-result.sh run
#  unmodified. The stub picks the run from STUB_RUN (drift-check.sh) or from
#  STUB_CONFIG / STUB_SOURCE / STUB_DEST (the three legs of lane-parity-check.sh).
#  Needs only bash; no forge, no network.
#
#  Out of scope: what the Solidity scripts log. The canned runs copy the shape of
#  forge 1.8.1 output; `forge test` covers the checks themselves.
#
#  Usage: script/governance/selftest.sh
#  Exit:  0 all passed | 1 a test failed | 2 could not set up
# =============================================================================
set -uo pipefail

cd "$(dirname "$0")/../.." || exit 2
PASS=0
FAIL=0

ok() {
  PASS=$((PASS + 1))
  printf '  ok   %s\n' "$1"
}
bad() {
  FAIL=$((FAIL + 1))
  printf '  FAIL %s\n       expected [%s] got [%s]\n' "$1" "$3" "$2"
}
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "$2" "$3"; fi; }

TMP="$(mktemp -d)" || exit 2
trap 'rm -rf "$TMP"' EXIT

cat > "$TMP/forge" << 'STUB'
#!/usr/bin/env bash
run="${STUB_RUN:-}"
for arg in "$@"; do
  case "$arg" in
    'runConfig(string)') run="${STUB_CONFIG:-}" ;;
    'runSource(string)') run="${STUB_SOURCE:-}" ;;
    'runDest(string)') run="${STUB_DEST:-}" ;;
  esac
done

case "$run" in
  clean)
    printf '%s\n' 'Script ran successfully.' '== Logs ==' '  [DriftCheck] clean: sepolia' \
      '  CHECK_COMPLETE mismatches=0'
    exit 0
    ;;
  drift)
    printf '%s\n' 'Traces:' '    ├─ [0] console::log("DRIFT_DETECTED resolver owner") [staticcall]' \
      '    ├─ [0] console::log("CHECK_COMPLETE mismatches=2") [staticcall]' \
      '    └─ ← [Revert] DriftDetected(2)' '== Logs ==' '  DRIFT_DETECTED resolver owner' \
      '  DRIFT_DETECTED recorded rmn' \
      '  DRIFT_DETECTED total mismatches: 2' '  CHECK_COMPLETE mismatches=2' \
      'Error: script failed: DriftDetected(2)'
    exit 1
    ;;
  stopped)
    printf '%s\n' 'Error: script failed: ConfigLib: connected to chain 1 but sepolia is chain 11155111'
    exit 1
    ;;
  rpc-down)
    printf '%s\n' 'Error: EVM error' 'Context:' '- database error: failed to get account for 0x01: Max retries exceeded'
    exit 1
    ;;
  stopped-after-drift)
    printf '%s\n' 'Traces:' '    ├─ [0] console::log("DRIFT_DETECTED resolver owner") [staticcall]' \
      '    └─ ← [Revert] EvmError: Revert' '== Logs ==' '  DRIFT_DETECTED resolver owner' \
      'Error: script failed: EvmError: Revert'
    exit 1
    ;;
  result-in-trace-only)
    printf '%s\n' 'Traces:' '    ├─ [0] console::log("CHECK_COMPLETE mismatches=0") [staticcall]' \
      '    └─ ← [Revert] EvmError: Revert' 'Error: script failed: EvmError: Revert'
    exit 1
    ;;
  clean-line-but-failed)
    printf '%s\n' '== Logs ==' '  CHECK_COMPLETE mismatches=0' 'Error: script failed: EvmError: Revert'
    exit 1
    ;;
  drift-line-but-succeeded)
    printf '%s\n' 'Script ran successfully.' '== Logs ==' '  CHECK_COMPLETE mismatches=2'
    exit 0
    ;;
  finding-but-clean-result)
    printf '%s\n' 'Script ran successfully.' '== Logs ==' '  DRIFT_DETECTED resolver owner' \
      '  CHECK_COMPLETE mismatches=0'
    exit 0
    ;;
  two-result-lines)
    printf '%s\n' 'Script ran successfully.' '== Logs ==' '  CHECK_COMPLETE mismatches=0' \
      '  CHECK_COMPLETE mismatches=0'
    exit 0
    ;;
  no-result-line)
    printf '%s\n' 'Script ran successfully.' '== Logs ==' '  [DriftCheck] clean: sepolia'
    exit 0
    ;;
  *)
    echo "stub forge: no canned run for [$run]" >&2
    exit 99
    ;;
esac
STUB
chmod +x "$TMP/forge" || exit 2
export PATH="$TMP:$PATH"

drift() {
  STUB_RUN="$1" ./script/governance/drift-check.sh sepolia http://rpc.invalid 2>&1
}
parity() {
  STUB_CONFIG="$1" STUB_SOURCE="$2" STUB_DEST="$3" \
    ./script/governance/lane-parity-check.sh a-to-b http://rpc.invalid http://rpc.invalid 2>&1
}
incomplete() { echo "$1" | grep -c 'INCOMPLETE'; }

# ---------------------------------------------------------------- drift-check.sh
echo "drift-check: finished runs"
out="$(drift clean)"
check "clean exits 0" "$?" "0"
check "clean is not marked incomplete" "$(incomplete "$out")" "0"
out="$(drift drift)"
check "drift exits 1" "$?" "1"
check "finished drift is not marked incomplete" "$(incomplete "$out")" "0"

echo "drift-check: runs that did not finish"
out="$(drift stopped)"
check "a revert before any finding exits 2" "$?" "2"
check "and is marked incomplete" "$(incomplete "$out")" "1"
out="$(drift rpc-down)"
check "an RPC failure exits 2" "$?" "2"
out="$(drift stopped-after-drift)"
check "a stop after a finding exits 1" "$?" "1"
check "and says the list may be partial" "$(echo "$out" | grep -c 'may not be the full list')" "1"

echo "drift-check: the result line"
drift result-in-trace-only > /dev/null
check "a result line inside a trace does not count" "$?" "2"
drift clean-line-but-failed > /dev/null
check "mismatches=0 with a failed forge run exits 2" "$?" "2"
drift drift-line-but-succeeded > /dev/null
check "mismatches=2 with a successful forge run exits 2" "$?" "2"
drift finding-but-clean-result > /dev/null
check "a finding with mismatches=0 and a successful forge run exits 1" "$?" "1"
drift two-result-lines > /dev/null
check "two result lines exit 2" "$?" "2"
drift no-result-line > /dev/null
check "a successful forge run with no result line exits 2" "$?" "2"

# ---------------------------------------------------------------- lane-parity-check.sh
echo "lane-parity-check: all legs finish"
out="$(parity clean clean clean)"
check "three clean legs exit 0" "$?" "0"
check "nothing is marked incomplete" "$(incomplete "$out")" "0"
parity clean drift clean > /dev/null
check "a mismatch in one leg exits 1" "$?" "1"

echo "lane-parity-check: a leg does not finish"
out="$(parity clean clean rpc-down)"
check "no mismatch and one unfinished leg exits 2" "$?" "2"
check "the unfinished leg is named" "$(echo "$out" | grep -c 'did not finish: leg 3/3$')" "1"
out="$(parity drift clean stopped)"
check "a mismatch in leg 1 survives leg 3 not finishing" "$?" "1"
check "leg 3 is still named" "$(echo "$out" | grep -c 'did not finish: leg 3/3$')" "1"
parity stopped clean drift > /dev/null
check "a mismatch in leg 3 survives leg 1 not finishing" "$?" "1"
out="$(parity stopped rpc-down stopped-after-drift)"
check "a finding in an unfinished leg exits 1" "$?" "1"
check "every unfinished leg is named" "$(echo "$out" | grep -c 'did not finish: leg 1/3 2/3 3/3$')" "1"

echo
echo "passed: $PASS  failed: $FAIL"
[ "$FAIL" -eq 0 ]
