#!/usr/bin/env bash
# =============================================================================
#  drift-check.sh — CI-schedulable wrapper around DriftCheck.s.sol.
#
#  Distinct exit codes:
#     0  clean        — the check finished and on-chain state matches declared config
#     1  drift        — at least one mismatch (script emitted DRIFT_DETECTED)
#     2  rpc-unavail  — the check did not finish and reported no drift (could not
#                       reach the RPC / a config file did not load / other failures)
#
#  A check that reported drift and then did not finish exits 1 and says so in its
#  last line: the DRIFT_DETECTED lines above it may not be the full list.
#
#  Usage: script/governance/drift-check.sh <chainAlias> <rpcUrl>
# =============================================================================
set -uo pipefail

ALIAS="${1:?usage: drift-check.sh <chainAlias> <rpcUrl>}"
RPC_URL="${2:?usage: drift-check.sh <chainAlias> <rpcUrl>}"

# shellcheck source=script/governance/_check-result.sh
. "$(dirname "$0")/_check-result.sh"

OUT="$(forge script script/governance/DriftCheck.s.sol --tc DriftCheck \
  --sig 'run(string)' "$ALIAS" \
  --rpc-url "$RPC_URL" 2>&1)"
CODE=$?

echo "$OUT"

case "$(classify_run "$CODE" "$OUT")" in
  clean)
    exit 0
    ;;
  drift)
    exit 1
    ;;
  stopped-drift)
    echo "[drift-check] INCOMPLETE: the check stopped before its end; the DRIFT_DETECTED lines above may not be the full list"
    exit 1
    ;;
  *)
    echo "[drift-check] INCOMPLETE: the check stopped before its end and reported no drift"
    exit 2
    ;;
esac
