#!/usr/bin/env bash
# =============================================================================
#  verify-selftest.sh — offline tests for how verify.sh reads the deployment record.
#
#  verify.sh is copied into a temp tree and run with --dry-run against fixture records,
#  with a `forge` stub first on PATH that fails if it is ever invoked. Needs only bash
#  and jq; no network. Never touches the real config/ tree.
#
#  Usage: script/deploy/verify-selftest.sh
#  Exit:  0 all passed | 1 a test failed | 2 MISSING_TOOL
# =============================================================================
set -uo pipefail

for tool in jq bash; do
    command -v "$tool" > /dev/null 2>&1 || {
        echo "[verify-selftest] MISSING_TOOL: '$tool' not found on PATH" >&2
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
check() {
    if [ "$2" = "$3" ]; then
        ok "$1"
    else
        bad "$1" "$2" "$3"
    fi
}

# ---------------------------------------------------------------- isolated tree
TMP="$(mktemp -d)" || exit 2
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/script/deploy" "$TMP/config/chains" "$TMP/config/deployments" "$TMP/bin"
cp "$REPO/script/deploy/verify.sh" "$TMP/script/deploy/"
cp "$REPO/config/deployments/_template.json" "$TMP/config/deployments/template.json"
for alias in fixture template; do
    echo '{"chainId": 11155111}' > "$TMP/config/chains/$alias.json"
done
printf '#!/usr/bin/env bash\necho "forge stub invoked: $*" >&2\nexit 99\n' > "$TMP/bin/forge"
chmod +x "$TMP/bin/forge"
export PATH="$TMP/bin:$PATH"

VERIFY="$TMP/script/deploy/verify.sh"
REC="$TMP/config/deployments/fixture.json"
ZERO="0x0000000000000000000000000000000000000000"
TOKEN="0x2222222222222222222222222222222222222222"

# A record in the shape ConfigLib.writeDeployment emits: one BpsFeeCommitteeVerifier and
# two price adapters for the same token.
GOOD="$(jq -n --arg z "$ZERO" --arg token "$TOKEN" '
  def adapter($addr; $enc): {
    contract: "WstETHUSDL2PriceAdapter", address: $addr,
    args: { token: $token, rateFeed: "0x5555555555555555555555555555555555555555",
            usdFeed: "0x6666666666666666666666666666666666666666", rateMaxStaleness: 86400,
            usdMaxStaleness: 3600, sequencerUptimeFeed: $z, gracePeriod: 3600 },
    encodedArgs: $enc };
  {
    alias: "fixture",
    factory: { address: "0x5615dEB798BB3E4dFa0139dFa1b3D433Cc23b72f", args: { allowList: [] },
               deployer: $z,
               encodedArgs: ("0x" + ("0" * 62) + "20" + ("0" * 64)) },
    resolver: { address: "0x489D7D1e91e9e1e87aA8Fc642ED8071eDBb9F630", args: {}, encodedArgs: "0x",
                salt: ("0x" + ("0" * 64)) },
    verifiers: [ {
      address: "0x5991A2dF15A8F6A256D3Ec51E99254Cd3fb576A9",
      args: { allowlistAdmin: $z, feeAggregator: $z,
              rmn: "0x000000000000000000000000000000000000dEaD", storageLocations: [] },
      contract: "BpsFeeCommitteeVerifier", encodedArgs: "0x01", versionTag: "0x00010001" } ],
    priceAdapters: [ adapter("0x3333333333333333333333333333333333333333"; "0x02"),
                     adapter("0x4444444444444444444444444444444444444444"; "0x03") ]
  }')"

OUT=""
RC=0
# record <jq filter>: write GOOD with the filter applied as the fixture record.
record() { jq --arg z "$ZERO" "$1" <<< "$GOOD" > "$REC"; }
run() {
    OUT="$(bash "$VERIFY" "$@" 2>&1)"
    RC=$?
}
commands() { grep -c 'forge verify-contract' <<< "$OUT"; }
has() { grep -cF -- "$1" <<< "$OUT"; }

# ---------------------------------------------------------------- well-formed records
echo "template record"
run template --dry-run
check "exit 0" "$RC" "0"
check "zero factory prints SKIP" "$(has 'SKIP factory: not recorded')" "1"
check "zero resolver prints SKIP" "$(has 'SKIP resolver: not recorded')" "1"
check "no verifiers" "$(has 'SKIP verifiers: none recorded')" "1"
check "no price adapters" "$(has 'SKIP price adapters: none recorded')" "1"
check "verifies nothing" "$(commands)" "0"

echo "deploy-script record"
record '.'
run fixture --dry-run
check "exit 0" "$RC" "0"
check "one command per contract" "$(commands)" "5"
check "verifier against its recorded contract" \
    "$(has 'src/bps/BpsFeeCommitteeVerifier.sol:BpsFeeCommitteeVerifier --chain 11155111 --verifier etherscan --constructor-args 0x01')" "1"
check "both adapters for one token" "$(has 'src/price-adapters/WstETHUSDL2PriceAdapter.sol:WstETHUSDL2PriceAdapter')" "2"
check "second adapter's own args" "$(has '0x4444444444444444444444444444444444444444 src/price-adapters/WstETHUSDL2PriceAdapter.sol:WstETHUSDL2PriceAdapter --chain 11155111 --verifier etherscan --constructor-args 0x03')" "1"
check "forge never invoked" "$(has 'forge stub invoked')" "0"

echo "deploy-script record, --only"
run fixture --dry-run --only "adapter:$TOKEN"
check "adapter:<token> exit 0" "$RC" "0"
check "adapter:<token> verifies both entries" "$(commands)" "2"
run fixture --dry-run --only verifier:0x00010001
check "verifier:<tag> exit 0" "$RC" "0"
check "verifier:<tag> verifies one" "$(commands)" "1"
run fixture --dry-run --only verifier:0x00020001
check "unknown tag exit 1" "$RC" "1"

echo "older or partial records"
for case in 'no priceAdapters key|del(.priceAdapters)' 'priceAdapters null|.priceAdapters = null' \
    'priceAdapters empty|.priceAdapters = []'; do
    record "${case#*|}"
    run fixture --dry-run
    check "${case%%|*}: exit 0" "$RC" "0"
    check "${case%%|*}: none recorded" "$(has 'SKIP price adapters: none recorded')" "1"
done
for case in 'absent|del(.verifiers[0].contract)' 'null|.verifiers[0].contract = null'; do
    record "${case#*|}"
    run fixture --dry-run
    check "verifier contract ${case%%|*}: exit 0" "$RC" "0"
    check "verifier contract ${case%%|*}: verified as CommitteeVerifier" \
        "$(has 'contracts/ccvs/CommitteeVerifier.sol:CommitteeVerifier')" "1"
done

# ---------------------------------------------------------------- malformed records
echo "malformed records: exit 2 before verifying anything"
while IFS='|' read -r name filter; do
    [ -n "$name" ] || continue
    record "$filter"
    run fixture --dry-run
    check "$name: exit 2" "$RC" "2"
    check "$name: MALFORMED" "$(has '[verify] MALFORMED')" "1"
    check "$name: verifies nothing" "$(commands)" "0"
done << 'EOF'
priceAdapters a string|.priceAdapters = "0x3333333333333333333333333333333333333333"
priceAdapters false|.priceAdapters = false
priceAdapters one object|.priceAdapters = .priceAdapters[0]
priceAdapters keyed by name|.priceAdapters = {a: .priceAdapters[0]}
good adapter then a string|.priceAdapters[1] = "oops"
string then good adapter|.priceAdapters[0] = "oops"
adapter without token|del(.priceAdapters[0].args.token)
adapter with args a string|.priceAdapters[0].args = "x"
adapter with empty strings|.priceAdapters[0] |= (.args.token = "" | .address = "" | .encodedArgs = "")
adapter at the zero address|.priceAdapters[1].address = $z
adapter with a short address|.priceAdapters[0].address = "0x3333"
adapter contract null|.priceAdapters[0].contract = null
adapter contract empty|.priceAdapters[0].contract = ""
adapter contract absent|del(.priceAdapters[0].contract)
adapter contract an object|.priceAdapters[1].contract = {}
adapter encodedArgs an array|.priceAdapters[0].encodedArgs = []
verifier entry a string|.verifiers += ["oops"]
verifier with empty tag|.verifiers[0].versionTag = ""
verifier at the zero address|.verifiers[0].address = $z
verifier with a non-hex address|.verifiers[0].address = ("0x" + ("Z" * 40))
verifier contract empty|.verifiers[0].contract = ""
verifier contract an object|.verifiers[0].contract = {}
EOF

echo
echo "[verify-selftest] $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
