#!/usr/bin/env bash
# =============================================================================
#  verify.sh — source-verify the deployed contracts for one chain.
#
#  Constructor arguments come from config/deployments/<alias>.json, recorded by the deploy
#  scripts from the exact values they passed to each constructor. They are NOT derived
#  from config/: `feeAggregator`, `allowlistAdmin` and `storageLocations` are all mutable
#  after a deploy (SetDynamicConfig / UpdateStorageLocations), so config stops describing
#  what was constructed and verification derived from it stops reproducing.
#
#    CREATE2Factory              address[] allowList
#    VersionedVerifierResolver   (none)
#    CommitteeVerifier           (DynamicConfig, string[] storageLocations, address rmn,
#                                 bytes4 versionTag) — one deploy per recorded versionTag
#    BpsFeeCommitteeVerifier     same constructor; each verifier entry's "contract" picks
#                                the source (no "contract" = a plain CommitteeVerifier)
#    WstETHUSD[L2]PriceAdapter   per "contract" in priceAdapters[] — every recorded adapter
#
#  The record stores each contract's args pre-encoded, so nothing here reconstructs them
#  and no constructor signature is duplicated from the Chainlink contracts.
#
#  Verification only reproduces if the compiler settings match what was deployed, so
#  this always uses the default (release) profile. Never verify a `dev` build.
#
#  Usage (default verifies everything recorded; --only selects one target):
#    script/deploy/verify.sh <chainAlias> [--dry-run]
#    script/deploy/verify.sh <chainAlias> --only factory|resolver|batch-precondition|verifiers
#    script/deploy/verify.sh <chainAlias> --only verifier:0x00010001   # one verifier by tag
#    script/deploy/verify.sh <chainAlias> --only adapters               # every price adapter
#    script/deploy/verify.sh <chainAlias> --only adapter:<token>        # one adapter by token
#
#  Env: ETHERSCAN_API_KEY  (or the per-chain key foundry.toml's [etherscan] resolves)
#       VERIFY_PROVIDER   forge --verifier value; defaults to etherscan. Forge itself
#                         defaults to sourcify, which needs no key but can only ever
#                         partial-match here: bytecode_hash = "none" strips the metadata
#                         hash a full match needs.
#       VERIFY_URL        forge --verifier-url value, for custom/Blockscout-style
#                         explorers. For the default etherscan provider the v2 endpoint
#                         is pinned automatically (also keeps forge single-provider).
#
#  Exit: 0 OK | 1 a verification failed | 2 MISSING_TOOL / bad input
# =============================================================================
set -uo pipefail

for tool in jq forge; do
    command -v "$tool" > /dev/null 2>&1 || {
        echo "[verify] MISSING_TOOL: '$tool' not found on PATH" >&2
        exit 2
    }
done

cd "$(dirname "$0")/../.." || exit 2

USAGE="usage: verify.sh <chainAlias> [--dry-run] [--only factory|resolver|batch-precondition|verifiers|verifier:<tag>|adapters|adapter:<token>]"

# Every bad-input path exits 2 (the documented code), so none of them may be left to
# `set -u` — bash reports those itself and exits 1.
if [ $# -eq 0 ]; then
    echo "[verify] $USAGE" >&2
    exit 2
fi
ALIAS="$1"
shift
DRY_RUN=0
ONLY=""
while [ $# -gt 0 ]; do
    case "$1" in
        --dry-run) DRY_RUN=1; shift ;;
        --only)
            # An empty target is rejected rather than ignored: it matches the "" arm
            # below, so `--only ''` would verify everything — the opposite of --only.
            ONLY="${2:-}"
            if [ -z "$ONLY" ]; then
                echo "[verify] --only needs a target: factory|resolver|batch-precondition|verifiers|verifier:<4-byte tag>|adapters|adapter:<token>" >&2
                exit 2
            fi
            shift 2
            ;;
        *) echo "[verify] unknown arg: $1" >&2; exit 2 ;;
    esac
done

ONLY_TAG=""
ONLY_TOKEN=""
case "$ONLY" in
    "" | factory | resolver | batch-precondition | verifiers | adapters) : ;;
    verifier:0x????????) ONLY_TAG="${ONLY#verifier:}" ;;
    # Lowercased: the record holds checksummed addresses, the caller may not.
    adapter:0x????????????????????????????????????????) ONLY_TOKEN="$(printf '%s' "${ONLY#adapter:}" | tr '[:upper:]' '[:lower:]')" ;;
    *)
        echo "[verify] unknown --only target: $ONLY" >&2
        echo "         expected factory|resolver|batch-precondition|verifiers|verifier:<4-byte tag>|adapters|adapter:<token address>" >&2
        exit 2
        ;;
esac

CHAIN_FILE="config/chains/$ALIAS.json"
DEPLOY_FILE="config/deployments/$ALIAS.json"

for f in "$CHAIN_FILE" "$DEPLOY_FILE"; do
    [ -f "$f" ] || { echo "[verify] missing $f" >&2; exit 2; }
