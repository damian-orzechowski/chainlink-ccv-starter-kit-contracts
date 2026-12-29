# Governance checks

Each check answers a different question. None replaces another.

| check | question | scope |
|---|---|---|
| `make validate-config` | does every config file parse, and do lanes agree with chains, the operator files and the tag catalog? | all files, no RPC |
| `DriftCheck` | does chain X match X's own config? | one chain, one RPC |
| `LaneParityCheck` | do the two halves of a lane agree with each other? | one lane, two RPCs |
| `make sync-check` | does my config still match Chainlink's API? | all chains, no RPC — see [Configuration](configuration.md#where-the-chainlink-fields-come-from) |
| `deployments-report.sh --check` | is the deployed-addresses page current, the resolver identical everywhere, and every recorded `rmn` equal to its chain config's? | all records, no RPC |

All of them share one exit-code convention — **0** clean, **1** a real finding, **2** the
check could not run — so a single CI shape covers them.

A lane whose halves disagree **passes drift on both sides** while every message fails on
first use. That gap is exactly what parity exists to close.

## Validate the config files

```bash
# requires: nothing — no RPC, no keys
make validate-config
```

Parses **every** real file under `config/` through the same strict loaders the action
scripts use — one `[PASS]`/`[FAIL]` line per file — and cross-checks each lane: endpoint
chain configs exist and agree on the selector, an explicit lane router is the source chain's, filenames equal the declared names, and
each endpoint's operator file carries a `verifiers[]` entry for the lane's tag and the
source's entry declares a committee for it. Where both
directions of a lane exist — two files pair when each one's `source.alias` is the other's
`dest.alias` — the pair must pin the same `versionTag` and mirror each other's selectors;
a one-way lane is left alone. `config/operator.json` must parse with a non-zero
`resolverSalt`, and every recorded resolver must have been deployed with it. Every
`verifiers[]` roles entry and the resolver's must name a non-zero `feeAggregator` (a zero
one strands fees); `ALLOW_ZERO_FEE_AGGREGATOR=true` downgrades that to a `WARN`. The action
scripts parse lazily, so without this a broken file surfaces only when the first script
touches it, possibly mid-ceremony. Run it first, on every config edit.

It also checks, offline, the invariants the contracts or later scripts would otherwise
reject mid-ceremony:

- each lane's `gasForVerification` is non-zero (the lane template ships `0`), and its
  `allowedSenders` hold no zero address, no duplicate, and are empty unless
  `allowlistEnabled` is true;
- every `verifiers[]` entry's tag is catalogued in `config/operator.json`, and a declared
  committee follows the `apply-signature-configs` rules: threshold in `[1, signers]`, no zero
  or duplicate signer, and (unless `ALLOW_WEAK_COMMITTEE=true`) not 1-of-1, not N-of-N,
  threshold above 2/3;
- no two chain files share a `chainId` or `chainSelector`;
- every deployment record that has a resolver records the same address, and each recorded
  verifier's `rmn` matches its chain file;
- an L2 price adapter with a `sequencerUptimeFeed` has a `gracePeriod` within the adapter's
  bounds (60 s to 6 h).

A chain or operator file that does not parse fails on its own line, and the lanes that
reference it report their endpoint as not checked, instead of the run stopping there.

