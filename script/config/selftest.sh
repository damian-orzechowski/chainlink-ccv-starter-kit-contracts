#!/usr/bin/env bash
# =============================================================================
#  selftest.sh — offline tests for the config-sync write and override semantics.
#
#  The real scripts are copied into a temp tree and testdata/_stub-source.sh is dropped
#  in under the name `ccip-config-source.sh`, so the orchestrator, merge, bootstrap and
#  core-fields.jq run unmodified against fixture data. Needs only bash and jq; no
#  network. Never touches the real config/ tree.
#
#  ccip-config-source.sh itself runs against fake `curl`s that serve fixed responses, and
#  deployments-report.sh against fixture records in a second temp tree.
#
#  Usage: script/config/selftest.sh
#  Exit:  0 all passed | 1 a test failed | 2 MISSING_TOOL
# =============================================================================
set -uo pipefail

for tool in jq bash; do
    command -v "$tool" > /dev/null 2>&1 || {
        echo "[selftest] MISSING_TOOL: '$tool' not found on PATH" >&2
        exit 2
    }
done

cd "$(dirname "$0")/../.." || exit 2
REPO="$PWD"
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
check() { [ "$2" = "$3" ] && ok "$1" || bad "$1" "$2" "$3"; }

# ---------------------------------------------------------------- isolated tree
TMP="$(mktemp -d)" || exit 2
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/script/config" "$TMP/config/chains"
cp "$REPO"/script/config/sync-ccip-config.sh \
    "$REPO"/script/config/_merge-core.sh \
    "$REPO"/script/config/_bootstrap-chain.sh \
    "$REPO"/script/config/_ccip-api.sh \
    "$REPO"/script/config/core-fields.jq "$TMP/script/config/"
# The stub stands in for the real fetch, under the name the orchestrator invokes.
cp "$REPO"/script/config/testdata/_stub-source.sh "$TMP/script/config/ccip-config-source.sh"
cp "$REPO"/config/chains/_template.json "$TMP/config/chains/"

# Fixtures are copied too, so a test may add markers (e.g. an unreachable selector) without
# shipping them in the repo.
cp -R "$REPO"/script/config/testdata "$TMP/testdata"
export FIXTURE_DIR="$TMP/testdata"
: > "$FIXTURE_DIR/5555.unreachable" # the stub exits 5 (API_UNREACHABLE) for this selector
SYNC="$TMP/script/config/sync-ccip-config.sh"
CFG="$TMP/config/chains/fixture.json"
SOURCE_RMN="0xNNNN000000000000000000000000000000000001"
LOCAL_RMN="0xBEEF000000000000000000000000000000000001"

run() { bash "$SYNC" "$@" 2>&1; }
# A content hash is the assertion that matters: "did this command leave the file alone?"
hash_of() { [ -f "$1" ] && shasum "$1" | cut -d' ' -f1 || echo "ABSENT"; }
edit() { jq "$1" "$CFG" > "$TMP/edit.json" && mv "$TMP/edit.json" "$CFG"; }

# ---------------------------------------------------------------- bootstrap
echo "bootstrap: target absent"
out="$(run bootstrap fixture 1111)"
rc=$?
check "exit 0" "$rc" "0"
check "creates the file" "$([ -f "$CFG" ] && echo yes || echo no)" "yes"
check "reports CREATED" "$(echo "$out" | grep -c CREATED)" "1"
check "seeds router" "$(jq -r .router "$CFG")" "0xRRRR000000000000000000000000000000000001"
check "seeds rmn" "$(jq -r .rmn "$CFG")" "$SOURCE_RMN"
check "seeds feeTokens" "$(jq -r '.feeTokens[0]' "$CFG")" "0xTTTT000000000000000000000000000000000001"
check "seeds explorerAddressPath" "$(jq -r .explorerAddressPath "$CFG")" "https://fixture.example/address"
check "chainId normalised to a number" "$(jq -r '.chainId|type' "$CFG")" "number"
check "chainSelector kept a string" "$(jq -r '.chainSelector|type' "$CFG")" "string"
check "no key outside the schema" "$(jq -r 'keys_unsorted|join(",")' "$CFG")" "alias,chainId,chainSelector,router,rmn,feeTokens,explorerAddressPath"
BOOT_HASH="$(hash_of "$CFG")"

echo "bootstrap: target present, agrees"
before="$(hash_of "$CFG")"
out="$(run bootstrap fixture 1111)"
rc=$?
check "exit 0" "$rc" "0"
check "reports OK" "$(echo "$out" | grep -c ' OK ')" "1"
check "file unchanged" "$(hash_of "$CFG")" "$before"

echo "bootstrap: target present, differs — must NOT overwrite"
edit ".rmn = \"$LOCAL_RMN\""
before="$(hash_of "$CFG")"
out="$(run bootstrap fixture 1111)"
rc=$?
check "exit 1" "$rc" "1"
check "reports WARN" "$(echo "$out" | grep -c WARN)" "1"
check "says nothing written" "$(echo "$out" | grep -c 'Nothing written')" "1"
check "file unchanged" "$(hash_of "$CFG")" "$before"
check "local value survives" "$(jq -r .rmn "$CFG")" "$LOCAL_RMN"

echo "bootstrap: wrong selector for an existing alias"
before="$(hash_of "$CFG")"
run bootstrap fixture 9999 > /dev/null 2>&1
rc=$?
check "non-zero exit" "$([ "$rc" -ne 0 ] && echo yes || echo no)" "yes"
check "file unchanged" "$(hash_of "$CFG")" "$before"

echo "bootstrap: source serves a different selector — must not create the file"
jq '.chainSelector = "1111"' "$FIXTURE_DIR/1111.json" > "$FIXTURE_DIR/3333.json"
out="$(run bootstrap mismatch 3333)"
rc=$?
check "non-zero exit" "$([ "$rc" -ne 0 ] && echo yes || echo no)" "yes"
check "reports GUARD FAIL" "$(echo "$out" | grep -c 'GUARD FAIL')" "1"
check "no file created" "$([ -f "$TMP/config/chains/mismatch.json" ] && echo yes || echo no)" "no"
rm -f "$TMP/config/chains/mismatch.json"