done

# Indexing a non-object errors in jq and yields empty output, so every contract would
# report as "not recorded" — a real deployment silently reported as absent. Check the
# shape once, up front, rather than per lookup.
if ! jq -e 'def text: type == "string" and length > 0;
        def addr: type == "string" and test("^0x[0-9a-fA-F]{40}$") and (test("^0x0{40}$") | not);
        (.factory | type == "object") and (.resolver | type == "object")
        and (.verifiers | type == "array")
        and all(.verifiers[]; type == "object" and (.versionTag | text) and (.address | addr)
            and (.contract | . == null or text))
        and (.priceAdapters | type == "null" or type == "array")
        and all((.priceAdapters // [])[]; type == "object" and (.args.token | text) and (.address | addr)
            and (.contract | text))' \
    "$DEPLOY_FILE" > /dev/null 2>&1; then
    echo "[verify] MALFORMED: $DEPLOY_FILE" >&2
    echo "         .factory and .resolver must be objects holding an address, .verifiers an array" >&2
    echo "         and .priceAdapters absent, null or an array. Every entry must be an object whose" >&2
    echo "         address is a non-zero 20-byte hex address; a verifier needs a non-empty versionTag" >&2
    echo "         and a contract that is absent, null or non-empty; an adapter needs a non-empty" >&2
    echo "         args.token and contract. See config/deployments/_template.json." >&2
    exit 2
fi

# One tab-separated row per entry: verifiers (versionTag, address, contract, encodedArgs)
# and price adapters (token, address, contract, encodedArgs).
if ! VERIFIER_ROWS="$(jq -r '.verifiers[] | [.versionTag, .address, (.contract // "CommitteeVerifier"), (.encodedArgs // "MISSING")] | @tsv' "$DEPLOY_FILE")" \
    || ! ADAPTER_ROWS="$(jq -r '(.priceAdapters // [])[] | [.args.token, .address, .contract, (.encodedArgs // "MISSING")] | @tsv' "$DEPLOY_FILE")"; then
    echo "[verify] MALFORMED: $DEPLOY_FILE" >&2
    echo "         a .verifiers or .priceAdapters entry holds an encodedArgs that is an object or" >&2
    echo "         an array; see config/deployments/_template.json." >&2
    exit 2
fi

CHAIN_ID="$(jq -r '.chainId' "$CHAIN_FILE")"
VERIFY_PROVIDER="${VERIFY_PROVIDER:-etherscan}"
# An explicit --verifier-url keeps forge single-provider: without one it also submits an
# auxiliary, unawaited Sourcify run. So pin the Etherscan v2 endpoint for the default
# provider; VERIFY_URL overrides.
VERIFY_URL="${VERIFY_URL:-}"
if [ -z "$VERIFY_URL" ] && [ "$VERIFY_PROVIDER" = "etherscan" ]; then
    VERIFY_URL="https://api.etherscan.io/v2/api?chainid=$CHAIN_ID"
fi
ZERO="0x0000000000000000000000000000000000000000"

FACTORY_SRC="node_modules/@chainlink/contracts-ccip/contracts/CREATE2Factory.sol:CREATE2Factory"
RESOLVER_SRC="node_modules/@chainlink/contracts-ccip/contracts/ccvs/VersionedVerifierResolver.sol:VersionedVerifierResolver"
BATCH_PRECONDITION_SRC="src/safe/BatchPrecondition.sol:BatchPrecondition"
# A verifier entry's recorded "contract" -> the source forge verifies it against.
verifier_src() {
    case "$1" in
        CommitteeVerifier) echo "node_modules/@chainlink/contracts-ccip/contracts/ccvs/CommitteeVerifier.sol:CommitteeVerifier" ;;
        BpsFeeCommitteeVerifier) echo "src/bps/BpsFeeCommitteeVerifier.sol:BpsFeeCommitteeVerifier" ;;
        *) return 1 ;;
    esac
}

# A price adapter entry's recorded "contract" -> its source.
adapter_src() {
    case "$1" in
        WstETHUSDPriceAdapter) echo "src/price-adapters/WstETHUSDPriceAdapter.sol:WstETHUSDPriceAdapter" ;;
        WstETHUSDL2PriceAdapter) echo "src/price-adapters/WstETHUSDL2PriceAdapter.sol:WstETHUSDL2PriceAdapter" ;;
        *) return 1 ;;
    esac
}

