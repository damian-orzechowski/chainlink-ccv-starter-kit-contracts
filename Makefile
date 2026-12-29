# CCV Starter Kit. Convenience targets.
#
# Recipes that expand an RPC URL are prefixed with `@`: make echoes recipe lines by
# default, and RPC URLs usually carry an API key. Keep the `@` when editing them.

.PHONY: help install install-forge build build-dev clean \
        check-forge seed-operator-config \
        test sync-selftest verify-selftest governance-selftest fmt fmt-check lint lint-sh lint-typos \
        bootstrap-factory deploy-resolver deploy-batch-precondition deploy-verifier deploy-bps-verifier deploy-price-adapter verify \
        apply-remote-config pause-lane apply-allowlists apply-signature-configs \
        set-dynamic-config set-finality-config update-storage-locations apply-bps-config remove-price-adapter \
        apply-inbound apply-outbound set-fee-aggregator apply-factory-allowlist \
        transfer-owner accept-owner cancel-owner \
        transfer-sla accept-sla cancel-sla \
        sweep-fees balance-report \
        snapshot drift parity parity-config deployments-doc deployments-check validate-config \
        discover add-chain sync-check sync-chain \
        commands-doc commands-check

# Build, fmt and lint are version-sensitive: the forge-lint disable comments name lint
# ids that older releases reject as "unknown id". Keep in step with the version pinned
# in .github/workflows/ci.yml.
FOUNDRY_VERSION = 1.9.0

CHAIN   ?=
LANE    ?=
TAG     ?=
TOKEN   ?=                  # token address, for deploy-price-adapter
SELECTOR ?=                 # CCIP chain selector, for add-chain
CCIP_ENV ?=                 # discover catalog: mainnet (default) | testnet
TARGET  ?=                  # ownership target: verifier:<tag> | resolver | factory
RPC_URL ?=
SOURCE_RPC ?=
DEST_RPC   ?=
SIGNER  ?= --aws            # override with --private-key $$PRIVATE_KEY for local
OUTPUT_MODE ?=              # REQUIRED on configure/ownership/fee targets: exactly EOA or SAFE, no default
SAFE_ADDRESS ?=

# $(call shell-quote,<value>) wraps one value in single quotes for the recipe shell;
# shell-quote-each quotes each word of a list separately.
shell-quote      = '$(subst ','\'',$(1))'
shell-quote-each = $(foreach w,$(1),$(call shell-quote,$(w)))

# ---- shared recipe for every configure / ownership / fee script ----
# $(call run-script,<script.s.sol>,"<sig>",<args>)
#   OUTPUT_MODE=EOA  -> broadcast now with $(SIGNER)
#   OUTPUT_MODE=SAFE -> SAFE_ADDRESS required, no broadcast (writes an out/safe/ batch)
# No default, matching the env var the scripts themselves read: EOA broadcasts live
# transactions, so selecting it must be explicit.
define run-script
	@test -n $(call shell-quote,$(CHAIN))   || { echo "CHAIN is required, e.g. make $@ CHAIN=sepolia"; exit 2; }
	$(call run-script-core,$(1),$(2),$(3))
endef

# Lane-scoped variant: the script derives the chain from the lane file.
define run-lane-script
	@test -n $(call shell-quote,$(LANE))    || { echo "LANE is required, e.g. make $@ LANE=sepolia-to-base_sepolia"; exit 2; }
	$(call run-script-core,$(1),$(2),$(3))
endef