Two lane files for the **same** direction (same aliases, or same selectors) fail whatever
their tags: see [one file per directed lane](configure.md#one-file-per-directed-lane).

## Drift check

```bash
# requires: CHAIN, RPC_URL
make drift CHAIN=sepolia RPC_URL=$SEPOLIA_RPC_URL
```

Reconciles live on-chain state against `config/operator/chains` and
`config/operator/lanes` — role holders, fee aggregators, storage locations, finality config,
resolver implementations, and per-lane remote config — plus each recorded verifier's
deploy-time `rmn` against `config/chains` (see [What drift cannot see](#what-drift-cannot-see)).

A factory or resolver that `config/deployments/<alias>.json` does not record, and a
`verifiers[]` entry in the operator file whose tag has no record entry, are drift too
(`... is NOT RECORDED ...`): nothing on-chain can be compared for them. Deploy the
contract, restore its record entry, or delete the `verifiers[]` entry.

A lane this chain's verifier holds no config for is one drift line, not one per
field: `has NO SIGNATURE CONFIG on-chain` where this chain is the lane's destination,
`has NO REMOTE CHAIN CONFIG on-chain` where it is the source. Zeros in the lane file do
not match it. A paused lane (`router = 0`) is configured, so its fields are compared.

So on a chain still being set up, drift exits 1 until the factory, the resolver and every
`verifiers[]` tag are deployed and every lane's config is applied. Before the chain has a
deployment record at all, it exits 2.

The factory owner is compared with `factory.roles.owner`. When that is unset, the bootstrap
kept the deployer as owner, so drift compares against the deployer recorded in
`config/deployments/<alias>.json` (`factory.deployer`) instead; a record with no deployer
either is drift, since there is nothing to compare the live owner with.

The resolver maps and each recorded verifier's signature configs are compared
**closed-world**: an on-chain entry that config does not declare is drift too. For signature
configs that means a committee on this chain's verifier for a source selector that no lane
with this destination and that verifier's `versionTag` declares, typically left behind by a
retired lane. Once every message sent on that lane has executed, revoke it with
`REMOVE_UNDECLARED_SIGNATURE_CONFIGS=true make apply-signature-configs`; see
[Retiring a lane](configure.md#retiring-a-lane).

For the resolver maps that means an inbound `versionTag` with no `verifiers[]` entry in the
chain's operator file, or an outbound destination no lane from this chain declares. Clear them
with `REMOVE_UNDECLARED_INBOUND_IMPLEMENTATIONS=true make apply-inbound` and
`REMOVE_UNDECLARED_OUTBOUND_IMPLEMENTATIONS=true make apply-outbound`. `apply-inbound` refuses to
clear a tag the deployment record still holds.

Two lane files for the same direction touching this chain are reported as drift too, even
when the chain matches both: every configure script refuses to run until one file is
removed, so re-applying cannot clear it. See
[one file per directed lane](configure.md#one-file-per-directed-lane).

A lane touching this chain whose selector does not match the chain file its alias names,
or whose chain file is missing, is reported as drift too: every configure script refuses
to run until the lane file is fixed.

Exit codes: **0** clean, **1** drift, **2** RPC unreachable or another failure.
Automation that needs to tell drift from a failed check must call the wrapper
(`drift-check.sh`, `lane-parity-check.sh`), not read make's exit code: `make drift` and
`make parity` exit 2 on any failure.

A run that cannot complete — an unreachable RPC, an RPC pointing at a different chain
than the alias, a missing deployment record — exits 2, never 1, so CI can distinguish
"the check broke" from real drift. Both drift and parity verify the connected chainid
against the chain config before reading anything.

Drift loads only the lane files that name the chain as source or destination, by alias or by chain selector, so a lane
file for other chains that does not load yet does not stop it. A lane file whose
`source.alias` or `dest.alias` cannot be read still stops the run on every chain (exit 2).

A check that reverts partway, typically because a recorded address holds another kind of
contract, is reported as `DRIFT_DETECTED <check> could not finish: <reason>` (exit 1), and
the checks after it still run. If the run itself stops after reporting drift, the exit code
is still 1 and the last line says `INCOMPLETE`: fix what is listed and run it again.

Because the chainid has already matched, a recorded verifier, resolver, factory or price adapter with **no
code** on that chain is a bad record, not a bad RPC: a `--broadcast` deploy whose
transaction never landed (forge writes the record before sending), a deploy against a fork
with the same chainid, a copy of another chain's file, or a hand-edited entry. Drift reports
it as `DRIFT_DETECTED ... has NO CODE at its recorded address` (exit 1), skips only that
contract's checks, and still compares everything else. Re-run an interrupted deploy with
`--resume`; otherwise fix or remove the entry in `config/deployments/<alias>.json`.

Drift is direction-aware. Running against a chain that is only ever a lane *source* will
not check signer sets, because those live on the destination. If a chain's inbound
configuration never seems to be checked, the reverse lane file is probably missing.

### What drift cannot see

`rmn` is immutable with no getter, so drift can never read the value a verifier was
actually built with. What it does compare, with no RPC, is each verifier's **recorded**
deploy-time `rmn` in `config/deployments/<alias>.json` against the chain config's `rmn`. A
mismatch is reported as `DRIFT_DETECTED verifier <tag> rmn (IMMUTABLE ...)` (exit 1): no
configuration change fixes it, so either the upstream ARMProxy moved and that verifier
needs a redeploy, or the chain config is wrong. `make sync-chain` refuses to make that
change silently (see [Configuration](configuration.md#where-the-chainlink-fields-come-from)).
A value that was already wrong at deploy time is in both files and passes, so verify it
before deploying; see [Deploying](deploy.md#3-deploy-the-verifier).

A verifier's `remoteChainConfig` has no enumerating getter, so it is compared only for the
lanes that exist: a retired lane's source-side entry is invisible. Pause the lane before
retiring its file.

## Lane parity check

```bash
# requires: LANE, SOURCE_RPC, DEST_RPC
make parity LANE=sepolia-to-base_sepolia SOURCE_RPC=$SEPOLIA_RPC_URL DEST_RPC=$BASE_SEPOLIA_RPC_URL
```

Runs three legs; a mismatch in any leg exits 1, else a leg that did not finish exits 2:

1. **`runConfig`** — config against config, no RPC. Selector agreement, an explicit lane router equal to the source chain's, lane `versionTag`
   recorded on both chains, recorded resolver salts and addresses identical,
   nothing left unrecorded, `gasForVerification` non-zero.
2. **`runSource`** — on the source chain: the outbound implementation for the destination
   selector, that verifier's own `versionTag` against the lane's, the remote chain config and
   sender allowlist, and on a bps verifier the lane's fee config, `requireAllTokensPriced` and
   price adapters. These are `DriftCheck`'s own comparisons, run for this lane only.
3. **`runDest`** — on the destination chain: the inbound implementation for the **lane's**
   `versionTag`, that the destination verifier's own immutable tag matches, and the signer
   set keyed by the source selector.

`runSource` and `runDest` also check selector agreement first: on a mismatch they report
it and stop before reading the chain.

Same exit codes as drift, so one CI shape covers both.

On the source and dest legs the chainid has already matched, so a lane tag with no recorded
verifier, a recorded verifier or resolver with no code, or another kind of contract at a
recorded address is a mismatch (exit 1), not a failed run.

`router = 0` is reported as a NOTE, not a mismatch. It is the legitimate paused state.
Any other explicit router that is not the source chain's is a mismatch.

### "Parity" means two chains, not two directions

The check operates on **one directed lane**. It never looks at the reverse lane, or asks
whether one exists. What it compares is the source chain's half against the destination
chain's half of that single direction — the halves that `DriftCheck` can only ever see one
at a time.

So a **one-way lane is checked exactly the same way, with one run**, and needs it just as
much: the outbound half lives on the source, the inbound half on the destination, and
nothing else verifies they were built from the same lane file. A bidirectional pair is two
directed lanes, so it takes two runs — and the RPC arguments flip for the reverse one,
since its source is the other chain.

### Running `runConfig` on its own

The first leg needs no RPC, no keys, and no contracts deployed:

```bash
# requires: LANE — no RPC
make parity-config LANE=sepolia-to-base_sepolia
```

That makes it the cheapest gate you have — it catches a stale selector, a diverged
`versionTag` or recorded salt, or a missing deployment record before anyone spends gas,
and it can run on every PR. It even runs **before anything is deployed**: a missing
deployment record on both chains is reported as a pre-deploy NOTE and the record comparisons are
skipped, while the config-vs-config checks still gate the lane. A record on one chain only
is a mismatch, and that record is still checked for the lane. The other two legs need
the live chains.

### What must exist on disk

| | |
|---|---|
| `config/operator/lanes/<lane>.json` | one file — the direction being checked |
| `config/chains/<source>.json`, `config/chains/<dest>.json` | both, for the selector comparisons |
| `config/operator/chains/<source>.json` | `runDest`: the committee for the lane's tag; `runSource`: `requireAllTokensPriced`, when declared |
| `config/deployments/<source>.json`, `config/deployments/<dest>.json` | both, for the recorded-address comparisons — `runConfig` alone tolerates both missing (pre-deploy NOTE); one missing is a mismatch |

The expected tag is the one the lane file pins; `runDest` also reads the **source's**
operator entry for that tag, for the committee keyed by the source selector.

A missing file exits `2` — "couldn't complete the check", not "the lane is wrong". The
lane name is matched
against the `name` field inside the JSON, which must equal the filename.

## Deployments report

```bash
# requires: nothing — reads config/ locally
make deployments-doc      # regenerate docs/src/deployments.md from config/
make deployments-check    # CI: exit 1 if the page is stale, the resolver diverges, or an rmn mismatches
```

Renders the recorded deployments into the [Deployed addresses](deployments.md) page —
no RPC, one row per chain that has both a deployment record and a chain config. Verifiers
are listed as `versionTag` → address. While rendering it asserts the recorded **resolver
address is identical on every chain** and exits `1` if not, so the generator doubles as a
check. A verifier whose recorded `rmn` differs from its chain config's is marked
`❌ RMN MISMATCH` in the page and exits `1` the same way.

It shows what the records *claim*, not what the chains hold — on-chain truth stays with
drift and parity above. Regenerating the page is a deliberate step, not a CI side effect:
`--check` only tells you it went stale.

## Operator snapshot

```bash
# requires: CHAIN, RPC_URL — read-only, no signer
make snapshot CHAIN=sepolia RPC_URL=$SEPOLIA_RPC_URL
```

Writes every live role holder and verifier setting to `out/governance/` for review, and
can be promoted into `config/operator/chains/<alias>.json` once confirmed. Useful when adopting a deployment whose
intended roles were never written down.

On a chain with a `BpsFeeCommitteeVerifier`, the snapshot also captures that verifier's
`requireAllTokensPriced` and its `pricedTokens` (each token it has an adapter for, with
the adapter's address), and rebuilds `priceAdapters[]` from the adapters the verifier uses,
read back from each adapter's immutables. The verifier keeps adapters in a mapping it
cannot list, so only tokens named by the deployment record or the current operator file
are looked up: an adapter registered by hand for any other token is not captured. Anything
the snapshot cannot read from chain keeps its declared entry, with a `NOTE` in the output.

The snapshot fails, unless `ALLOW_DROP_RESERVED_FINALITY_BITS=true`, when a verifier's `allowedFinality` sets one of the codec's reserved
bits 17-31: the operator schema has no field for them, so the file would understate what
the verifier accepts. `make drift` prints the value in hex and in words. If the bits were
set on purpose, check for a newer release of this kit that supports them; otherwise clear
them (`make set-finality-config` with `ALLOW_CLEAR_RESERVED_FINALITY_BITS=true`) and
snapshot again. That call writes the operator file's `allowedFinality` to the chain, so
first make the file's safe flag and depth match the chain's, and check with `make drift`
that the reserved bits are the only difference. A snapshot taken with
`ALLOW_DROP_RESERVED_FINALITY_BITS=true` records the safe flag and depth without the
reserved bits, with a `WARN` per verifier, so its `allowedFinality` block matches. If the
chain allows a safe flag or a depth, the call also needs `ALLOW_WEAK_FINALITY=true`.

## These checks are advisory about intent

They compare declared configuration against on-chain state. They cannot tell you the
*declared* values are the right ones. A lane whose config still holds placeholder values
will read as perfectly clean once those placeholders are applied.