echo "bootstrap: source fails — must not leave a partial file"
run bootstrap missing 9999 > /dev/null 2>&1
rc=$?
check "non-zero exit" "$([ "$rc" -ne 0 ] && echo yes || echo no)" "yes"
check "no file created" "$([ -f "$TMP/config/chains/missing.json" ] && echo yes || echo no)" "no"

# ---------------------------------------------------------------- check
echo "check: differs — read-only, must never write"
before="$(hash_of "$CFG")"
out="$(run check fixture)"
rc=$?
check "exit 1" "$rc" "1"
check "reports MISMATCH" "$(echo "$out" | grep -c MISMATCH)" "1"
check "file unchanged" "$(hash_of "$CFG")" "$before"

# ---------------------------------------------------------------- sync
echo "sync: differs — overwrites ONLY the core fields"
cp "$CFG" "$TMP/before-sync.json"
out="$(ALLOW_RMN_CHANGE=true run sync fixture)"
rc=$?
check "exit 0" "$rc" "0"
check "reports WROTE" "$(echo "$out" | grep -c WROTE)" "1"
check "core field taken from source" "$(jq -r .rmn "$CFG")" "$SOURCE_RMN"
check "every non-core field byte-identical" \
    "$(diff <(jq -S 'del(.rmn)' "$TMP/before-sync.json") <(jq -S 'del(.rmn)' "$CFG") > /dev/null && echo same || echo differs)" \
    "same"
check "sync output byte-identical to a fresh bootstrap (committed files round-trip)" "$(hash_of "$CFG")" "$BOOT_HASH"

echo "chainId: a zero is filled by sync"
edit '.chainId = 0'
out="$(run sync fixture)"
rc=$?
check "exit 0" "$rc" "0"
check "chainId filled" "$(jq -r .chainId "$CFG")" "1111"
check "chainId written as a number" "$(jq -r '.chainId|type' "$CFG")" "number"

echo "chainId: a different non-zero value is a CONFLICT, never written"
edit '.chainId = 9999'
before="$(hash_of "$CFG")"
out="$(run check fixture)"
rc=$?
check "check exits 1" "$rc" "1"
check "check reports CONFLICT" "$(echo "$out" | grep -c 'CONFLICT fixture: chainId: config=9999 source=1111')" "1"
out="$(run sync fixture)"
rc=$?
check "sync exits 1" "$rc" "1"
check "sync reports CONFLICT" "$(echo "$out" | grep -c 'CONFLICT fixture')" "1"
check "file unchanged" "$(hash_of "$CFG")" "$before"
edit '.chainId = 1111'

echo "sync: already agrees"
before="$(hash_of "$CFG")"
out="$(run sync fixture)"
rc=$?
check "exit 0" "$rc" "0"
check "reports MATCH" "$(echo "$out" | grep -c MATCH)" "1"
check "file unchanged" "$(hash_of "$CFG")" "$before"

echo "malformed feeTokens: a jq failure is an ERROR, never a MATCH"
edit '.feeTokens = "0xTTTT000000000000000000000000000000000001" | .router = "0xDDDD000000000000000000000000000000000001"'
before="$(hash_of "$CFG")"
out="$(run check fixture)"
rc=$?
check "check exits 2" "$rc" "2"
check "check reports ERROR" "$(echo "$out" | grep -c 'ERROR fixture')" "1"
check "check does not report MATCH" "$(echo "$out" | grep -c MATCH)" "0"
out="$(run sync fixture)"
rc=$?
check "sync exits 2" "$rc" "2"
check "sync does not report MATCH" "$(echo "$out" | grep -c MATCH)" "0"
check "file unchanged" "$(hash_of "$CFG")" "$before"
out="$(run bootstrap fixture 1111)"
rc=$?
check "bootstrap exits 2" "$rc" "2"
check "bootstrap does not report OK" "$(echo "$out" | grep -c ' OK fixture')" "0"
check "file unchanged by bootstrap" "$(hash_of "$CFG")" "$before"
edit '.feeTokens = ["0xTTTT000000000000000000000000000000000001"] | .router = "0xRRRR000000000000000000000000000000000001"'

# ---------------------------------------------------------------- feeTokens append-only
echo "feeTokens: a token the upstream dropped is kept - NOTE, not drift"
edit '.feeTokens += ["0xAAAA000000000000000000000000000000000001"]'
before="$(hash_of "$CFG")"
out="$(run check fixture)"
rc=$?
check "check exits 0" "$rc" "0"
check "check reports the NOTE" "$(echo "$out" | grep -c 'upstream no longer serves fee token')" "1"
check "check still reports MATCH" "$(echo "$out" | grep -c MATCH)" "1"
out="$(run sync fixture)"
rc=$?
check "sync exits 0" "$rc" "0"
check "sync writes nothing" "$(hash_of "$CFG")" "$before"
check "local token kept" "$(jq -r '.feeTokens|length' "$CFG")" "2"

echo "feeTokens: an upstream addition is drift and syncs in as an APPEND (union)"
edit '.feeTokens = ["0xAAAA000000000000000000000000000000000001"]' # source token missing, local-only token kept
out="$(run check fixture)"
rc=$?
check "check exits 1" "$rc" "1"
check "names the field" "$(echo "$out" | grep -c 'feeTokens:')" "1"
out="$(run sync fixture)"
rc=$?
check "sync exits 0" "$rc" "0"
check "union written: local kept, upstream appended" \
    "$(jq -c '.feeTokens | sort' "$CFG")" \
    '["0xAAAA000000000000000000000000000000000001","0xTTTT000000000000000000000000000000000001"]'
# restore agreement with the source for the sections below
edit '.feeTokens = ["0xTTTT000000000000000000000000000000000001"]'

echo "feeTokens: a case-variant duplicate in the config is drift and sync collapses it"
edit '.feeTokens = ["0xTTTT000000000000000000000000000000000001","0xtttt000000000000000000000000000000000001"]'
out="$(run check fixture)"
rc=$?
check "check exits 1" "$rc" "1"
check "names the field" "$(echo "$out" | grep -c 'feeTokens:')" "1"
out="$(run sync fixture)"
rc=$?
check "sync exits 0" "$rc" "0"
check "duplicate collapsed to one entry" "$(jq -r '.feeTokens|length' "$CFG")" "1"
check "first casing kept" "$(jq -r '.feeTokens[0]' "$CFG")" "0xTTTT000000000000000000000000000000000001"

