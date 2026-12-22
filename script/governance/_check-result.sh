#!/usr/bin/env bash
# =============================================================================
#  _check-result.sh — sourced by drift-check.sh and lane-parity-check.sh.
#
#  Reads one `forge script` run of DriftCheck.s.sol or LaneParityCheck.s.sol. The
#  script logs `DRIFT_DETECTED ...` per finding and, when it reaches its end,
#  `CHECK_COMPLETE mismatches=<n>` as its last line (CheckLib.logComplete).
#
#  classify_run <forge exit code> <forge output> prints one word:
#     clean          the run finished with no finding
#     drift          the run finished with findings
#     stopped        the run did not finish and logged no finding
#     stopped-drift  the run logged a finding and then did not finish
#
#  A run finished when its output holds exactly one CHECK_COMPLETE line and that line
#  agrees with forge's exit code: 0 with n = 0, non-zero with n > 0. A run with n = 0
#  and a DRIFT_DETECTED line is not clean: it counts as stopped-drift.
# =============================================================================

# Matches log lines, not trace lines.
RESULT_LINE='^[[:space:]]*CHECK_COMPLETE mismatches=[0-9]+[[:space:]]*$'
DRIFT_LINE='^[[:space:]]*DRIFT_DETECTED'

classify_run() {
  local code="$1" out="$2" results mismatches findings=0

  if printf '%s\n' "$out" | grep -qE "$DRIFT_LINE"; then
    findings=1
  fi

  results="$(printf '%s\n' "$out" | grep -E "$RESULT_LINE")"
  if [ -n "$results" ] && [ "$(printf '%s\n' "$results" | wc -l)" -eq 1 ]; then
    mismatches="$(printf '%s\n' "$results" | tr -cd '0-9' | sed 's/^0*//')"
    if [ "$code" -eq 0 ] && [ -z "$mismatches" ] && [ "$findings" -eq 0 ]; then
      echo clean
      return
    fi
    if [ "$code" -ne 0 ] && [ -n "$mismatches" ]; then
      echo drift
      return
    fi
  fi

  if [ "$findings" -eq 1 ]; then
    echo stopped-drift
  else
    echo stopped
  fi
}