# verify_one <label> <contract> <address> <encodedArgs|"-"|"MISSING">
#   Address and encoded args both come from the record, so the two can never disagree.
#   "-" means the contract takes no constructor args; anything empty otherwise is a
#   malformed record — deploys always write encodedArgs, and guessing arguments from
#   mutable config would fail as an opaque bytecode mismatch.
verify_one() {
    local label="$1" contract="$2" addr="$3" encoded="$4"

    if [ -z "$addr" ] || [ "$addr" = "$ZERO" ] || [ "$addr" = "null" ]; then
        echo "  SKIP $label: not recorded in $DEPLOY_FILE"
        return 0
    fi

    local -a args=()
    if [ "$encoded" != "-" ]; then
        if [ "$encoded" = "MISSING" ] || [ -z "$encoded" ] || [ "$encoded" = "0x" ] || [ "$encoded" = "null" ]; then
            echo "  FAIL $label $addr: no encodedArgs in the record — malformed or hand-edited;" >&2
            echo "       redeploy so the deploy script records the constructor arguments." >&2
            return 1
        fi
        args=(--constructor-args "$encoded")
    fi
    [ -n "$VERIFY_URL" ] && args+=(--verifier-url "$VERIFY_URL")

    echo "  $label $addr"
    if [ "$DRY_RUN" = "1" ]; then
        printf '    FOUNDRY_PROFILE=default forge verify-contract %s %s --chain %s --verifier %s' \
            "$addr" "$contract" "$CHAIN_ID" "$VERIFY_PROVIDER"
        printf ' %q' "${args[@]+"${args[@]}"}"
        printf ' --watch\n'
        return 0
    fi
    # The deploy recipes pin FOUNDRY_PROFILE=default, so verification compiles with the
    # same settings whatever profile the caller exported.
    FOUNDRY_PROFILE=default forge verify-contract "$addr" "$contract" --chain "$CHAIN_ID" \
        --verifier "$VERIFY_PROVIDER" "${args[@]+"${args[@]}"}" --watch || return 1
}

echo "[verify] chain: $ALIAS (chainId $CHAIN_ID)"
echo "[verify] record: $DEPLOY_FILE"
rc=0

if [ -z "$ONLY" ] || [ "$ONLY" = "verifiers" ] || [ -n "$ONLY_TAG" ]; then
    found=""
    while IFS=$'\t' read -r tag vaddr contract encoded; do
        [ -n "$tag" ] || continue
        [ -n "$ONLY_TAG" ] && [ "$tag" != "$ONLY_TAG" ] && continue
        found="yes"
        if ! src="$(verifier_src "$contract")"; then
            echo "  FAIL verifier $tag $vaddr: unknown contract \"$contract\" in $DEPLOY_FILE" >&2
            rc=1
            continue
        fi
        verify_one "verifier $tag ($contract)" "$src" "$vaddr" "$encoded" || rc=1
    done <<< "$VERIFIER_ROWS"
    if [ -z "$found" ]; then
        if [ -n "$ONLY_TAG" ]; then
            echo "[verify] no verifier with versionTag $ONLY_TAG recorded in $DEPLOY_FILE" >&2
            rc=1
        else
            echo "  SKIP verifiers: none recorded in $DEPLOY_FILE"
        fi
    fi
fi

if [ -z "$ONLY" ] || [ "$ONLY" = "adapters" ] || [ -n "$ONLY_TOKEN" ]; then
    found=""
    while IFS=$'\t' read -r token aaddr contract encoded; do
        [ -n "$token" ] || continue
        if [ -n "$ONLY_TOKEN" ] && [ "$(printf '%s' "$token" | tr '[:upper:]' '[:lower:]')" != "$ONLY_TOKEN" ]; then
            continue
        fi
        found="yes"
        if ! src="$(adapter_src "$contract")"; then
            echo "  FAIL price adapter for $token $aaddr: unknown contract \"$contract\" in $DEPLOY_FILE" >&2
            rc=1
            continue
        fi
        verify_one "price adapter $token ($contract)" "$src" "$aaddr" "$encoded" || rc=1
    done <<< "$ADAPTER_ROWS"
    if [ -z "$found" ]; then
        if [ -n "$ONLY_TOKEN" ]; then
            echo "[verify] no price adapter for token $ONLY_TOKEN recorded in $DEPLOY_FILE" >&2
            rc=1
        else
            echo "  SKIP price adapters: none recorded in $DEPLOY_FILE"
        fi
    fi
fi

if [ -z "$ONLY" ] || [ "$ONLY" = "resolver" ]; then
    verify_one resolver "$RESOLVER_SRC" "$(jq -r '.resolver.address // empty' "$DEPLOY_FILE")" "-" || rc=1
fi

# Absent from records written before it existed: jq yields empty, which verify_one skips.
if [ -z "$ONLY" ] || [ "$ONLY" = "batch-precondition" ]; then
    verify_one batch-precondition "$BATCH_PRECONDITION_SRC" "$(jq -r '.batchPrecondition.address // empty' "$DEPLOY_FILE")" "-" || rc=1
fi

if [ -z "$ONLY" ] || [ "$ONLY" = "factory" ]; then
    verify_one factory "$FACTORY_SRC" "$(jq -r '.factory.address // empty' "$DEPLOY_FILE")" \
        "$(jq -r '.factory.encodedArgs // "MISSING"' "$DEPLOY_FILE")" || rc=1
fi

exit $rc