# ---------------------------------------------------------------- explorer path
echo "explorerAddressPath: a changed explorer is drift like any other core field"
edit '.explorerAddressPath = "https://old-explorer.example/address"'
before="$(hash_of "$CFG")"
out="$(run check fixture)"
rc=$?
check "exit 1" "$rc" "1"
check "names the field" "$(echo "$out" | grep -c 'explorerAddressPath')" "1"
check "file unchanged by check" "$(hash_of "$CFG")" "$before"
run sync fixture > /dev/null
check "sync accepts the new explorer" "$(jq -r .explorerAddressPath "$CFG")" "https://fixture.example/address"

echo "explorerAddressPath: a trailing slash is not a difference"
edit '.explorerAddressPath = "https://fixture.example/address/"'
before="$(hash_of "$CFG")"
out="$(run check fixture)"
rc=$?
check "exit 0" "$rc" "0"
check "reports MATCH" "$(echo "$out" | grep -c MATCH)" "1"
check "no rewrite for a cosmetic slash" "$(hash_of "$CFG")" "$before"
edit '.explorerAddressPath = "https://fixture.example/address"'

echo "explorerAddressPath: upstream serving no explorer never wipes the operator's value"
CFG2="$TMP/config/chains/noexplorer.json"
run bootstrap noexplorer 2222 > /dev/null
check "bootstrap leaves it empty when upstream has none" "$(jq -r .explorerAddressPath "$CFG2")" ""
# The operator fills it by hand for a chain the API has no explorer for.
jq '.explorerAddressPath = "https://private-explorer.internal/address"' "$CFG2" > "$TMP/e.json" && mv "$TMP/e.json" "$CFG2"
before="$(hash_of "$CFG2")"
out="$(run check noexplorer)"
rc=$?
check "null source is not drift" "$rc" "0"
out="$(run sync noexplorer)"
check "sync leaves the hand-set value alone" "$(jq -r .explorerAddressPath "$CFG2")" "https://private-explorer.internal/address"
check "file byte-identical after sync" "$(hash_of "$CFG2")" "$before"
rm -f "$CFG2"

echo "check --all: a chain the upstream does not know is SKIPPED, not a failure"
cat > "$TMP/config/chains/localchain.json" <<'JSON'
{"alias":"localchain","chainId":31337,"chainSelector":"424242","router":"0x0000000000000000000000000000000000000001","rmn":"0x0000000000000000000000000000000000000001","feeTokens":[],"explorerAddressPath":""}
JSON
before="$(hash_of "$TMP/config/chains/localchain.json")"
out="$(run check --all)"
rc=$?
check "sweep exits 0" "$rc" "0"
check "reports SKIP for the unknown chain" "$(echo "$out" | grep -c 'SKIP localchain')" "1"
check "still checks the known chain" "$(echo "$out" | grep -cE 'MATCH|MISMATCH')" "1"
check "unknown chain file unchanged" "$(hash_of "$TMP/config/chains/localchain.json")" "$before"

echo "check <name>: naming the unknown chain explicitly IS a failure"
out="$(run check localchain)"
rc=$?
check "named 404 exits non-zero" "$([ "$rc" -ne 0 ] && echo yes || echo no)" "yes"

echo "unknown key: the sync neither reads nor removes it (ConfigLib rejects it at load)"
edit '.stray = "operator data in the wrong file"'
before="$(hash_of "$CFG")"
out="$(run check fixture)"
rc=$?
check "check still reports a match" "$rc" "0"
run sync fixture > /dev/null
check "sync leaves the key in place" "$(jq -r .stray "$CFG")" "operator data in the wrong file"
check "file unchanged" "$(hash_of "$CFG")" "$before"
edit 'del(.stray)'

echo "source unreachable: no verdict, exit 2, nothing written"
CFG3="$TMP/config/chains/unreachable.json"
jq '.alias = "unreachable" | .chainSelector = "5555"' "$CFG" > "$CFG3"
before="$(hash_of "$CFG3")"
out="$(run check unreachable)"
rc=$?
check "named check exits 2" "$rc" "2"
check "reports UNREACHABLE" "$(echo "$out" | grep -c 'UNREACHABLE unreachable')" "1"
out="$(run check --all)"
rc=$?
check "sweep with a clean chain exits 2" "$rc" "2"
check "sweep still reports the clean chain" "$(echo "$out" | grep -c ' MATCH fixture')" "1"
edit ".rmn = \"$LOCAL_RMN\""
out="$(run check --all)"
rc=$?
check "drift outranks a missing verdict in a sweep" "$rc" "1"
edit ".rmn = \"$SOURCE_RMN\""
out="$(run sync unreachable)"
rc=$?
check "sync exits 2" "$rc" "2"
check "sync writes nothing" "$(hash_of "$CFG3")" "$before"
run bootstrap fresh 5555 > /dev/null 2>&1
rc=$?
check "bootstrap exits non-zero" "$([ "$rc" -ne 0 ] && echo yes || echo no)" "yes"
check "bootstrap creates no file" "$([ -f "$TMP/config/chains/fresh.json" ] && echo yes || echo no)" "no"
rm -f "$CFG3"

echo "sync --all: refused"
out="$(run sync --all)"
rc=$?
check "non-zero exit" "$([ "$rc" -ne 0 ] && echo yes || echo no)" "yes"
check "names the reason" "$(echo "$out" | grep -c 'per-chain decision')" "1"

echo "bootstrap: target created by another writer mid-run — must NOT be replaced"
# A jq wrapper writes the target while the new file is rendered (the only jq call with
# --indent), i.e. after the existence check: the window a concurrent bootstrap or a
# manual edit would hit.
RACE_BIN="$TMP/racebin"
RACE_CFG="$TMP/config/chains/racer.json"
RACE_JSON='{"alias":"racer","writer":"other"}'
mkdir -p "$RACE_BIN"
cat > "$RACE_BIN/jq" << SH
#!/usr/bin/env bash
case " \$* " in *" --indent "*) printf '%s\n' '$RACE_JSON' > "$RACE_CFG" ;; esac
exec "$(command -v jq)" "\$@"
SH
chmod +x "$RACE_BIN/jq"
out="$(PATH="$RACE_BIN:$PATH" bash "$SYNC" bootstrap racer 1111 2>&1)"
rc=$?
check "exit 2" "$rc" "2"
check "reports GUARD FAIL" "$(echo "$out" | grep -c 'GUARD FAIL racer: .* created by another writer')" "1"
check "the other writer's file is kept" "$(cat "$RACE_CFG")" "$RACE_JSON"
rm -f "$RACE_CFG"