define run-script-core
	@test -n $(call shell-quote,$(RPC_URL)) || { echo "RPC_URL is required (that chain's endpoint)";   exit 2; }
	@case $(call shell-quote,$(strip $(OUTPUT_MODE))) in \
	EOA) \
		OUTPUT_MODE=EOA forge script $(1) --sig $(2) $(call shell-quote-each,$(3)) --rpc-url $(call shell-quote,$(RPC_URL)) --broadcast $(SIGNER);; \
	SAFE) \
		test -n $(call shell-quote,$(strip $(SAFE_ADDRESS))) || { echo "SAFE_ADDRESS is required with OUTPUT_MODE=SAFE (the executing Safe)"; exit 2; }; \
		OUTPUT_MODE=SAFE SAFE_ADDRESS=$(call shell-quote,$(strip $(SAFE_ADDRESS))) forge script $(1) --sig $(2) $(call shell-quote-each,$(3)) --rpc-url $(call shell-quote,$(RPC_URL));; \
	*) \
		echo "OUTPUT_MODE must be exactly EOA or SAFE, got \""$(call shell-quote,$(strip $(OUTPUT_MODE)))"\" (EOA broadcasts live, so it is an explicit opt-in)"; exit 2;; \
	esac
endef

# guard for targets whose script takes (string,bytes4)
define need-tag
	@test -n $(call shell-quote,$(TAG)) || { echo "TAG is required (bytes4 versionTag, e.g. TAG=0x00010001)"; exit 2; }
endef

# Bare `make` must list targets, never run one: the first target would otherwise run.
.DEFAULT_GOAL := help
help:             ## list every target
	@grep -hE '^[a-zA-Z][a-zA-Z0-9_-]*:.*##' $(MAKEFILE_LIST) | awk -F':.*?## *' '{printf "  %-25s %s\n", $$1, $$2}'

# foundryup switches the machine-wide forge, so skip it when the pin is already met.
install-forge:    ## pinned forge via foundryup; no-op when already installed
	@if forge --version 2>/dev/null | head -1 | grep -q "$(FOUNDRY_VERSION)"; then \
		echo "forge $(FOUNDRY_VERSION) already installed"; \
	else \
		foundryup --install $(FOUNDRY_VERSION); \
	fi

install: install-forge ## forge (pinned) + npm ci + git submodules
	npm ci
	git submodule update --init --recursive

# Warn only. A mismatch already fails the build; this says why.
check-forge:      ## warn when forge is not the pinned version
	@forge --version | head -1 | grep -q "$(FOUNDRY_VERSION)" || { \
		echo "WARNING: this repo pins forge $(FOUNDRY_VERSION), you have $$(forge --version | head -1)."; \
		echo "         fmt, lint and build output differ between releases."; \
		echo "         install the pinned version: foundryup --install $(FOUNDRY_VERSION)"; \
	}

# The kit ships only the example operator file, but lane reads validate every versionTag
# against its catalog, so seed the real one from it, like `cp .env.example .env`.
# Copy-if-absent: never overwrite. CI calls this target too.
seed-operator-config: ## seed config/operator.json from the example if absent
	@[ -f config/operator.json ] || cp config/operator.example.json config/operator.json

build: check-forge ## production (deterministic) profile
	forge build

build-dev:        ## fast iteration profile (NOT address-compatible)
	FOUNDRY_PROFILE=dev forge build

test: check-forge seed-operator-config ## hermetic; no RPC needed
	forge test -vvv

fmt:              ## forge fmt (writes)
	forge fmt

fmt-check:        ## forge fmt --check
	forge fmt --check

lint:             ## forge lint
	forge lint

lint-sh:          ## shellcheck every wrapper script
	shellcheck --severity=warning $$(find script -name '*.sh')

lint-typos:       ## spell-check the whole repo (needs crate-ci/typos: cargo install typos-cli)
	typos

sync-selftest:    ## offline tests for the config-sync write/override semantics
	./script/config/selftest.sh

verify-selftest:  ## offline tests for how verify.sh reads the deployment record
	./script/deploy/verify-selftest.sh

governance-selftest: ## offline tests for the exit codes of the drift and parity wrappers
	./script/governance/selftest.sh

clean:            ## forge clean
	forge clean

