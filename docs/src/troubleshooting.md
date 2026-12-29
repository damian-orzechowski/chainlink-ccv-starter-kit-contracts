# Troubleshooting

Common failures keyed by symptom or error string. Exit codes from the governance wrappers
are always **0** clean, **1** finding, **2** could not run.

## Before you run anything

| symptom | cause | fix |
|---|---|---|
| `function not found` from `forge script` | missing `--sig` | every script needs an explicit signature, e.g. `--sig "run(string)" sepolia` |
| config file not found / revert on `readChain` | running from wrong directory or no config written yet | run from repo root; follow [step 1 of the full flow](full-flow.md#1-write-the-config) |
| `ConfigLib: <file> has unknown key '<k>' at <object> - keys are <list>` | a key that object does not take, usually a misspelling | correct the key to one in `<list>` |
| `ConfigLib: <key> in <file> must be an array` (or `must be an object`) | the value has the wrong JSON type, e.g. `"priceAdapters": {}` | write it as the schema shows, e.g. `[]` for an empty list |
| fresh clone, scripts fail immediately | no operator config yet | seed `config/operator.json`, write operator + lane files from the templates — see [Getting started](getting-started.md#a-fresh-clone-has-no-config) |
| `forge test` reverts with `ConfigLib: missing config/operator.json` | fresh clone, operator file not seeded | run `make test`, or `make seed-operator-config` then `forge test` |
| uncataloged tag / unknown versionTag | tag missing from `config/operator.json` | add the tag to the catalog before `DeployVerifier` or lane files |
| `ConfigLib: <file> declares alias '<other>' (must equal the filename)` | a file under `config/operator/chains/` or `config/deployments/` names another chain in its `alias`, usually after a copy or rename; every script that reads the file stops with this error, and `validate-config` lists the file as `[FAIL]` | confirm the contents belong to the chain the filename names, then set `alias` to the filename; if they are another chain's, restore the right file |

## Deploy

| error / symptom | meaning | fix |
|---|---|---|
| `BootstrapFactory: deployer nonce != 0` | factory is not this account's first tx on the chain | use a fresh deployer at nonce 0, or accept a non-parity factory address on this chain only |
| `DeployVerifier: no factory recorded …` / `DeployPriceAdapter: no factory recorded …` | the chain has no bootstrapped factory; the deploy would use up the deployer's nonce 0 | `make bootstrap-factory` first (then `deploy-resolver`), and only then the other deploys |
| `BootstrapFactory: a factory is already recorded` | `config/deployments/<alias>.json` already names a factory | keep the recorded factory; to deploy a new one on purpose, set `ALLOW_FACTORY_REPLACE=true` |
| `DeployResolver: a resolver is already recorded` | `config/deployments/<alias>.json` already names a resolver | keep the recorded resolver; to deploy a new one on purpose, set `ALLOW_RESOLVER_REPLACE=true` |
| `DeployResolver: deployed address != predicted` | initcode differed (wrong profile, unpinned deps, different machine paths with metadata hash) | `npm ci`, default profile (`forge build`), confirm `bytecode_hash = "none"` |
| `DeployVerifier: rmn must be non-zero` | chain config has zero or missing RMN | fix `config/chains/<alias>.json`; re-sync from CCIP API if needed |
| `DeployVerifier: no code at rmn …` | the configured RMN is not a contract on this chain (wrong address, or wrong `--rpc-url`) | fix `config/chains/<alias>.json` — rmn is immutable on the verifier |
| `DeployVerifier: the verifier recorded for tag … still holds …` | `ALLOW_TAG_REPLACE` would drop a verifier that still holds fees from the record, out of the sweep's reach | `make sweep-fees` first, then re-run the replace |
| `DeployResolver: resolver.roles.owner unset` | the operator file's `resolver.roles` entry has no owner | set it before deploy — see [Deploying §2](deploy.md#2-deploy-the-resolver) |
| `DeployVerifier: verifier.owner role unset` (or storageLocationsAdmin / feeAggregator) | no `verifiers[]` entry for this tag in the operator file | add the entry **before** deploy — see [Deploying §3](deploy.md#3-deploy-the-verifier) |
| resolver addresses differ across chains | factory or initcode diverged | stop; do not configure on top — redeploy from a known-good build on the diverged chain, with `ALLOW_FACTORY_REPLACE=true` / `ALLOW_RESOLVER_REPLACE=true` for the block you replace |
| `deploy-verifier` for a tag already deployed on that chain | record already has the tag | **`DeployVerifier: versionTag … already recorded`** — to rotate a verifier, use a new tag: see [Rotating a verifier](operations.md#rotating-a-verifier). `ALLOW_TAG_REPLACE=true` is only for redoing a failed deploy that nothing routes to yet |
| `DeployVerifier: ALLOW_TAG_REPLACE refused - verifier … is live on resolver …` | the resolver still routes an inbound tag or outbound destination to the verifier you are replacing; messages may be pending under it | do not replace it: rotate to a new tag. If the old deploy is genuinely unused, unmap it on the resolver first |
| broadcast reported a failed tx, later steps say **`no code at …`** | the record was written during simulation, before the tx failed | check the explorer, then delete the stale block from `config/deployments/<alias>.json` and re-deploy |

## Configure

| error / symptom | meaning | fix |
|---|---|---|
| `ApplyInboundImplementationUpdates: tag … already maps to verifier …` | the record names a different verifier for a tag the resolver already routes; re-pointing it sends messages still pending under the old verifier to the new one | rotate to a new tag instead. To repair a mapping, wait until nothing is pending under the old verifier, then re-run with `ALLOW_INBOUND_REPLACE=true` |
| `BaseScript: OUTPUT_MODE must be exactly EOA or SAFE` | `OUTPUT_MODE` unset, empty, or misspelled | export exactly `EOA` or `SAFE` before configure/ownership/fee scripts |
| `BaseScript: SAFE output needs SAFE_ADDRESS` | SAFE mode without executing Safe | set `SAFE_ADDRESS=0x…` to the Safe that will import the batch |
| `BaseScript: this batch rewrites a verifier's remote chain config, and no BatchPrecondition is deployed …` | SAFE `apply-remote-config` or `apply-allowlists` before the chain's BatchPrecondition exists (`pause-lane` does not need one) | `make deploy-batch-precondition CHAIN=<alias>` — see [Stale Safe batches](operations.md#stale-safe-batches) |
| Safe batch reverts `StateChanged` in the first transaction | the batch is stale: the destination's remote chain config changed after it was built (a pause, an allowlist change, or another batch) | delete it and rebuild from the current config — see [Stale Safe batches](operations.md#stale-safe-batches) |
| `BaseScript: no code at verifier …` | RPC points at wrong network or verifier not deployed | check `--rpc-url` matches the chain alias; confirm tag is in deployment record |
| stray lane configured | extra file in `config/operator/lanes/` | only files in that directory are live inputs — move retired lanes out; see [configure § lane directory](configure.md#the-lane-directory-is-the-input-set) |
| `ConfigLib: <file a> and <file b> declare the same direction - one file per directed lane` | two lane files describe the same (source, dest) direction, by alias or by selector; every configure script reads lanes through this check, so it blocks runs on every chain | keep one file per direction — to rotate, flip `versionTag` in the existing file and move the copy out; see [configure § one file per directed lane](configure.md#one-file-per-directed-lane) |
| `ConfigLib: duplicate address <addr> in <key> in <file>` | an address appears twice in a committee's `signers`, a lane's `allowedSenders` or `factory.roles.allowlist`; the contracts hold these as sets, so the declared count would not match what can be applied | list each address once, and recheck the committee threshold against the remaining signers |
| `ConfigLib: lane <name> source chainSelector does not match config/chains/<alias>.json` (or `dest …`) | the lane's selector for that end is not the selector of the chain its alias names; every configure script reads lanes through this check, so it blocks runs on every chain | fix the lane file; the chain file is API-synced |
| `ConfigLib: lane <name> <side> has no chain config at config/chains/<alias>.json` | the lane names a chain with no chain file; every configure script reads lanes through this check, so it blocks runs on every chain | fix the alias in the lane file, or add the chain: `make add-chain CHAIN=<alias> SELECTOR=<selector>` |
| `WARN undeclared signature config left LIVE` from `apply-signature-configs` | the dest verifier still holds a committee for a source selector no lane declares for this tag (a retired or repinned lane) | if the lane is retired, re-run with `REMOVE_UNDECLARED_SIGNATURE_CONFIGS=true` to revoke it once every message sent on it has executed on this chain; see [Retiring a lane](configure.md#retiring-a-lane) |
| message from a retired lane fails verification on the destination | its committee was revoked before the message executed | move the lane file back, re-run `apply-signature-configs` without the removal flag to restore the committee, then retry the execution; see [Retiring a lane](configure.md#retiring-a-lane) |
| `allowedSenders requires allowlistEnabled=true` / `InvalidAllowListRequest` | senders listed while `allowlistEnabled: false` | enable the allowlist, or empty `allowedSenders` |
| `ApplyRemoteChainConfigUpdates: lane <name> has allowlistEnabled=true, but the verifier has the allowlist off for its destination` | the lane turns the allowlist on; `apply-remote-config` never does, since the flag would be on before any sender is listed and every send would revert | run `make apply-allowlists` for that chain and tag first (in SAFE mode, execute that batch), then re-run `apply-remote-config` |
| committee has no redundancy | threshold == signer count (N-of-N): one offline signer halts the lane | add signers or lower the threshold, or set `ALLOW_WEAK_COMMITTEE=true` for testnets only |
| committee threshold too low | threshold ≤ 2/3 of the signer set | raise the threshold, or set `ALLOW_WEAK_COMMITTEE=true` for testnets only |
| `SetDynamicConfig: verifier feeAggregator is zero` / `SetFeeAggregator: resolver feeAggregator is zero` | the roles entry names no fee aggregator, so every fee withdrawal would revert | set `roles.feeAggregator` (verifier) or `resolver.roles.feeAggregator`, or set `ALLOW_ZERO_FEE_AGGREGATOR=true` to stage a zero deliberately |
| `SnapshotOperator: on-chain allowedFinality sets reserved bits 17-31; ...: verifier <tag> (<hex>)` | a verifier's allowed finality was set by other tooling to a value the `allowedFinality` block has no field for, so the snapshot file would omit those bits; the message names every such verifier | inspect it with `make drift`. To snapshot anyway, set `ALLOW_DROP_RESERVED_FINALITY_BITS=true`: the file records the safe flag and depth without the reserved bits. If the bits were set on purpose, check for a newer release of this kit that supports them; otherwise clear them with `make set-finality-config` and `ALLOW_CLEAR_RESERVED_FINALITY_BITS=true`, then snapshot again. That call writes the operator file's `allowedFinality` to the chain, so first make the file's safe flag and depth match the chain's (`make drift` shows only the reserved bits differing); a safe flag or a depth also needs `ALLOW_WEAK_FINALITY=true` |
| `SetAllowedFinalityConfig: on-chain allowedFinality sets reserved bits 17-31` | the `allowedFinality` block has no field for those bits, so the staged value has them clear and the call would remove them from the verifier | if the bits were set on purpose, check for a newer release of this kit that supports them; otherwise re-run with `ALLOW_CLEAR_RESERVED_FINALITY_BITS=true`. The call writes the operator file's `allowedFinality` to the chain, so first make the file's safe flag and depth match the chain's (`make drift` shows only the reserved bits differing; a snapshot with `ALLOW_DROP_RESERVED_FINALITY_BITS=true` gives a matching block); a safe flag or a depth also needs `ALLOW_WEAK_FINALITY=true` |
| `WARN allowlistAdmin is ZERO in config: this call CLEARS the on-chain allowlistAdmin` | config has no allowlist admin but the verifier has one | intended: proceed; otherwise set `roles.allowlistAdmin` to keep the admin |
| `BpsConfigLib: pricedTokens adapter … is not recorded for token …` from `apply-bps-config` | the `pricedTokens` adapter address is not in `config/deployments/<alias>.json` → `priceAdapters[]` for that token | use the address `make deploy-price-adapter` recorded for that token, or deploy the adapter first — see [Price adapters](deploy.md#price-adapters) |

## Governance checks

| symptom | meaning | fix |
|---|---|---|
| `make deployments-check` exit 1 with no records | `deployments.md` on disk does not match `config/` (it still holds another deployment's addresses) | regenerate with `make deployments-doc`; the page reads "No deployments recorded yet" until you deploy |
| validate-config: `declares the same direction as config/operator/lanes/<other>.json` | two lane files share a source and dest (by alias or by selector), whatever their tags | delete or move out one of them — see [configure § one file per directed lane](configure.md#one-file-per-directed-lane) |
| `validate-config` fails `zero … feeAggregator` | a `verifiers[]` or `resolver` roles entry names no fee aggregator, so fee withdrawals would revert | set the listed `feeAggregator`, or set `ALLOW_ZERO_FEE_AGGREGATOR=true` to downgrade it to a `WARN` |
| `validate-config` fails `pricedTokens adapter … is not recorded for token …` | the `pricedTokens` adapter address is not in `config/deployments/<alias>.json` → `priceAdapters[]` for that token | use the address `make deploy-price-adapter` recorded for that token, or deploy the adapter first — see [Price adapters](deploy.md#price-adapters) |
| validate-config or parity-config: `lane … router … is not the router in config/chains/<source>.json` | the lane file sets `remoteChainConfig.router` to a router that is not its source chain's | delete `remoteChainConfig.router` to inherit the source chain's router, or set it to `0x0` to pause the lane |
| drift exit 1 | on-chain state ≠ config | read the script output for `DRIFT_DETECTED` lines; fix config or re-run configure |
| drift exit 2 | RPC down, missing deployment record, or a config file that does not load | fix infrastructure first — not the same as drift |
| drift: `<check> could not finish` | that check reverted partway, usually because a recorded address holds another kind of contract; the other checks still ran | compare the address in `config/deployments/<alias>.json` with what was deployed, then re-run |
| drift or parity ends with `INCOMPLETE` | the run stopped before its end | on exit 1, fix the listed drift and re-run to see the rest; on exit 2, fix the error printed above it |
| drift: `lane <name> … chainSelector does not match` | a lane's selector is not the selector of the chain file its alias names, or that chain file is missing | fix the lane file; the chain file is API-synced |
| drift: `has NO CODE at its recorded address` | the chainid matched, so the record does not match the chain: a `--broadcast` deploy whose transaction never landed (the record is written before sending), a deploy against a same-chainid fork, another chain's file copied over, or a hand-edited entry | if the deploy was interrupted, re-run it with `--resume`; otherwise fix or remove the entry in `config/deployments/<alias>.json`. The other contracts on the chain are still checked |
| parity fails on `versionTag` | lane tag ≠ recorded verifier on one chain | deploy verifier with that tag on both chains, or fix the lane file |
| signer sets never checked on a chain | chain is only ever a lane *source* | signer config lives on the destination — run drift on the dest chain too |
| drift: `is NOT RECORDED` | the operator file declares a factory, a resolver or a `verifiers[]` tag that `config/deployments/<alias>.json` does not carry, so drift has nothing to compare for it | deploy it (`make bootstrap-factory`, `deploy-resolver`, `deploy-verifier` or `deploy-bps-verifier`), restore the record entry, or delete the `verifiers[]` entry; on a chain still being set up, expected until every declared contract is deployed |
| drift: `has NO SIGNATURE CONFIG on-chain` or `has NO REMOTE CHAIN CONFIG on-chain` | this chain's verifier holds no config for the lane (never applied, or removed); zeros in the lane file do not match it | `make apply-signature-configs` on the destination chain, `make apply-remote-config` on the source chain; on a chain still being set up, expected until every lane is configured |
| drift: `signature config for a source selector no lane declares` | a committee is still live on that verifier for a lane that was retired or repinned to another tag | once the lane has drained (every message sent on it executed here), `REMOVE_UNDECLARED_SIGNATURE_CONFIGS=true make apply-signature-configs CHAIN=… TAG=…`; during a verifier rotation, expected until the old verifier drains |
| drift: `resolver inbound impl for UNDECLARED versionTag` | the resolver maps a tag that has no `verifiers[]` entry in the chain's operator file: a retired verifier, or an entry that was never added | add the entry, or, once the verifier has drained, clear the mapping: delete its deployment record entry if it has one, then run `REMOVE_UNDECLARED_INBOUND_IMPLEMENTATIONS=true make apply-inbound CHAIN=…` |
| drift: `resolver outbound impl for a dest selector no lane declares` | the resolver still routes sends to a destination whose lane file was retired | `REMOVE_UNDECLARED_OUTBOUND_IMPLEMENTATIONS=true make apply-outbound CHAIN=…` |

## Signing and RPC

| symptom | fix |
|---|---|
| `--rpc-url sepolia` fails | `foundry.toml` rpc_endpoints are commented out by default — pass the full URL (`$SEPOLIA_RPC_URL`) |
| role check evaluated wrong account | keep `--aws` (or your signer flag) even when simulating without `--broadcast` |
| fee sweep logs `WARN SKIP verifier …` / `resolver …` / `fee token …` | that contract or token cannot be swept safely (no code at the record, wrong contract, no roles entry, aggregator drift, or a broken `feeTokens` entry); the rest is still swept. Fix the named entry (`make drift` shows contract drift) and sweep again — see [Fee sweeping](operations.md#fee-sweeping) |
| Safe sweep batch reverts in `withdrawFeeTokens` | a fee token reverts on transfer (paused, or the aggregator blacklisted): invisible at build time, and the batch is atomic. Rebuild without it with `SWEEP_TOKENS=<the healthy tokens>`, or `SWEEP_TARGET=resolver` / `<tag>` for one contract — see [Fee sweeping](operations.md#fee-sweeping) |

## Things no check can catch

- **Wrong `rmn` at deploy** — immutable, no getter. `deploy-verifier` refuses an address with no code, but any deployed contract passes: review it before deploying.
- **Placeholder config applied cleanly** — drift and parity compare config to chain, not intent to production readiness.
- **Retired lane still routable on-chain** — deleting a lane file stops configure scripts from mentioning it, but the outbound mapping stays until `REMOVE_UNDECLARED_OUTBOUND_IMPLEMENTATIONS=true make apply-outbound` clears it; see [Retiring a lane](configure.md#retiring-a-lane).
- **Retired lane's `remoteChainConfig` on the source verifier** — the verifier keeps it in a mapping with no enumerating getter, so once the lane file is gone neither drift nor any script can see it. Pause the lane (`make pause-lane`) *before* moving its file out; see [Retiring a lane](configure.md#retiring-a-lane). (The destination committee, by contrast, is enumerable: drift flags it and `REMOVE_UNDECLARED_SIGNATURE_CONFIGS=true` revokes it.)

For deploy-time revert messages in full, see the table in [Deploying §3](deploy.md#3-deploy-the-verifier).