# ---------------------------------------------------------------- hygiene
echo "hygiene"
check "no temp files left in the config dir" \
    "$(find "$TMP/config/chains" -name '.*' -type f | wc -l | tr -d ' ')" "0"

# ================================================================ rmn/router gate
# `sync` refuses to change rmn while a recorded verifier was built on the current value,
# and refuses any router change, unless ALLOW_RMN_CHANGE / ALLOW_ROUTER_CHANGE is set.
# `check` stays read-only and names the override a pending change would need.
DEP_DIR="$TMP/config/deployments"
DEP="$DEP_DIR/fixture.json"
SOURCE_ROUTER="0xRRRR000000000000000000000000000000000001"
LOCAL_ROUTER="0xBEEF000000000000000000000000000000000002"
mkdir -p "$DEP_DIR"
# record_rmn <rmn>: a deployment record whose one verifier was built on <rmn>.
record_rmn() {
    jq -n --arg rmn "$1" '{alias: "fixture", verifiers: [{versionTag: "0x00010001", address: "0x0000000000000000000000000000000000000001", args: {rmn: $rmn}}]}' > "$DEP"
}
# Lowercased: the match against the config's rmn is case-insensitive.
record_rmn "$(echo "$LOCAL_RMN" | tr '[:upper:]' '[:lower:]')"

echo "gate: rmn change while a recorded verifier holds the current rmn - refused"
edit ".rmn = \"$LOCAL_RMN\" | .explorerAddressPath = \"https://old-explorer.example/address\""
before="$(hash_of "$CFG")"
out="$(run sync fixture)"
rc=$?
check "sync exits 1" "$rc" "1"
check "reports REFUSED for rmn" "$(echo "$out" | grep -c 'REFUSED fixture: rmn change')" "1"
check "names the verifier" "$(echo "$out" | grep -c '0x00010001')" "1"
check "says how to override" "$(echo "$out" | grep -c 'ALLOW_RMN_CHANGE=true')" "1"
check "nothing written, not even the ungated field" "$(hash_of "$CFG")" "$before"

echo "gate: check names the pending rmn change and its override, read-only"
out="$(ALLOW_RMN_CHANGE=true run check fixture)"
rc=$?
check "check exits 1" "$rc" "1"
check "reports PENDING with the override" "$(echo "$out" | grep -c 'PENDING fixture: the rmn change needs ALLOW_RMN_CHANGE=true')" "1"
check "file unchanged" "$(hash_of "$CFG")" "$before"

echo "gate: rmn change allowed with ALLOW_RMN_CHANGE=true"
out="$(ALLOW_RMN_CHANGE=true run sync fixture)"
rc=$?
check "sync exits 0" "$rc" "0"
check "reports OVERRIDE" "$(echo "$out" | grep -c 'OVERRIDE fixture: rmn change accepted')" "1"
check "rmn taken from source" "$(jq -r .rmn "$CFG")" "$SOURCE_RMN"
check "ungated field synced too" "$(jq -r .explorerAddressPath "$CFG")" "https://fixture.example/address"

echo "gate: rmn change with no verifier on the current rmn (config moved mid-rotation) - refused"
edit ".rmn = \"$LOCAL_RMN\""
record_rmn "0xCCCC000000000000000000000000000000000001"
before="$(hash_of "$CFG")"
out="$(run sync fixture)"
rc=$?
check "sync exits 1" "$rc" "1"
check "reports REFUSED for rmn" "$(echo "$out" | grep -c 'REFUSED fixture: rmn change')" "1"
check "names the recorded verifier and its rmn" "$(echo "$out" | grep -c '0x00010001 (rmn 0xCCCC000000000000000000000000000000000001)')" "1"
check "file unchanged" "$(hash_of "$CFG")" "$before"

echo "gate: rmn change with no deployment record - refused"
rm -f "$DEP"
out="$(run sync fixture)"
rc=$?
check "sync exits 1" "$rc" "1"
check "says no verifier is recorded" "$(echo "$out" | grep -c 'REFUSED fixture: rmn change.*no verifier')" "1"
check "file unchanged" "$(hash_of "$CFG")" "$before"
out="$(ALLOW_RMN_CHANGE=true run sync fixture)"
rc=$?
check "allowed with ALLOW_RMN_CHANGE=true" "$rc" "0"
check "rmn taken from source" "$(jq -r .rmn "$CFG")" "$SOURCE_RMN"
record_rmn "$SOURCE_RMN"

echo "gate: unchanged rmn with a recorded verifier on it - passes"
before="$(hash_of "$CFG")"
out="$(run sync fixture)"
rc=$?
check "sync exits 0" "$rc" "0"
check "reports MATCH" "$(echo "$out" | grep -c ' MATCH fixture')" "1"
check "file unchanged" "$(hash_of "$CFG")" "$before"
edit '.explorerAddressPath = "https://old-explorer.example/address"'
out="$(run sync fixture)"
rc=$?
check "an ungated change beside it syncs without an override" "$rc" "0"
check "no gate line" "$(echo "$out" | grep -cE 'REFUSED|PENDING|OVERRIDE')" "0"

echo "gate: router change - refused without the override"
edit ".router = \"$LOCAL_ROUTER\""
before="$(hash_of "$CFG")"
out="$(run sync fixture)"
rc=$?
check "sync exits 1" "$rc" "1"
check "reports REFUSED for router" "$(echo "$out" | grep -c 'REFUSED fixture: router change')" "1"
check "says how to override" "$(echo "$out" | grep -c 'ALLOW_ROUTER_CHANGE=true')" "1"
check "file unchanged" "$(hash_of "$CFG")" "$before"
out="$(ALLOW_RMN_CHANGE=true run sync fixture)"
rc=$?
check "the rmn override does not cover router" "$rc" "1"
out="$(run check fixture)"
check "check reports PENDING for router" "$(echo "$out" | grep -c 'PENDING fixture: the router change needs ALLOW_ROUTER_CHANGE=true')" "1"
check "check leaves the file alone" "$(hash_of "$CFG")" "$before"