# ---- chain config (Chainlink CCIP API) ----
# ALLOW_CUSTOM_API_BASE=true on the make command line (not from the environment) passes
# --allow-custom-api-base, required to use a CCIP_API_BASE other than the default.
CUSTOM_API_BASE_FLAG = $(if $(and $(filter command line,$(origin ALLOW_CUSTOM_API_BASE)),$(filter true 1,$(ALLOW_CUSTOM_API_BASE))),--allow-custom-api-base)

discover:         ## list the CCIP API chain catalog (CCIP_ENV=mainnet|testnet, default mainnet) + local config status
	./script/config/sync-ccip-config.sh discover $(if $(CCIP_ENV),--env $(call shell-quote,$(CCIP_ENV))) $(CUSTOM_API_BASE_FLAG)

add-chain:        ## seed config/chains/<alias>.json from the API; never overwrites
	@test -n $(call shell-quote,$(CHAIN))    || { echo "CHAIN is required, e.g. make add-chain CHAIN=sepolia SELECTOR=16015286601757825753"; exit 2; }
	@test -n $(call shell-quote,$(SELECTOR)) || { echo "SELECTOR is required (the chain's CCIP selector; make discover lists them)"; exit 2; }
	./script/config/sync-ccip-config.sh bootstrap $(call shell-quote,$(CHAIN)) $(call shell-quote,$(SELECTOR)) $(CUSTOM_API_BASE_FLAG)

sync-check:       ## config vs the CCIP API, all chains; read-only; exit 0 clean / 1 drift / 2 could not run
	./script/config/sync-ccip-config.sh check --all $(CUSTOM_API_BASE_FLAG)

sync-chain:       ## accept upstream CCIP values for ONE chain; a router or rmn change needs ALLOW_ROUTER_CHANGE=true / ALLOW_RMN_CHANGE=true
	@test -n $(call shell-quote,$(CHAIN)) || { echo "CHAIN is required, e.g. make sync-chain CHAIN=sepolia"; exit 2; }
	./script/config/sync-ccip-config.sh sync $(call shell-quote,$(CHAIN)) $(CUSTOM_API_BASE_FLAG)

# ---- deploy (EOA path) ----
# FOUNDRY_PROFILE is pinned inline: the resolver's CREATE2 address depends on its
# initcode, and the `dev` profile compiles different bytecode. The inline prefix wins
# over a profile exported in the shell or passed on the make command line.
bootstrap-factory: ## CREATE2Factory; must be the deployer's FIRST tx on the chain | caller=deployer | mode=eoa
	@test -n $(call shell-quote,$(CHAIN))   || { echo "CHAIN is required, e.g. make bootstrap-factory CHAIN=sepolia"; exit 2; }
	@test -n $(call shell-quote,$(RPC_URL)) || { echo "RPC_URL is required (that chain's endpoint)";            exit 2; }
	@FOUNDRY_PROFILE=default OUTPUT_MODE=EOA forge script script/deploy/BootstrapFactory.s.sol \
		--sig "run(string)" $(call shell-quote,$(CHAIN)) --rpc-url $(call shell-quote,$(RPC_URL)) --broadcast $(SIGNER)

deploy-resolver:  ## resolver via CREATE2; must land at the same address on every chain | caller=deployer | mode=eoa
	@test -n $(call shell-quote,$(CHAIN))   || { echo "CHAIN is required, e.g. make deploy-resolver CHAIN=sepolia"; exit 2; }
	@test -n $(call shell-quote,$(RPC_URL)) || { echo "RPC_URL is required (that chain's endpoint)";                exit 2; }
	@FOUNDRY_PROFILE=default OUTPUT_MODE=EOA forge script script/deploy/DeployResolver.s.sol \
		--sig "run(string)" $(call shell-quote,$(CHAIN)) --rpc-url $(call shell-quote,$(RPC_URL)) --broadcast $(SIGNER)

