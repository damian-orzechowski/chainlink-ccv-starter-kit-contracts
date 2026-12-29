#!/usr/bin/env bash
# =============================================================================
#  _bootstrap-chain.sh <alias> <configPath> <templatePath> <flatSourceFile> <sourceName> <requestedSelector>
#
#  Seeds config/chains/<alias>.json from the template plus a source's CCIP-core fields.
#  The owned field set and comparison rules live in core-fields.jq, shared with
#  _merge-core.sh.
#
#  The source's chainSelector must equal <requestedSelector>, or nothing is written.
#
#  NEVER overwrites. If the target does not exist it is created from the template with
#  alias, chainSelector and the core fields filled in from the source: a complete file,
#  nothing left to hand-fill. If the target already exists, nothing is written: the core fields are
#  compared and any difference is reported as a WARN — an existing file may carry an
#  `rmn` already immutable in a deployed verifier.
#
#  A new file is published without replacing anything: if another writer creates the
#  target between the existence check and the write, the run stops and writes nothing.
#
#  Exit: 0 created or identical | 1 differs (nothing written) | 2 guard fail (including
#  a target created by another writer mid-run) or error.
# =============================================================================
set -uo pipefail

ALIAS="${1:?usage: _bootstrap-chain.sh <alias> <config> <template> <flat> <sourceName> <requestedSelector>}"
CONFIG_PATH="${2:?}"
TEMPLATE_PATH="${3:?}"
FLAT_PATH="${4:?}"
SOURCE_NAME="${5:?}"
REQUESTED_SELECTOR="${6:?}"

HERE="$(cd "$(dirname "$0")" && pwd)"
jqlib() { jq -L "$HERE" "$@"; }
# fail <what>: report a failed jq read and exit 2 without writing.
fail() {
    echo "  ERROR $ALIAS: could not $1 (jq error above); nothing written" >&2
    exit 2
}

# Also checked in ccip-config-source.sh; here it covers a source file that script did not produce.
SRC_SELECTOR="$(jq -r '.chainSelector | tostring' "$FLAT_PATH")" || fail "read the source chainSelector"
if [ "$SRC_SELECTOR" != "$REQUESTED_SELECTOR" ]; then
    echo "  GUARD FAIL $ALIAS: source chainSelector $SRC_SELECTOR != requested $REQUESTED_SELECTOR"
    exit 2
fi

# ---------------------------------------------------------------- existing file
if [ -f "$CONFIG_PATH" ]; then
    CFG_SELECTOR="$(jq -r '.chainSelector | tostring' "$CONFIG_PATH")" || fail "read the config chainSelector"
    if [ "$SRC_SELECTOR" != "$CFG_SELECTOR" ]; then
        echo "  GUARD FAIL $ALIAS: source chainSelector $SRC_SELECTOR != config $CFG_SELECTOR"
        exit 2
    fi

    DIFF_LINES="$(jqlib -r --slurpfile src "$FLAT_PATH" \
        'include "core-fields"; diff_lines(.; $src[0])' "$CONFIG_PATH")" || fail "compare the core fields"

    if [ -z "$DIFF_LINES" ]; then
        CORE_LIST="$(jqlib -rn 'include "core-fields"; core | join("/")')"
        echo "  OK $ALIAS: $CONFIG_PATH exists and its $CORE_LIST already agree with the $SOURCE_NAME source"
        exit 0
    fi

    echo "  WARN $ALIAS: $CONFIG_PATH exists and DIFFERS from the $SOURCE_NAME source."
    while IFS= read -r line; do printf '      - %s\n' "$line"; done <<< "$DIFF_LINES"
    echo "      Nothing written. Bootstrap never overwrites an existing config."
    echo "      To review:  sync-ccip-config.sh check $ALIAS"
    echo "      To accept:  sync-ccip-config.sh sync  $ALIAS"
    exit 1
fi

# ---------------------------------------------------------------- new file
mkdir -p "$(dirname "$CONFIG_PATH")"
TMP="$(mktemp "$(dirname "$CONFIG_PATH")/.bootstrap.XXXXXX")" || exit 2
trap 'rm -f "$TMP"' EXIT

# chainSelector stays a string: it is a uint64 and exceeds the 2^53 range most JSON
# tooling handles safely. chainId is small, and every hand-written config carries it as a
# number, so normalise it to one rather than leave the source's string form.
jqlib --slurpfile src "$FLAT_PATH" --arg alias "$ALIAS" --indent 2 'include "core-fields";
    $src[0] as $s
    | .alias = $alias
    | .chainSelector = ($s.chainSelector | tostring)
    | reduce (seeded(.; $s)[]) as $k (.;
        .[$k] = (if $k == "chainId" then ($s[$k] | tonumber) else $s[$k] end))
' "$TEMPLATE_PATH" > "$TMP" || exit 2

jq -e . "$TMP" > /dev/null 2>&1 || {
    echo "  ERROR $ALIAS: refusing to write malformed JSON" >&2
    exit 2
}

SEEDED="$(jqlib -r --slurpfile src "$FLAT_PATH" \
    'include "core-fields"; seeded(.; $src[0]) | join(", ")' "$TEMPLATE_PATH")" || fail "list the seeded fields"

# Publish with a hard link, not mv: link() fails when the target exists, so a file that
# another bootstrap or a manual edit created after the existence check above is never
# replaced (mv would rename over it). The EXIT trap then removes the temp name.
if ! ln "$TMP" "$CONFIG_PATH" 2> /dev/null; then
    if [ -e "$CONFIG_PATH" ]; then
        echo "  GUARD FAIL $ALIAS: $CONFIG_PATH was created by another writer while bootstrapping."
        echo "      Nothing written. Re-run bootstrap to compare that file with the $SOURCE_NAME source."
        exit 2
    fi
    echo "  ERROR could not link $TMP to $CONFIG_PATH" >&2
    exit 2
fi

echo "  CREATED $CONFIG_PATH from $SOURCE_NAME: $SEEDED"
exit 0