echo "gate: router change - allowed with ALLOW_ROUTER_CHANGE=true"
out="$(ALLOW_ROUTER_CHANGE=true run sync fixture)"
rc=$?
check "sync exits 0" "$rc" "0"
check "reports OVERRIDE" "$(echo "$out" | grep -c 'OVERRIDE fixture: router change accepted')" "1"
check "router taken from source" "$(jq -r .router "$CFG")" "$SOURCE_ROUTER"
rm -f "$DEP"
check "gate: no temp files left in the config dir" \
    "$(find "$TMP/config/chains" -name '.*' -type f | wc -l | tr -d ' ')" "0"

# ---------------------------------------------------------------- API transport (CCIP_API_BASE)
# The REAL ccip-config-source.sh and the orchestrator's base handling, against a fake `curl`
# first on PATH that records its argv and fails like an unreachable host. Nothing reaches the
# network, and the assertions see exactly what would have been sent.
FAKEBIN="$TMP/fakebin"
CURL_LOG="$TMP/curl.argv"
mkdir -p "$FAKEBIN"
cat > "$FAKEBIN/curl" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$CURL_LOG"
exit 7
SH
chmod +x "$FAKEBIN/curl"
export CURL_LOG
SRC="$REPO/script/config/ccip-config-source.sh"
src() { PATH="$FAKEBIN:$PATH" bash "$SRC" "$@" 2>&1; }
curl_called() { [ -f "$CURL_LOG" ] && echo yes || echo no; }
curl_has() { grep -cxF -- "$1" "$CURL_LOG" 2> /dev/null || true; }

echo "api: an http:// base is refused before any request"
rm -f "$CURL_LOG"
out="$(CCIP_API_BASE=http://api.ccip.chain.link/v2 src 1111)"
rc=$?
check "source exits 3" "$rc" "3"
check "names BAD_API_BASE" "$(echo "$out" | grep -c BAD_API_BASE)" "1"
check "curl never called" "$(curl_called)" "no"

echo "api: a base hiding another host in userinfo is refused"
rm -f "$CURL_LOG"
out="$(CCIP_API_BASE=https://api.ccip.chain.link@evil.example/v2 src 1111)"
rc=$?
check "source exits 3" "$rc" "3"
check "curl never called" "$(curl_called)" "no"

echo "api: a refused base never echoes its value"
for bad in "https://user:s3cr3t-L10@mirror.example/v2" "https://mirror.example/v2?key=s3cr3t-L10" "http://mirror.example/v2#s3cr3t-L10"; do
    rm -f "$CURL_LOG"
    out="$(CCIP_API_BASE="$bad" src 1111)"
    rc=$?
    check "'${bad%%s3cr3t*}…': source exits 3" "$rc" "3"
    check "'${bad%%s3cr3t*}…': names BAD_API_BASE" "$(echo "$out" | grep -c BAD_API_BASE)" "1"
    check "'${bad%%s3cr3t*}…': secret not in output" "$(echo "$out" | grep -c s3cr3t-L10)" "0"
    check "'${bad%%s3cr3t*}…': curl never called" "$(curl_called)" "no"
done

echo "api: the default base is quiet and the request is pinned to https"
rm -f "$CURL_LOG"
out="$(src 1111)"
rc=$?
check "unreachable fake exits 5" "$rc" "5"
check "no WARN" "$(echo "$out" | grep -c WARN)" "0"
check "requests the default URL" "$(curl_has https://api.ccip.chain.link/v2/chains/1111)" "1"
check "--proto =https" "$(grep -A1 -xF -- --proto "$CURL_LOG" | tail -1)" "=https"
check "--proto-redir =https" "$(grep -A1 -xF -- --proto-redir "$CURL_LOG" | tail -1)" "=https"
check "--tlsv1.2" "$(curl_has --tlsv1.2)" "1"

echo "api: a non-default https base is refused without --allow-custom-api-base"
rm -f "$CURL_LOG"
out="$(CCIP_API_BASE=https://mirror.example:8443/v2/ src 1111)"
rc=$?
check "source exits 3" "$rc" "3"
check "names CUSTOM_API_BASE_REFUSED" "$(echo "$out" | grep -c CUSTOM_API_BASE_REFUSED)" "1"
check "names the flag" "$(echo "$out" | grep -c -- --allow-custom-api-base)" "1"
check "curl never called" "$(curl_called)" "no"

echo "api: with --allow-custom-api-base a non-default https base WARNs and names the host"
rm -f "$CURL_LOG"
out="$(CCIP_API_BASE=https://mirror.example:8443/v2/ src 1111 --allow-custom-api-base)"
rc=$?
check "still runs (fake exits 5)" "$rc" "5"
check "WARN names the host" "$(echo "$out" | grep -c 'WARN: CUSTOM CCIP API BASE https://mirror.example:8443 ')" "1"
check "trailing slash stripped" "$(curl_has https://mirror.example:8443/v2/chains/1111)" "1"

echo "api: a selector that is not 1-20 digits is refused before any request"
for bad in "1111/../admin" "1111?x=1" "" "123456789012345678901"; do
    rm -f "$CURL_LOG"
    out="$(src "$bad")"
    rc=$?
    check "selector '$bad' refused (non-zero exit)" "$([ "$rc" -ne 0 ] && echo yes || echo no)" "yes"
    check "selector '$bad': curl never called" "$(curl_called)" "no"
done