deploy-batch-precondition:  ## BatchPrecondition via CREATE2; SAFE batches that rewrite a remote chain config need it | caller=deployer | mode=eoa
	@test -n $(call shell-quote,$(CHAIN))   || { echo "CHAIN is required, e.g. make deploy-batch-precondition CHAIN=sepolia"; exit 2; }
	@test -n $(call shell-quote,$(RPC_URL)) || { echo "RPC_URL is required (that chain's endpoint)";                         exit 2; }
	@FOUNDRY_PROFILE=default forge script script/deploy/DeployBatchPrecondition.s.sol \
			--sig "run(string)" $(call shell-quote,$(CHAIN)) --rpc-url $(call shell-quote,$(RPC_URL)) --broadcast $(SIGNER)

deploy-verifier:  ## CommitteeVerifier for TAG; appends to the deployment record | caller=deployer | mode=eoa
	@test -n $(call shell-quote,$(CHAIN))   || { echo "CHAIN is required, e.g. make deploy-verifier CHAIN=sepolia TAG=0x00010001"; exit 2; }
	@test -n $(call shell-quote,$(TAG))     || { echo "TAG is required (the verifier's bytes4 versionTag, e.g. TAG=0x00010001)"; exit 2; }
	@test -n $(call shell-quote,$(RPC_URL)) || { echo "RPC_URL is required (that chain's endpoint)";                exit 2; }
	@FOUNDRY_PROFILE=default OUTPUT_MODE=EOA forge script script/deploy/DeployVerifier.s.sol \
		--sig "run(string,bytes4)" $(call shell-quote,$(CHAIN)) $(call shell-quote,$(TAG)) --rpc-url $(call shell-quote,$(RPC_URL)) --broadcast $(SIGNER)

deploy-bps-verifier: ## BpsFeeCommitteeVerifier for TAG; same config + record as deploy-verifier | caller=deployer | mode=eoa
	@test -n $(call shell-quote,$(CHAIN))   || { echo "CHAIN is required, e.g. make deploy-bps-verifier CHAIN=sepolia TAG=0x00020001"; exit 2; }
	@test -n $(call shell-quote,$(TAG))     || { echo "TAG is required (the verifier's bytes4 versionTag, e.g. TAG=0x00020001)"; exit 2; }
	@test -n $(call shell-quote,$(RPC_URL)) || { echo "RPC_URL is required (that chain's endpoint)";                exit 2; }
	@FOUNDRY_PROFILE=default OUTPUT_MODE=EOA forge script script/deploy/DeployBpsVerifier.s.sol --tc DeployBpsVerifier \
		--sig "run(string,bytes4)" $(call shell-quote,$(CHAIN)) $(call shell-quote,$(TAG)) --rpc-url $(call shell-quote,$(RPC_URL)) --broadcast $(SIGNER)

deploy-price-adapter: ## price adapter declared for TOKEN in the operator file; appends to the deployment record | caller=deployer | mode=eoa
	@test -n $(call shell-quote,$(CHAIN))   || { echo "CHAIN is required, e.g. make deploy-price-adapter CHAIN=sepolia TOKEN=0x..."; exit 2; }
	@test -n $(call shell-quote,$(TOKEN))   || { echo "TOKEN is required (the token the adapter prices; its priceAdapters[] entry is read from config)"; exit 2; }
	@test -n $(call shell-quote,$(RPC_URL)) || { echo "RPC_URL is required (that chain's endpoint)";                exit 2; }
	@FOUNDRY_PROFILE=default OUTPUT_MODE=EOA forge script script/deploy/DeployPriceAdapter.s.sol --tc DeployPriceAdapter \
		--sig "run(string,address)" $(call shell-quote,$(CHAIN)) $(call shell-quote,$(TOKEN)) --rpc-url $(call shell-quote,$(RPC_URL)) --broadcast $(SIGNER)

verify:           ## source-verify recorded contracts; ONLY=factory|resolver|verifiers|verifier:<tag>|adapters|adapter:<token> | caller=deployer | mode=n/a
	@test -n $(call shell-quote,$(CHAIN)) || { echo "CHAIN is required, e.g. make verify CHAIN=sepolia"; exit 2; }
# `origin`, not the value: an unset ONLY means "verify everything" and omits the flag,
# while ONLY= is a target the caller meant to give and forgot, so it is passed through
# empty for verify.sh to reject.
	./script/deploy/verify.sh $(call shell-quote,$(CHAIN)) $(if $(filter-out undefined,$(origin ONLY)),--only $(call shell-quote,$(ONLY)))

# ---- configure: per verifier (CHAIN + TAG; OUTPUT_MODE=EOA|SAFE) ----
apply-remote-config: ## lane remoteChainConfig on the SOURCE chain's verifier | caller=owner | mode=eoa,safe
	$(need-tag)
	$(call run-script,script/configure/ApplyRemoteChainConfigUpdates.s.sol,"run(string,bytes4)",$(CHAIN) $(TAG))

pause-lane:       ## stop new sends on a lane (router = 0 on the SOURCE verifier); writes the lane file, commit it; PAUSE_TARGET=declared pauses a mid-rotation verifier with another owner | caller=owner | mode=eoa,safe
	$(call run-lane-script,script/configure/PauseLane.s.sol,"run(string)",$(LANE))

apply-allowlists: ## lane sender allowlists on the SOURCE chain's verifier | caller=owner-or-allowlistAdmin | mode=eoa,safe
	$(need-tag)
	$(call run-script,script/configure/ApplyAllowlistUpdates.s.sol,"run(string,bytes4)",$(CHAIN) $(TAG))

apply-signature-configs: ## committee signer sets on the DEST chain's verifier | caller=owner | mode=eoa,safe
	$(need-tag)
	$(call run-script,script/configure/ApplySignatureConfigs.s.sol,"run(string,bytes4)",$(CHAIN) $(TAG))

set-dynamic-config: ## verifier { feeAggregator, allowlistAdmin } from operator config | caller=owner | mode=eoa,safe
	$(need-tag)
	$(call run-script,script/configure/SetDynamicConfig.s.sol,"run(string,bytes4)",$(CHAIN) $(TAG))

set-finality-config: ## verifier allowed-finality cap from operator config | caller=owner | mode=eoa,safe
	$(need-tag)
	$(call run-script,script/configure/SetAllowedFinalityConfig.s.sol,"run(string,bytes4)",$(CHAIN) $(TAG))

update-storage-locations: ## verifier storageLocations (caller: storageLocationsAdmin) | caller=storageLocationsAdmin | mode=eoa,safe
	$(need-tag)
	$(call run-script,script/configure/UpdateStorageLocations.s.sol,"run(string,bytes4)",$(CHAIN) $(TAG))

# ---- configure: BpsFeeCommitteeVerifier only (apply: CHAIN + TAG; remove: CHAIN + TAG + TOKEN) ----
apply-bps-config: ## bps verifier only: its pricedTokens adapters, lane bpsFeeConfig, requireAllTokensPriced; after apply-remote-config | caller=owner | mode=eoa,safe
	$(need-tag)
	$(call run-script,script/configure/ApplyBpsFeeConfig.s.sol,"run(string,bytes4)",$(CHAIN) $(TAG))

remove-price-adapter: ## bps verifier only: unregister TOKEN's adapter; delete TOKEN from the verifier's pricedTokens first | caller=owner | mode=eoa,safe
	$(need-tag)
	@test -n $(call shell-quote,$(TOKEN)) || { echo "TOKEN is required (the token whose adapter to retire)"; exit 2; }
	$(call run-script,script/configure/RemovePriceAdapter.s.sol,"run(string,bytes4,address)",$(CHAIN) $(TAG) $(TOKEN))