echo "api: a 200 body for a different selector is refused"
BODYBIN="$TMP/bodybin"
mkdir -p "$BODYBIN"
cat > "$BODYBIN/curl" <<'SH'
#!/usr/bin/env bash
while [ $# -gt 0 ]; do
    [ "$1" = "-o" ] && out="$2"
    shift
done
cp "$BODY_FILE" "$out"
printf '200'
SH
chmod +x "$BODYBIN/curl"
body_for() {
    jq -n --arg sel "$1" '{
        chain: {name: "one", chainId: "1", chainSelector: $sel, chainFamily: "EVM"},
        chainConfig: {
            router: [{address: "0x0000000000000000000000000000000000000001", isActive: true}],
            rmn: [{address: "0x0000000000000000000000000000000000000002", isActive: true}]
        }
    }' > "$TMP/body.json"
}
body_for 1111
out="$(BODY_FILE="$TMP/body.json" PATH="$BODYBIN:$PATH" bash "$SRC" 1111 2>&1)"
rc=$?
check "matching selector: exits 0" "$rc" "0"
body_for 2222
out="$(BODY_FILE="$TMP/body.json" PATH="$BODYBIN:$PATH" bash "$SRC" 1111 2>&1)"
rc=$?
check "mismatched selector: exits 6" "$rc" "6"
check "mismatched selector: names BAD_BODY" "$(echo "$out" | grep -c 'BAD_BODY.*2222')" "1"

echo "api: the orchestrator refuses an http:// base and writes nothing"
before="$(hash_of "$CFG")"
out="$(CCIP_API_BASE=http://api.ccip.chain.link/v2 run check fixture)"
rc=$?
check "check exits 2 (no verdict)" "$rc" "2"
check "names BAD_API_BASE" "$(echo "$out" | grep -c BAD_API_BASE)" "1"
out="$(CCIP_API_BASE=http://api.ccip.chain.link/v2 run sync fixture)"
rc=$?
check "sync exits 2" "$rc" "2"
check "file unchanged" "$(hash_of "$CFG")" "$before"

echo "api: the orchestrator refuses a non-default base without --allow-custom-api-base"
before="$(hash_of "$CFG")"
out="$(CCIP_API_BASE=https://mirror.example/v2 run check fixture)"
rc=$?
check "check exits 2 (no verdict)" "$rc" "2"
check "names CUSTOM_API_BASE_REFUSED" "$(echo "$out" | grep -c CUSTOM_API_BASE_REFUSED)" "1"
out="$(CCIP_API_BASE=https://mirror.example/v2 run sync fixture)"
rc=$?
check "sync exits 2" "$rc" "2"
check "file unchanged" "$(hash_of "$CFG")" "$before"

echo "api: check/sync always print the host of the base they use"
out="$(run check fixture)"
check "default base printed" "$(echo "$out" | grep -cxF 'CCIP API: https://api.ccip.chain.link')" "1"
check "default base not warned about" "$(echo "$out" | grep -c 'CUSTOM CCIP API BASE')" "0"
out="$(CCIP_API_BASE=https://mirror.example/v2 run check fixture --allow-custom-api-base)"
rc=$?
check "allowed override: check runs (exit 0)" "$rc" "0"
check "override printed" "$(echo "$out" | grep -cxF 'CCIP API: https://mirror.example')" "1"
check "override warned about" "$(echo "$out" | grep -c 'WARN: CUSTOM CCIP API BASE https://mirror.example ')" "1"
out="$(CCIP_API_BASE=https://mirror.example/v2 run --allow-custom-api-base check fixture)"
rc=$?
check "the flag is accepted before the subcommand too" "$rc" "0"

echo "api: the source rejects an unknown second argument"
rm -f "$CURL_LOG"
out="$(src 1111 --allow-anything)"
rc=$?
check "source exits 3" "$rc" "3"
check "curl never called" "$(curl_called)" "no"

echo "api: discover goes through the same guard and pinned transport"
rm -f "$CURL_LOG"
out="$(CCIP_API_BASE=http://api.ccip.chain.link/v2 PATH="$FAKEBIN:$PATH" bash "$SYNC" discover 2>&1)"
rc=$?
check "http base: exits 2" "$rc" "2"
check "http base: curl never called" "$(curl_called)" "no"
out="$(CCIP_API_BASE=https://mirror.example/v2 PATH="$FAKEBIN:$PATH" bash "$SYNC" discover 2>&1)"
rc=$?
check "custom base without the flag: exits 2" "$rc" "2"
check "custom base without the flag: curl never called" "$(curl_called)" "no"
out="$(PATH="$FAKEBIN:$PATH" bash "$SYNC" discover --env 'testnet&x=1' 2>&1)"
rc=$?
check "bad --env refused" "$rc" "1"
check "bad --env: curl never called" "$(curl_called)" "no"
out="$(PATH="$FAKEBIN:$PATH" bash "$SYNC" discover 2>&1)"
check "no --env: requests the mainnet catalog" "$(curl_has 'https://api.ccip.chain.link/v2/chains?environment=mainnet')" "1"
check "no --env: prints the environment" "$(echo "$out" | grep -c '^Environment: mainnet')" "1"
out="$(PATH="$FAKEBIN:$PATH" bash "$SYNC" discover --env testnet 2>&1)"
check "--env testnet: requests the testnet catalog" "$(curl_has 'https://api.ccip.chain.link/v2/chains?environment=testnet')" "1"
check "--env testnet: prints the environment" "$(echo "$out" | grep -c '^Environment: testnet')" "1"
check "--proto =https" "$(grep -A1 -xF -- --proto "$CURL_LOG" | tail -1)" "=https"
check "--proto-redir =https" "$(grep -A1 -xF -- --proto-redir "$CURL_LOG" | tail -1)" "=https"

echo "api: a key in the path of a well-formed base is never echoed"
SECRET_BASE="https://mirror.example:8443/v3/s3cr3t-L10"
# A fake `curl` that answers with the HTTP status in FAKE_HTTP_CODE and a body that is not JSON.
STATUS_BIN="$TMP/statusbin"
mkdir -p "$STATUS_BIN"
cat > "$STATUS_BIN/curl" <<'SH'
#!/usr/bin/env bash
while [ $# -gt 0 ]; do
    [ "$1" = "-o" ] && printf 'not json' > "$2"
    shift
done
printf '%s' "$FAKE_HTTP_CODE"
SH
chmod +x "$STATUS_BIN/curl"
# hides_path <label> <output>: the output names the host of SECRET_BASE and nothing of its path.
hides_path() {
    check "$1: names the host" "$(echo "$2" | grep -q 'https://mirror\.example:8443' && echo yes || echo no)" "yes"
    check "$1: path not in output" "$(echo "$2" | grep -c -e 'mirror\.example:8443/' -e 's3cr3t-L10')" "0"
}
rm -f "$CURL_LOG"
out="$(CCIP_API_BASE="$SECRET_BASE" src 1111)"
rc=$?
check "source, refused: exits 3" "$rc" "3"
check "source, refused: names CUSTOM_API_BASE_REFUSED" "$(echo "$out" | grep -c CUSTOM_API_BASE_REFUSED)" "1"
check "source, refused: curl never called" "$(curl_called)" "no"
hides_path "source, refused" "$out"
rm -f "$CURL_LOG"
out="$(CCIP_API_BASE="$SECRET_BASE" src 1111 --allow-custom-api-base)"
rc=$?
check "source, unreachable: exits 5" "$rc" "5"
check "source, unreachable: WARNs" "$(echo "$out" | grep -c 'WARN: CUSTOM CCIP API BASE')" "1"
check "source, unreachable: names API_UNREACHABLE" "$(echo "$out" | grep -c API_UNREACHABLE)" "1"
check "source, unreachable: the request keeps the path" "$(curl_has "$SECRET_BASE/chains/1111")" "1"
hides_path "source, unreachable" "$out"
out="$(CCIP_API_BASE="$SECRET_BASE" FAKE_HTTP_CODE=500 PATH="$STATUS_BIN:$PATH" bash "$SRC" 1111 --allow-custom-api-base 2>&1)"
rc=$?
check "source, HTTP 500: exits 5" "$rc" "5"
check "source, HTTP 500: names it" "$(echo "$out" | grep -c 'API_UNREACHABLE: HTTP 500')" "1"
hides_path "source, HTTP 500" "$out"
out="$(CCIP_API_BASE="$SECRET_BASE" FAKE_HTTP_CODE=200 PATH="$STATUS_BIN:$PATH" bash "$SRC" 1111 --allow-custom-api-base 2>&1)"
rc=$?
check "source, body not JSON: exits 6" "$rc" "6"
check "source, body not JSON: names BAD_BODY" "$(echo "$out" | grep -c BAD_BODY)" "1"
hides_path "source, body not JSON" "$out"
out="$(CCIP_API_BASE="$SECRET_BASE" run check fixture --allow-custom-api-base)"
check "check: prints the host" "$(echo "$out" | grep -cxF 'CCIP API: https://mirror.example:8443')" "1"
hides_path "check" "$out"
out="$(CCIP_API_BASE="$SECRET_BASE" PATH="$FAKEBIN:$PATH" bash "$SYNC" discover --allow-custom-api-base 2>&1)"
rc=$?
check "discover, unreachable: exits 1" "$rc" "1"
check "discover, unreachable: names API_UNREACHABLE" "$(echo "$out" | grep -c API_UNREACHABLE)" "1"
hides_path "discover, unreachable" "$out"
out="$(CCIP_API_BASE="$SECRET_BASE" FAKE_HTTP_CODE=500 PATH="$STATUS_BIN:$PATH" bash "$SYNC" discover --allow-custom-api-base 2>&1)"
rc=$?
check "discover, HTTP 500: exits 1" "$rc" "1"
check "discover, HTTP 500: names it" "$(echo "$out" | grep -c 'API_UNREACHABLE: HTTP 500')" "1"
hides_path "discover, HTTP 500" "$out"

# ---------------------------------------------------------------- source: 200 body checks
# The REAL ccip-config-source.sh against a fake `curl` that serves $BODY_FILE with HTTP
# $HTTP_CODE (200 when unset).
BODYBIN="$TMP/bodybin"
mkdir -p "$BODYBIN"
cat > "$BODYBIN/curl" <<'SH'
#!/usr/bin/env bash
while [ $# -gt 0 ]; do
    [ "$1" = "-o" ] && out="$2"
    shift
done
cp "$BODY_FILE" "$out"
printf '%s' "${HTTP_CODE:-200}"
SH
chmod +x "$BODYBIN/curl"
GOOD_BODY='{
    "chain": {"name": "one", "chainId": "11155111", "chainSelector": "1111", "chainFamily": "EVM"},
    "chainConfig": {
        "router": [{"address": "0x0000000000000000000000000000000000000001", "isActive": true}],
        "rmn": [{"address": "0x0000000000000000000000000000000000000002", "isActive": true}],
        "feeTokens": [{"tokenAddress": "0x0000000000000000000000000000000000000003"}]
    },
    "chainMetadata": {"explorer": {"addressPath": "https://sepolia.etherscan.io/address/"}}
}'
# body_src <jq edit of the good body>: runs the source on the edited body; sets out and rc.
body_src() {
    jq "$1" <<< "$GOOD_BODY" > "$TMP/body.json"
    out="$(BODY_FILE="$TMP/body.json" PATH="$BODYBIN:$PATH" bash "$SRC" 1111 2>&1)"
    rc=$?
}

echo "source: a well-formed body passes"
body_src '.'
check "exits 0" "$rc" "0"
check "chainId passed through" "$(echo "$out" | jq -r .chainId)" "11155111"
check "explorer trailing slash trimmed" "$(echo "$out" | jq -r .explorerAddressPath)" "https://sepolia.etherscan.io/address"
body_src '.chain.chainId = 11155111'
check "a numeric chainId passes" "$rc" "0"

echo "source: a 404 whose body is not a JSON object is still NOT_FOUND"
for body in '<html>gone</html>' '"gone"' '[1]'; do
    printf '%s' "$body" > "$TMP/body.json"
    out="$(HTTP_CODE=404 BODY_FILE="$TMP/body.json" PATH="$BODYBIN:$PATH" bash "$SRC" 1111 2>&1)"
    rc=$?
    check "[$body] exits 4" "$rc" "4"
    check "[$body] names NOT_FOUND" "$(echo "$out" | grep -c 'NOT_FOUND: no chain for selector 1111')" "1"
done

echo "source: a zero router, rmn or fee token is BAD_BODY"
for edit_expr in \
    '.chainConfig.router[0].address = "0x0000000000000000000000000000000000000000"' \
    '.chainConfig.rmn[0].address = "0x0000000000000000000000000000000000000000"' \
    '.chainConfig.feeTokens += [{"tokenAddress": "0x0000000000000000000000000000000000000000"}]'; do
    body_src "$edit_expr"
    check "[$edit_expr] exits 6" "$rc" "6"
    check "[$edit_expr] names the zero address" "$(echo "$out" | grep -c 'is the zero address')" "1"
done

echo "source: a missing, zero or non-decimal chainId is BAD_BODY"
for edit_expr in 'del(.chain.chainId)' '.chain.chainId = "0"' '.chain.chainId = "abc"' '.chain.chainId = {}'; do
    body_src "$edit_expr"
    check "[$edit_expr] exits 6" "$rc" "6"
    check "[$edit_expr] names chainId" "$(echo "$out" | grep -c 'chainId is not a non-zero decimal')" "1"
done

echo "source: a wrongly shaped body is BAD_BODY, not API_UNREACHABLE"
for edit_expr in '.chain = "maintenance"' '.chain.chainFamily = 5' '.chainConfig = []' '[]'; do
    body_src "$edit_expr"
    check "[$edit_expr] exits 6" "$rc" "6"
    check "[$edit_expr] names BAD_BODY" "$(echo "$out" | grep -c 'BAD_BODY')" "1"
done

echo "source: an explorer prefix that is not https://host[:port][/path] is BAD_BODY"
for url in 'https://x.io/address)<img src=x onerror=alert(1)>' 'http://sepolia.etherscan.io/address' \
    'https://x.io/a`b' 'https://x.io/a"b' 'https://x.io/a?b=1'; do
    body_src ".chainMetadata.explorer.addressPath = \"$(printf '%s' "$url" | sed 's/"/\\"/g')\""
    check "[$url] exits 6" "$rc" "6"
done
body_src '.chainMetadata.explorer.addressPath = "https://explorer.example:8443/testnet/address"'
check "a port and a multi-segment path pass" "$rc" "0"

# ---------------------------------------------------------------- discover listing
# A fake `curl` that serves a two-chain catalog: 1111 is configured as `fixture`, 2222 is not.
CATALOG_BIN="$TMP/catalogbin"
mkdir -p "$CATALOG_BIN"
cat > "$CATALOG_BIN/curl" <<'SH'
#!/usr/bin/env bash
while [ $# -gt 0 ]; do
    [ "$1" = "-o" ] && out="$2"
    shift
done
printf '%s' '[{"name":"one","chainFamily":"evm","chainSelector":"1111","chainId":"1"},{"name":"two","chainFamily":"evm","chainSelector":"2222","chainId":"2"}]' > "$out"
printf '200'
SH
chmod +x "$CATALOG_BIN/curl"

echo "discover: lists every API chain with its local status"
out="$(PATH="$CATALOG_BIN:$PATH" bash "$SYNC" discover 2>&1)"
check "configured chain marked" "$(echo "$out" | grep -c 'one .*configured(fixture)')" "1"
check "unconfigured chain listed as available" "$(echo "$out" | grep -c 'two .*available')" "1"

echo "discover: with no chain configs, every API chain is still listed"
ASIDE="$TMP/chains-aside"
mkdir -p "$ASIDE"
find "$TMP/config/chains" -name '*.json' ! -name '_template.json' -exec mv {} "$ASIDE/" \;
out="$(PATH="$CATALOG_BIN:$PATH" bash "$SYNC" discover 2>&1)"
mv "$ASIDE"/*.json "$TMP/config/chains/"
check "both chains listed as available" "$(echo "$out" | grep -c ' available$')" "2"

# ---------------------------------------------------------------- deployments report
# The REAL deployments-report.sh in its own temp tree, on one fixture record and chain file.
REP="$TMP/report"
mkdir -p "$REP/script/governance" "$REP/script/config" "$REP/config/chains" "$REP/config/deployments"
cp "$REPO"/script/governance/deployments-report.sh "$REP/script/governance/"
cp "$REPO"/script/config/core-fields.jq "$REP/script/config/"
REP_CHAIN='{"alias": "one", "chainId": 11155111, "chainSelector": "1111",
    "router": "0x0000000000000000000000000000000000000001",
    "rmn": "0x0000000000000000000000000000000000000002",
    "feeTokens": [], "explorerAddressPath": "https://sepolia.etherscan.io/address"}'
REP_RECORD='{"alias": "one",
    "factory": {"address": "0x00000000000000000000000000000000000000f1"},
    "resolver": {"address": "0x00000000000000000000000000000000000000e1",
        "salt": "0x0000000000000000000000000000000000000000000000000000000000000001"},
    "verifiers": [{"versionTag": "0x00010001", "address": "0x00000000000000000000000000000000000000a1",
        "args": {"rmn": "0x0000000000000000000000000000000000000002", "storageLocations": ["x`<script>|y"]}}],
    "priceAdapters": []}'
# report <jq edit of the chain file> <jq edit of the record>: runs the report; sets out and rc.
report() {
    jq "$1" <<< "$REP_CHAIN" > "$REP/config/chains/one.json"
    jq "$2" <<< "$REP_RECORD" > "$REP/config/deployments/one.json"
    out="$(bash "$REP/script/governance/deployments-report.sh" 2>&1)"
    rc=$?
}

echo "report: a well-formed record is written"
report '.' '.'
check "exits 0" "$rc" "0"
check "a storageLocation with a backtick sits in a longer fence" \
    "$(grep -cF -- '- `one` `0x00010001`: ``x`<script>|y``' "$REP/docs/src/deployments.md")" "1"

echo "report: a malformed chain file or record exits 2 MALFORMED"
report '.explorerAddressPath = "http://sepolia.etherscan.io/address"' '.'
check "http:// explorerAddressPath exits 2" "$rc" "2"
check "http:// explorerAddressPath names the chain file" "$(echo "$out" | grep -c 'MALFORMED: config/chains/one.json')" "1"
report '.' '.verifiers[0].versionTag = "0x1"'
check "bad versionTag exits 2" "$rc" "2"
check "bad versionTag names the record" "$(echo "$out" | grep -c 'MALFORMED: config/deployments/one.json')" "1"

echo
printf '[selftest] %s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