# ---- configure: resolver-scoped (CHAIN only) ----
apply-inbound:    ## resolver inbound map (versionTag -> verifier) for every verifier declared on this chain | caller=owner | mode=eoa,safe
	$(call run-script,script/configure/ApplyInboundImplementationUpdates.s.sol,"run(string)",$(CHAIN))

apply-outbound:   ## resolver outbound map (dest selector -> verifier) for lanes FROM this chain | caller=owner | mode=eoa,safe
	$(call run-script,script/configure/ApplyOutboundImplementationUpdates.s.sol,"run(string)",$(CHAIN))

set-fee-aggregator: ## resolver feeAggregator from operator config | caller=owner | mode=eoa,safe
	$(call run-script,script/configure/SetFeeAggregator.s.sol,"run(string)",$(CHAIN))

apply-factory-allowlist: ## factory createAndCall allowlist from operator config; prunes the bootstrap deployer | caller=owner | mode=eoa,safe
	$(call run-script,script/configure/ApplyFactoryAllowlistUpdates.s.sol,"run(string)",$(CHAIN))

# ---- ownership: owner roles (CHAIN + TARGET=verifier:<tag>|resolver|factory) ----
transfer-owner:   ## current owner PROPOSES the configured holder | caller=owner | mode=eoa,safe
	@test -n $(call shell-quote,$(TARGET)) || { echo "TARGET is required: verifier:<tag> | resolver | factory"; exit 2; }
	$(call run-script,script/ownership/TransferOwnership.s.sol,"run(string,string)",$(CHAIN) $(TARGET))

accept-owner:     ## incoming owner ACCEPTS (run with THEIR signer / Safe) | caller=incoming-owner | mode=eoa,safe
	@test -n $(call shell-quote,$(TARGET)) || { echo "TARGET is required: verifier:<tag> | resolver | factory"; exit 2; }
	$(call run-script,script/ownership/AcceptOwnership.s.sol,"run(string,string)",$(CHAIN) $(TARGET))

cancel-owner:     ## current owner clears a pending transfer | caller=owner | mode=eoa,safe
	@test -n $(call shell-quote,$(TARGET)) || { echo "TARGET is required: verifier:<tag> | resolver | factory"; exit 2; }
	$(call run-script,script/ownership/CancelOwnership.s.sol,"run(string,string)",$(CHAIN) $(TARGET))

# ---- ownership: storageLocationsAdmin (CHAIN + TAG) ----
transfer-sla:     ## current admin PROPOSES the configured storageLocationsAdmin | caller=storageLocationsAdmin | mode=eoa,safe
	$(need-tag)
	$(call run-script,script/ownership/TransferStorageLocationsAdmin.s.sol,"run(string,bytes4)",$(CHAIN) $(TAG))

accept-sla:       ## incoming admin ACCEPTS (run with THEIR signer / Safe) | caller=incoming-storageLocationsAdmin | mode=eoa,safe
	$(need-tag)
	$(call run-script,script/ownership/AcceptStorageLocationsAdmin.s.sol,"run(string,bytes4)",$(CHAIN) $(TAG))

cancel-sla:       ## current admin clears a pending transfer | caller=storageLocationsAdmin | mode=eoa,safe
	$(need-tag)
	$(call run-script,script/ownership/CancelStorageLocationsAdmin.s.sol,"run(string,bytes4)",$(CHAIN) $(TAG))

# ---- fees ----
sweep-fees:       ## withdraw fee-token balances to the aggregators | caller=any (permissionless) | mode=eoa,safe
	$(call run-script,script/fees/SweepFees.s.sol,"run(string)",$(CHAIN))

balance-report:   ## read-only fee balances (no OUTPUT_MODE, no broadcast) | caller=any | mode=n/a
	@test -n $(call shell-quote,$(CHAIN))   || { echo "CHAIN is required, e.g. make balance-report CHAIN=sepolia"; exit 2; }
	@test -n $(call shell-quote,$(RPC_URL)) || { echo "RPC_URL is required (that chain's endpoint)";               exit 2; }
	@forge script script/fees/BalanceReport.s.sol --sig "run(string)" $(call shell-quote,$(CHAIN)) --rpc-url $(call shell-quote,$(RPC_URL))

# ---- governance ----
snapshot:         ## write live roles + verifier settings to out/governance/ (read-only) | caller=any | mode=n/a
	@test -n $(call shell-quote,$(CHAIN))   || { echo "CHAIN is required, e.g. make snapshot CHAIN=sepolia"; exit 2; }
	@test -n $(call shell-quote,$(RPC_URL)) || { echo "RPC_URL is required (that chain's endpoint)";          exit 2; }
	@forge script script/governance/SnapshotOperator.s.sol \
		--sig "run(string)" $(call shell-quote,$(CHAIN)) --rpc-url $(call shell-quote,$(RPC_URL))

drift:            ## CI-schedulable; drift-check.sh exits 0 clean / 1 drift / 2 rpc-unavailable, make exits 2 on any failure | caller=any | mode=n/a
	@test -n $(call shell-quote,$(CHAIN))   || { echo "CHAIN is required, e.g. make drift CHAIN=sepolia";              exit 2; }
	@test -n $(call shell-quote,$(RPC_URL)) || { echo "RPC_URL is empty (is the chain's *_RPC_URL exported?)";        exit 2; }
	@./script/governance/drift-check.sh $(call shell-quote,$(CHAIN)) $(call shell-quote,$(RPC_URL))

deployments-doc:  ## regenerate docs/src/deployments.md from config/ | caller=any | mode=n/a
	./script/governance/deployments-report.sh

# "CI" here means an operator's own deployment repo, not this kit's CI: the check reads
# real config/deployments/ records, which an operator commits in their fork. This kit
# ships only the template, so there is nothing to check upstream; do not wire it here.
deployments-check: ## CI: fail if the doc is stale, the resolver address diverges, or a recorded rmn differs from config | caller=any | mode=n/a
	@./script/governance/deployments-report.sh --check > /dev/null

validate-config:  ## parse every config/ file + cross-checks (lanes vs chains, operator, catalog); no RPC | caller=any | mode=n/a
	forge script script/governance/ValidateConfig.s.sol --tc ValidateConfig --sig "run()"

parity-config:    ## LANE=<name>; config-vs-config only — no RPC | caller=any | mode=n/a
	@test -n $(call shell-quote,$(LANE)) || { echo "LANE is required, e.g. make parity-config LANE=sepolia-to-base_sepolia"; exit 2; }
	forge script script/governance/LaneParityCheck.s.sol --tc LaneParityCheck --sig "runConfig(string)" $(call shell-quote,$(LANE))

parity:           ## LANE=<name> SOURCE_RPC=.. DEST_RPC=..; all three legs; lane-parity-check.sh exits 0 clean / 1 mismatch / 2 rpc-unavailable, make exits 2 on any failure | caller=any | mode=n/a
	@test -n $(call shell-quote,$(LANE))       || { echo "LANE is required, e.g. make parity LANE=sepolia-to-base_sepolia"; exit 2; }
	@test -n $(call shell-quote,$(SOURCE_RPC)) || { echo "SOURCE_RPC is empty (export the source chain's RPC)";          exit 2; }
	@test -n $(call shell-quote,$(DEST_RPC))   || { echo "DEST_RPC is empty (export the dest chain's RPC)";              exit 2; }
	@./script/governance/lane-parity-check.sh $(call shell-quote,$(LANE)) $(call shell-quote,$(SOURCE_RPC)) $(call shell-quote,$(DEST_RPC))

commands-doc:     ## regenerate docs/src/commands.md from the Makefile | caller=n/a | mode=n/a
	./script/governance/commands-report.sh

commands-check:   ## CI: fail if the doc is stale, or a target is missing a help description | caller=n/a | mode=n/a
	@./script/governance/commands-report.sh --check > /dev/null
