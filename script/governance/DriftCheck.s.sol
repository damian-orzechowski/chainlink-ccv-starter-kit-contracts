// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {BpsFeeCommitteeVerifier} from "../../src/bps/BpsFeeCommitteeVerifier.sol";
import {BpsFeeConfig} from "../../src/bps/BpsFeeConfig.sol";
import {BpsConfigLib} from "../../src/lib/BpsConfigLib.sol";
import {CheckLib} from "../../src/lib/CheckLib.sol";
import {ConfigLib} from "../../src/lib/ConfigLib.sol";
import {FinalityConfigLib} from "../../src/lib/FinalityConfigLib.sol";
import {PriceAdapterLib} from "../../src/lib/PriceAdapterLib.sol";
import {ResolverMapLib} from "../../src/lib/ResolverMapLib.sol";
import {Types} from "../../src/lib/Types.sol";
import {CREATE2Factory} from "@chainlink/contracts-ccip/contracts/CREATE2Factory.sol";
import {CommitteeVerifier} from "@chainlink/contracts-ccip/contracts/ccvs/CommitteeVerifier.sol";
import {VersionedVerifierResolver} from "@chainlink/contracts-ccip/contracts/ccvs/VersionedVerifierResolver.sol";
import {BaseVerifier} from "@chainlink/contracts-ccip/contracts/ccvs/components/BaseVerifier.sol";
import {
  SignatureQuorumValidator
} from "@chainlink/contracts-ccip/contracts/ccvs/components/SignatureQuorumValidator.sol";
import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";

/// @title DriftCheck
/// @notice READ-ONLY comparison of the FULL declared config
///         (`config/operator/chains`, `config/operator/lanes`, `config/deployments`)
///         against live on-chain getters. Designed to be CI-schedulable with DISTINCT
///         exit codes for clean / drift / RPC-unavailable — see drift-check.sh,
///         which maps this script's outcome to codes 0 / 1 / 2.
///
/// @dev Convention: on ANY drift, log a line beginning with the marker `DRIFT_DETECTED`
///      and revert. A run that reaches its end logs `CHECK_COMPLETE mismatches=<n>` as
///      its last line, with or without drift. The wrapper reads both: a drift line is
///      exit 1, a run that stopped before its end with no drift line is exit 2 (an
///      RPC/connection failure, a config file that does not load), and a clean run
///      returns normally (exit 0).
///
/// @dev `run()` loads every config file before the first check. The checks live in
///      `DriftChecks` and run on a deployed instance of it, each through
///      `CheckLib.tryCheck`: a check that reverts (a recorded address holding another
///      kind of contract) is one drift, and the checks after it still run.
///
/// @dev Only the lane files that name this chain as source or dest, by alias or by chain
///      selector, are loaded.
///
/// @dev A wrong `--rpc-url` is caught before anything is read: `run()` checks the
///      connected chainid against the chain config (`ConfigLib.assertChain`), and that
///      revert carries no marker, so the wrapper reports exit 2. Once the chain matches, a
///      recorded address with no code is a bad RECORD (a broadcast that never landed, a
///      same-chainid fork deploy, another chain's file, a hand-edited entry), so it is
///      reported as drift per contract and only that
///      contract's checks are skipped: one stale entry must not silence every other
///      comparison on the chain. The code-length guard is load-bearing for a second
///      reason: a staticcall to a codeless address SUCCEEDS with empty returndata, and the
///      ensuing ABI-decode failure is not catchable by try/catch (same trap documented in
///      `BalanceReport`).
///
/// @dev Lane direction follows the same mapping the configure scripts encode, which is
///      dictated by where each value is read on-chain:
///        - signature config  -> DEST verifier,   keyed by SOURCE selector
///          (`getSignatureConfig(sourceChainSelector)`)
///        - remote chain cfg  -> SOURCE verifier, keyed by DEST selector
///          (`getRemoteChainConfig(remoteChainSelector)`)
///        - outbound impl     -> SOURCE resolver, keyed by DEST selector
///        - inbound impl      -> LOCAL resolver,  keyed by each declared verifier's versionTag
///
/// @dev Verifier-scoped checks run per RECORDED VERIFIER (`deployments/<alias>.json`
///      `verifiers` array), and the resolver maps are compared CLOSED-WORLD: an on-chain
///      inbound registration whose tag the operator file does not declare is drift (a registered
///      inbound verifier is attack surface), as is an outbound entry no lane declares.
///      Each recorded verifier's signature configs are compared CLOSED-WORLD too
///      (`getAllSignatureConfigs()`): a committee for a source selector no lane declares
///      is still a valid quorum, so it is drift. `remoteChainConfig` is NOT closed-world:
///      `BaseVerifier` keeps it in a plain mapping with no enumerating getter, so a
///      retired lane's source-side entry is invisible here (pause it with
///      `make pause-lane` before retiring the lane file).
///
/// @dev The operator file is also compared with the record (`checkUnrecorded`): a factory
///      or resolver the record does not carry, and a `verifiers[]` tag with no record
///      entry, are each one drift. Every other check skips a contract that is not recorded.
///
/// @dev One check needs no RPC: each recorded verifier's deploy-time `rmn` against the
///      chain config's (`checkRecordedRmn`). `rmn` is an immutable constructor argument
///      with no on-chain getter, and `sync-ccip-config.sh` rewrites the config side from
///      the CCIP API, so the record is the only place the two can be compared.
///
/// @dev Every recorded verifier gets one more pass, `checkBpsFees`: its kind is read from
///      the chain, and a BpsFeeCommitteeVerifier's own settings are compared. It is separate
///      from `checkAll`, so the standard path is unchanged.
///
/// @dev Recorded price adapters get `checkPriceAdapters`: each adapter's immutables read
///      back on-chain vs the args the record says it was built from. The operator file's
///      declaration vs the record is `make validate-config`'s job (no RPC needed).
///
/// Usage (direct):
///   forge script script/governance/DriftCheck.s.sol --tc DriftCheck --sig "run(string)" sepolia --rpc-url $SEPOLIA_RPC_URL
/// Usage (CI, with exit-code mapping):
///   script/governance/drift-check.sh sepolia $SEPOLIA_RPC_URL
contract DriftChecks is Script {
  /// @notice Everything `run()` reports except `checkLaneSelectors`: `checkAll`, then the
  ///         bps and price adapter passes. A check that reverts is one drift and the checks after it still run.
  function checkChain(
    Types.Deployment memory deployment,
    Types.ChainConfig memory chainConfig,
    Types.OperatorConfig memory operator,
    Types.LaneCommittee[] memory lanes,
    BpsConfigLib.LaneBpsFee[] memory laneFees,
    BpsConfigLib.VerifierBpsPolicy[] memory policies
  ) public view returns (uint256 drift) {
    drift = checkAll(deployment, chainConfig, operator, lanes);
    // Reads every recorded verifier's kind; bps settings are compared only on a BpsFeeCommitteeVerifier.
    drift += _try("bps fees check", abi.encodeCall(this.checkBpsFees, (deployment, laneFees, policies)));
    // A no-op unless the record holds price adapters.
    drift += _try("price adapters check", abi.encodeCall(this.checkPriceAdapters, (deployment)));
  }

  function checkAll(
    Types.Deployment memory deployment,
    Types.ChainConfig memory chainConfig,
    Types.OperatorConfig memory operator,
    Types.LaneCommittee[] memory lanes
  ) public view returns (uint256 drift) {
    drift += _try("reachability check", abi.encodeCall(this.checkReachability, (deployment)));
    drift += _try("unrecorded contracts check", abi.encodeCall(this.checkUnrecorded, (deployment, operator)));
    drift += _try("recorded rmn check", abi.encodeCall(this.checkRecordedRmn, (deployment, chainConfig)));
    drift += _try("roles check", abi.encodeCall(this.checkRoles, (deployment, operator)));
    drift += _try("verifier config check", abi.encodeCall(this.checkVerifierConfig, (deployment, operator)));
    drift += _try(
      "resolver implementations check", abi.encodeCall(this.checkResolverImplementations, (deployment, operator, lanes))
    );
    drift += _try("lanes check", abi.encodeCall(this.checkLanes, (deployment, operator, lanes)));
    drift += _try("signature configs check", abi.encodeCall(this.checkSignatureConfigs, (deployment, operator, lanes)));
    drift += _try("lane directions check", abi.encodeCall(this.checkLaneDirections, (operator, lanes)));
  }

  /// @dev One check through `CheckLib.tryCheck`, on this contract.
  function _try(
    string memory name,
    bytes memory check
  ) private view returns (uint256) {
    return CheckLib.tryCheck(address(this), name, check);
  }

  /// @notice Two lane files for the same direction (`ConfigLib.sameDirection`), reported
  ///         once per pair that touches this chain.
  function checkLaneDirections(
    Types.OperatorConfig memory operator,
    Types.LaneCommittee[] memory lanes
  ) public pure returns (uint256 drift) {
    for (uint256 i = 0; i < lanes.length; ++i) {
      Types.LaneConfig memory lane = lanes[i].lane;
      for (uint256 j = i + 1; j < lanes.length; ++j) {
        Types.LaneConfig memory other = lanes[j].lane;
        if (!ConfigLib.sameDirection(lane, other)) continue;
        if (!_touches(lane, operator.aliasName) && !_touches(other, operator.aliasName)) continue;
        console2.log(
          string.concat(
            "DRIFT_DETECTED lanes ",
            lane.name,
            " and ",
            other.name,
            " declare the same direction - remove one file; every configure script refuses to run until then"
          )
        );
        ++drift;
      }
    }
  }

  /// @notice Each end of a lane touching this chain whose selector is not the selector in
  ///         the chain file its alias names, or whose chain file is missing.
  function checkLaneSelectors(
    Types.OperatorConfig memory operator,
    Types.LaneCommittee[] memory lanes
  ) public view returns (uint256 drift) {
    for (uint256 i = 0; i < lanes.length; ++i) {
      Types.LaneConfig memory lane = lanes[i].lane;
      if (!_touches(lane, operator.aliasName)) continue;
      drift += _diffLaneEndpoint(lane.name, lane.source, "source");
      drift += _diffLaneEndpoint(lane.name, lane.dest, "dest");
    }
  }

  function _diffLaneEndpoint(
    string memory laneName,
    Types.LaneEndpoint memory endpoint,
    string memory side
  ) private view returns (uint256) {
    if (ConfigLib.endpointMatchesChain(endpoint)) return 0;
    console2.log(
      string.concat(
        "DRIFT_DETECTED lane ",
        laneName,
        " ",
        side,
        " chainSelector does not match ",
        ConfigLib.chainPath(endpoint.aliasName),
        " (or the file is missing) - fix the lane; every configure script refuses to run until then"
      )
    );
    return 1;
  }

  function _touches(
    Types.LaneConfig memory lane,
    string memory aliasName
  ) private pure returns (bool) {
    return _stringsEqual(lane.source.aliasName, aliasName) || _stringsEqual(lane.dest.aliasName, aliasName);
  }

  /// @notice Owners and admin/fee roles vs `config/operator/chains/<alias>.json`.
  /// @dev There is no `pendingOwner()` getter on these contracts, so a half-finished
  ///      two-step handover is invisible here; the accept leg must be confirmed by the
  ///      ceremony itself. `getPendingStorageLocationsAdmin()` DOES exist and is
  ///      reported, because a stuck pending admin is a real operational state.
  function checkRoles(
    Types.Deployment memory deployment,
    Types.OperatorConfig memory operator
  ) public view returns (uint256 drift) {
    // Role holders are per verifier: each recorded verifier is compared against ITS
    // roles entry. A recorded verifier with no entry is drift — the operator file is the
    // machine-checkable intent, and a verifier without intent cannot be checked.
    for (uint256 i = 0; i < deployment.verifiers.length; ++i) {
      string memory prefix = string.concat("verifier ", ConfigLib.tagToString(deployment.verifiers[i].versionTag), " ");
      if (!ConfigLib.hasVerifierConfigTag(operator, deployment.verifiers[i].versionTag)) {
        console2.log(
          string.concat(
            "DRIFT_DETECTED ",
            prefix,
            "has no roles entry - add a verifiers[] entry to config/operator/chains/",
            operator.aliasName,
            ".json"
          )
        );
        ++drift;
        continue;
      }
      if (!_hasCode(deployment.verifiers[i].addr)) continue; // reported by checkReachability
      Types.VerifierRoles memory expected =
      ConfigLib.verifierConfigByTag(operator, deployment.verifiers[i].versionTag).roles;

      CommitteeVerifier verifier = CommitteeVerifier(deployment.verifiers[i].addr);
      drift += _diffAddress(string.concat(prefix, "owner"), expected.owner, verifier.owner());
      drift += _diffAddress(
        string.concat(prefix, "storageLocationsAdmin"),
        expected.storageLocationsAdmin,
        verifier.getStorageLocationsAdmin()
      );

      CommitteeVerifier.DynamicConfig memory dynamicConfig = verifier.getDynamicConfig();
      drift += _diffAddress(string.concat(prefix, "feeAggregator"), expected.feeAggregator, dynamicConfig.feeAggregator);
      drift += _diffAddress(
        string.concat(prefix, "allowlistAdmin"), expected.allowlistAdmin, dynamicConfig.allowlistAdmin
      );

      address pendingAdmin = verifier.getPendingStorageLocationsAdmin();
      if (pendingAdmin != address(0)) {
        console2.log(string.concat("  NOTE ", prefix, "has a pending storageLocationsAdmin (not drift):"), pendingAdmin);
      }
    }

    if (_hasCode(deployment.resolver)) {
      VersionedVerifierResolver resolver = VersionedVerifierResolver(deployment.resolver);
      drift += _diffAddress("resolver owner", operator.resolver.roles.owner, resolver.owner());
      drift += _diffAddress(
        "resolver feeAggregator", operator.resolver.roles.feeAggregator, resolver.getFeeAggregator()
      );
    }

    if (_hasCode(deployment.factory)) {
      drift += _checkFactoryOwner(deployment, operator.factory.roles.owner);
    }

    if (_hasCode(deployment.factory)) {
      drift += _diffAddressSet(
        "factory allowlist", operator.factory.roles.allowlist, CREATE2Factory(deployment.factory).getAllowList()
      );
    }
  }

  /// @dev An unset `factory.roles.owner` means BootstrapFactory kept the deployer as owner,
  ///      so the expected owner is the deployer recorded at bootstrap
  ///      (`factoryParams.deployer`). Without either, there is no owner to compare against,
  ///      and that is drift too: skipping the check would hide an ownership change.
  function _checkFactoryOwner(
    Types.Deployment memory deployment,
    address configuredOwner
  ) private view returns (uint256) {
    address actual = CREATE2Factory(deployment.factory).owner();
    if (configuredOwner != address(0)) return _diffAddress("factory owner", configuredOwner, actual);
    address deployer = deployment.factoryParams.deployer;
    if (deployer == address(0)) {
      console2.log(
        string.concat(
          "DRIFT_DETECTED factory owner cannot be checked: factory.roles.owner is unset in ",
          ConfigLib.operatorPath(deployment.aliasName),
          " and ",
          ConfigLib.deploymentPath(deployment.aliasName),
          " records no factory deployer - set factory.roles.owner"
        )
      );
      console2.log("  actual:  ", actual);
      return 1;
    }
    return _diffAddress("factory owner (factory.roles.owner unset: the recorded deployer)", deployer, actual);
  }

  /// @notice Chain-scoped verifier state vs the deployment record + `config/operator/chains/<alias>.json`,
  ///         checked per recorded verifier.
  /// @dev `versionTag` is immutable on-chain (`BaseVerifier.i_versionTag`), so a mismatch
  ///      here is unfixable by configuration — it means the recorded address is the wrong
  ///      verifier, or the record was edited after deploy. Flagged loudly for that reason.
  function checkVerifierConfig(
    Types.Deployment memory deployment,
    Types.OperatorConfig memory operator
  ) public view returns (uint256 drift) {
    for (uint256 i = 0; i < deployment.verifiers.length; ++i) {
      if (!_hasCode(deployment.verifiers[i].addr)) continue; // reported by checkReachability
      CommitteeVerifier verifier = CommitteeVerifier(deployment.verifiers[i].addr);
      string memory prefix = string.concat("verifier ", ConfigLib.tagToString(deployment.verifiers[i].versionTag), " ");

      bytes4 onChainTag = verifier.versionTag();
      if (onChainTag != deployment.verifiers[i].versionTag) {
        console2.log(
          string.concat(
            "DRIFT_DETECTED ", prefix, "versionTag (IMMUTABLE - wrong verifier address, or record edited post-deploy)"
          )
        );
        console2.log("  expected:", ConfigLib.tagToString(deployment.verifiers[i].versionTag));
        console2.log("  actual:  ", ConfigLib.tagToString(onChainTag));
        ++drift;
      }

      // Per tag, like the roles: two live verifiers may legitimately differ.
      if (!ConfigLib.hasVerifierConfigTag(operator, deployment.verifiers[i].versionTag)) continue;
      Types.VerifierConfig memory declared = ConfigLib.verifierConfigByTag(operator, deployment.verifiers[i].versionTag);
      drift += _diffFinality(
        string.concat(prefix, "allowedFinality"),
        FinalityConfigLib.encode(declared.allowedFinality),
        verifier.getAllowedFinalityConfig()
      );
      drift += _diffStrings(
        string.concat(prefix, "storageLocations"), declared.storageLocations, verifier.getStorageLocations()
      );
    }
  }

  /// @notice Each recorded verifier's deploy-time `rmn` vs `config/chains/<alias>.json` `.rmn`.
  /// @dev `rmn` is immutable on-chain (`BaseVerifier.i_rmn`, internal, no getter), so the
  ///      record is the only witness of what each verifier was built with. A mismatch is
  ///      unfixable by configuration: either the upstream ARMProxy moved and that verifier
  ///      needs a redeploy, or the chain config is wrong. Left unflagged, the next
  ///      `deploy-verifier` would silently build a verifier on a different RMN than its
  ///      siblings. Pure record-vs-config, so it runs even for a codeless record.
  function checkRecordedRmn(
    Types.Deployment memory deployment,
    Types.ChainConfig memory chainConfig
  ) public pure returns (uint256 drift) {
    for (uint256 i = 0; i < deployment.verifiers.length; ++i) {
      drift += _diffAddress(
        string.concat(
          "verifier ",
          ConfigLib.tagToString(deployment.verifiers[i].versionTag),
          " rmn (IMMUTABLE - recorded deploy arg vs config/chains; not fixable by configuration: redeploy the verifier, or the chain config is wrong)"
        ),
        deployment.verifiers[i].rmn,
        chainConfig.rmn
      );
    }
  }

  /// @notice What the operator file declares and the deployment record does not carry:
  ///         the factory, the resolver, and each `verifiers[]` entry's tag. One drift each.
  /// @dev Record vs config, no RPC. The factory and the resolver are expected in every record.
  function checkUnrecorded(
    Types.Deployment memory deployment,
    Types.OperatorConfig memory operator
  ) public pure returns (uint256 drift) {
    if (deployment.factory == address(0)) {
      drift += _reportUnrecorded("factory", "bootstrap-factory", operator.aliasName);
    }
    if (deployment.resolver == address(0)) {
      drift += _reportUnrecorded("resolver", "deploy-resolver", operator.aliasName);
    }

    for (uint256 i = 0; i < operator.verifiers.length; ++i) {
      bytes4 tag = operator.verifiers[i].versionTag;
      if (ConfigLib.hasVerifierTag(deployment, tag)) continue;
      console2.log(
        string.concat(
          "DRIFT_DETECTED verifier ",
          ConfigLib.tagToString(tag),
          " is declared in ",
          ConfigLib.operatorPath(operator.aliasName),
          " but NOT RECORDED in ",
          ConfigLib.deploymentPath(operator.aliasName),
          " - run: make deploy-verifier (or deploy-bps-verifier) CHAIN=",
          operator.aliasName,
          " TAG=",
          ConfigLib.tagToString(tag),
          ", or delete the entry"
        )
      );
      ++drift;
    }
  }

  function _reportUnrecorded(
    string memory label,
    string memory deployTarget,
    string memory chainAlias
  ) private pure returns (uint256) {
    console2.log(
      string.concat(
        "DRIFT_DETECTED ",
        label,
        " is NOT RECORDED in ",
        ConfigLib.deploymentPath(chainAlias),
        " - its checks are skipped; run: make ",
        deployTarget,
        " CHAIN=",
        chainAlias,
        ", or restore its entry"
      )
    );
    return 1;
  }

  /// @notice Resolver inbound/outbound implementation maps vs the operator file + lanes,
  ///         compared CLOSED-WORLD in both directions.
  /// @dev Both maps come from `ResolverMapLib`, which `ApplyInbound/OutboundImplementationUpdates`
  ///      stage from. Inbound must equal exactly the operator file's `verifiers[]` tags, each
  ///      mapped to its recorded verifier: a declared tag missing on-chain is drift, and an
  ///      on-chain tag no entry declares is drift too. A declared tag with no recorded
  ///      verifier is skipped here: `checkUnrecorded` reports it.
  ///      Outbound is derived from lanes (dest selector -> verifier of the lane's
  ///      versionTag); an on-chain outbound entry no lane declares is drift.
  function checkResolverImplementations(
    Types.Deployment memory deployment,
    Types.OperatorConfig memory operator,
    Types.LaneCommittee[] memory lanes
  ) public view returns (uint256 drift) {
    if (!_hasCode(deployment.resolver)) return 0; // reported by checkUnrecorded or checkReachability

    // ---- inbound: operator file verifiers[] <-> on-chain ----
    ResolverMapLib.InboundEntry[] memory inbound = ResolverMapLib.inbound(deployment, operator);
    for (uint256 i = 0; i < inbound.length; ++i) {
      string memory tag = ConfigLib.tagToString(inbound[i].version);
      if (!inbound[i].declared) {
        console2.log(
          string.concat(
            "DRIFT_DETECTED resolver inbound impl for UNDECLARED versionTag ",
            tag,
            " (no verifiers[] entry in config/operator/chains/",
            operator.aliasName,
            ".json) - add the entry, or remove the mapping: delete its deployment record entry if it has one, then run REMOVE_UNDECLARED_INBOUND_IMPLEMENTATIONS=true make apply-inbound CHAIN=",
            operator.aliasName
          )
        );
        console2.log("  actual:", inbound[i].actual);
        ++drift;
      } else if (!inbound[i].recorded) {
        continue; // reported by checkUnrecorded
      } else {
        drift += _diffAddress(
          string.concat("resolver inbound impl for versionTag ", tag), inbound[i].expected, inbound[i].actual
        );
      }
    }

    // ---- outbound: lanes <-> on-chain ----
    ResolverMapLib.OutboundEntry[] memory outbound =
      ResolverMapLib.outbound(deployment, _laneConfigs(lanes), operator.aliasName);
    for (uint256 i = 0; i < outbound.length; ++i) {
      if (!outbound[i].declared) {
        console2.log(
          string.concat(
            "DRIFT_DETECTED resolver outbound impl for a dest selector no lane declares - remove it: REMOVE_UNDECLARED_OUTBOUND_IMPLEMENTATIONS=true make apply-outbound CHAIN=",
            operator.aliasName
          )
        );
        console2.log("  dest selector:", outbound[i].destChainSelector);
        console2.log("  actual:", outbound[i].actual);
        ++drift;
      } else if (!outbound[i].recorded) {
        console2.log(
          string.concat(
            "DRIFT_DETECTED lane ",
            outbound[i].lane,
            " versionTag ",
            ConfigLib.tagToString(outbound[i].versionTag),
            " has no recorded verifier - run: make deploy-verifier CHAIN=",
            operator.aliasName,
            " TAG=",
            ConfigLib.tagToString(outbound[i].versionTag)
          )
        );
        ++drift;
      } else {
        drift += _diffAddress(
          string.concat("resolver outbound impl for lane ", outbound[i].lane), outbound[i].expected, outbound[i].actual
        );
      }
    }
  }

  function _laneConfigs(
    Types.LaneCommittee[] memory lanes
  ) private pure returns (Types.LaneConfig[] memory configs) {
    configs = new Types.LaneConfig[](lanes.length);
    for (uint256 i = 0; i < lanes.length; ++i) {
      configs[i] = lanes[i].lane;
    }
  }

  /// @notice Every recorded verifier's on-chain signature configs vs the lanes, compared
  ///         CLOSED-WORLD: on-chain -> lanes. (lanes -> on-chain is `checkLanes`.)
  /// @dev A committee is declared for a verifier only by a lane whose DEST is this chain
  ///      and whose versionTag is that verifier's. Anything else on-chain is a signer set
  ///      that still forms a valid quorum for its source selector, typically left behind
  ///      by a lane file moved out of `config/operator/lanes/` or repinned to another tag.
  ///      The fix is `REMOVE_UNDECLARED_SIGNATURE_CONFIGS=true make apply-signature-configs`.
  function checkSignatureConfigs(
    Types.Deployment memory deployment,
    Types.OperatorConfig memory operator,
    Types.LaneCommittee[] memory lanes
  ) public view returns (uint256 drift) {
    for (uint256 i = 0; i < deployment.verifiers.length; ++i) {
      if (!_hasCode(deployment.verifiers[i].addr)) continue; // reported by checkReachability
      bytes4 tag = deployment.verifiers[i].versionTag;
      SignatureQuorumValidator.SignatureConfig[] memory onChain =
        SignatureQuorumValidator(deployment.verifiers[i].addr).getAllSignatureConfigs();
      for (uint256 j = 0; j < onChain.length; ++j) {
        bool declared = false;
        for (uint256 k = 0; k < lanes.length; ++k) {
          Types.LaneConfig memory lane = lanes[k].lane;
          if (
            _stringsEqual(lane.dest.aliasName, operator.aliasName) && lane.versionTag == tag
              && lane.source.chainSelector == onChain[j].sourceChainSelector
          ) declared = true;
        }
        if (!declared) {
          console2.log(
            string.concat(
              "DRIFT_DETECTED verifier ",
              ConfigLib.tagToString(tag),
              " signature config for a source selector no lane declares - remove it: REMOVE_UNDECLARED_SIGNATURE_CONFIGS=true make apply-signature-configs CHAIN=",
              operator.aliasName,
              " TAG=",
              ConfigLib.tagToString(tag)
            )
          );
          console2.log("  source selector:", onChain[j].sourceChainSelector);
          console2.log("  threshold / signers:", onChain[j].threshold, onChain[j].signers.length);
          ++drift;
        }
      }
    }
  }

  /// @notice Per-lane verifier state vs `config/operator/lanes/*.json`, direction-aware. Each
  ///         lane is checked on the verifier serving ITS versionTag; a tag with no
  ///         recorded verifier is reported once per leg and the leg skipped.
  /// @dev A leg the verifier holds nothing for (threshold 0 inbound, gasForVerification 0
  ///      outbound) is one drift, and that leg's fields are not compared.
  function checkLanes(
    Types.Deployment memory deployment,
    Types.OperatorConfig memory operator,
    Types.LaneCommittee[] memory lanes
  ) public view returns (uint256 drift) {
    for (uint256 i = 0; i < lanes.length; ++i) {
      Types.LaneConfig memory lane = lanes[i].lane;
      string memory lanePrefix = string.concat("lane ", lane.name, " ");

      bool touchesThisChain = _stringsEqual(lane.dest.aliasName, operator.aliasName)
        || _stringsEqual(lane.source.aliasName, operator.aliasName);
      if (!touchesThisChain) continue;

      if (!ConfigLib.hasVerifierTag(deployment, lane.versionTag)) {
        console2.log(
          string.concat(
            "DRIFT_DETECTED ",
            lanePrefix,
            "versionTag ",
            ConfigLib.tagToString(lane.versionTag),
            " has no recorded verifier on this chain - run: make deploy-verifier CHAIN=",
            operator.aliasName,
            " TAG=",
            ConfigLib.tagToString(lane.versionTag)
          )
        );
        ++drift;
        continue;
      }
      CommitteeVerifier verifier = CommitteeVerifier(ConfigLib.verifierByTag(deployment, lane.versionTag));
      if (!_hasCode(address(verifier))) continue; // reported by checkReachability

      // Inbound leg: the signer set that verifies messages ARRIVING from lane.source
      // lives on this chain only when this chain is the destination.
      if (_stringsEqual(lane.dest.aliasName, operator.aliasName)) {
        (address[] memory signers, uint8 threshold) = verifier.getSignatureConfig(lane.source.chainSelector);
        // SignatureQuorumValidator never stores a zero threshold for a configured source.
        if (threshold == 0) {
          console2.log(
            string.concat(
              "DRIFT_DETECTED ",
              lanePrefix,
              "has NO SIGNATURE CONFIG on-chain for its source selector - run: make apply-signature-configs CHAIN=",
              operator.aliasName,
              " TAG=",
              ConfigLib.tagToString(lane.versionTag)
            )
          );
          console2.log("  source selector:", lane.source.chainSelector);
          console2.log(
            "  declared threshold / signers:", lanes[i].committee.threshold, lanes[i].committee.signers.length
          );
          ++drift;
        } else {
          drift += _diffUint(string.concat(lanePrefix, "threshold"), lanes[i].committee.threshold, threshold);
          drift += _diffAddressSet(string.concat(lanePrefix, "signers"), lanes[i].committee.signers, signers);
        }
      }

      // Outbound leg: routing/fee/gas for messages LEAVING to lane.dest lives on this
      // chain only when this chain is the source.
      if (_stringsEqual(lane.source.aliasName, operator.aliasName)) {
        (BaseVerifier.RemoteChainConfigArgs memory remote, address[] memory senders) =
          verifier.getRemoteChainConfig(lane.dest.chainSelector);
        // BaseVerifier never stores a zero gasForVerification for a configured destination.
        if (remote.gasForVerification == 0) {
          console2.log(
            string.concat(
              "DRIFT_DETECTED ",
              lanePrefix,
              "has NO REMOTE CHAIN CONFIG on-chain for its dest selector - run: make apply-remote-config CHAIN=",
              operator.aliasName,
              " TAG=",
              ConfigLib.tagToString(lane.versionTag)
            )
          );
          console2.log("  dest selector:", lane.dest.chainSelector);
          ++drift;
          continue;
        }
        drift += _diffAddress(string.concat(lanePrefix, "router"), lane.remote.router, address(remote.router));
        drift += _diffBool(
          string.concat(lanePrefix, "allowlistEnabled"), lane.allowlist.allowlistEnabled, remote.allowlistEnabled
        );
        drift += _diffAddressSet(string.concat(lanePrefix, "allowedSenders"), lane.allowlist.allowedSenders, senders);
        drift += _diffUint(string.concat(lanePrefix, "feeUSDCents"), lane.remote.feeUSDCents, remote.feeUSDCents);
        drift += _diffUint(
          string.concat(lanePrefix, "gasForVerification"), lane.remote.gasForVerification, remote.gasForVerification
        );
        drift += _diffUint(
          string.concat(lanePrefix, "payloadSizeBytes"), lane.remote.payloadSizeBytes, remote.payloadSizeBytes
        );
      }
    }
  }

  /// @notice The bps-only state of every recorded BpsFeeCommitteeVerifier vs config:
  ///         requireAllTokensPriced vs its verifier entry, each `pricedTokens` entry vs the
  ///         verifier's token -> adapter mapping, and each lane leaving this chain under
  ///         its tag vs the fee config keyed by the lane's destination. An absent
  ///         `bpsFeeConfig` / `requireAllTokensPriced` / `pricedTokens` expects the
  ///         contract default.
  /// @dev The token -> adapter mapping cannot be enumerated on-chain, so beyond the tokens
  ///      an entry lists, only tokens the record has an adapter for are compared: one the
  ///      entry does not list is expected to have no adapter on that verifier. A verifier's
  ///      kind is read from the chain; a record naming the other kind is one drift. Bps
  ///      settings declared for a stock CommitteeVerifier can never be applied,
  ///      so they count as drift too.
  function checkBpsFees(
    Types.Deployment memory deployment,
    BpsConfigLib.LaneBpsFee[] memory laneFees,
    BpsConfigLib.VerifierBpsPolicy[] memory policies
  ) public view returns (uint256 drift) {
    for (uint256 i = 0; i < deployment.verifiers.length; ++i) {
      Types.VerifierDeployment memory entry = deployment.verifiers[i];
      string memory prefix = string.concat("verifier ", ConfigLib.tagToString(entry.versionTag), " ");
      bool declaredRequireAll = BpsConfigLib.requireAllTokensPricedFor(policies, entry.versionTag);
      BpsConfigLib.PricedToken[] memory priced = BpsConfigLib.pricedTokensFor(policies, entry.versionTag);

      if (!_hasCode(entry.addr)) continue; // reported by checkReachability
      bool isBps = BpsConfigLib.isLiveBps(entry.addr);
      string memory mismatch = BpsConfigLib.kindMismatchError(entry, isBps);
      if (bytes(mismatch).length != 0) {
        console2.log(string.concat("DRIFT_DETECTED ", mismatch));
        ++drift;
      }

      if (!isBps) {
        drift += _bpsDeclaredOnStockVerifier(
          deployment.aliasName, entry.versionTag, declaredRequireAll, priced.length != 0, laneFees
        );
        continue;
      }

      BpsFeeCommitteeVerifier bps = BpsFeeCommitteeVerifier(entry.addr);
      drift += _diffBool(
        string.concat(prefix, "requireAllTokensPriced"), declaredRequireAll, bps.requireAllTokensPriced()
      );

      for (uint256 j = 0; j < priced.length; ++j) {
        drift += _diffAddress(
          string.concat(prefix, "price adapter for token ", vm.toString(priced[j].token)),
          priced[j].adapter,
          address(bps.getPriceAdapter(priced[j].token))
        );
      }
      for (uint256 j = 0; j < deployment.priceAdapters.length; ++j) {
        address token = deployment.priceAdapters[j].args.token;
        if (ConfigLib.priceAdapterTokenSeenBefore(deployment, j)) continue;
        if (BpsConfigLib.adapterFor(priced, token) != address(0)) continue;
        drift += _diffAddress(
          string.concat(prefix, "price adapter for token not in pricedTokens ", vm.toString(token)),
          address(0),
          address(bps.getPriceAdapter(token))
        );
      }

      for (uint256 j = 0; j < laneFees.length; ++j) {
        if (!_appliesTo(laneFees[j], deployment.aliasName, entry.versionTag)) continue;
        drift += _diffFeeConfig(
          string.concat("lane ", laneFees[j].laneName, " bpsFeeConfig"),
          laneFees[j].fee,
          bps.getFeeConfig(laneFees[j].destSelector)
        );
      }
    }
  }

  /// @notice Each recorded price adapter's on-chain getters vs its recorded args, one drift
  ///         per differing field. An adapter that is not one of the two known kinds (or
  ///         prices another token) is one drift: its args cannot be read back.
  /// @dev Adapters are immutable, so drift here never means "someone changed it": it
  ///      means the record names the wrong address, or was edited after the deploy.
  ///      A codeless adapter is one drift and the rest are still checked.
  function checkPriceAdapters(
    Types.Deployment memory deployment
  ) public view returns (uint256 drift) {
    for (uint256 i = 0; i < deployment.priceAdapters.length; ++i) {
      Types.PriceAdapterDeployment memory recorded = deployment.priceAdapters[i];
      string memory label =
        string.concat("price adapter ", vm.toString(recorded.addr), " for token ", vm.toString(recorded.args.token));
      if (!_hasCode(recorded.addr)) {
        console2.log(
          string.concat(
            "DRIFT_DETECTED ",
            label,
            " has NO CODE at its recorded address (stale or wrong-chain record in config/deployments) - its checks are skipped"
          )
        );
        ++drift;
        continue;
      }
      (bool known, Types.PriceAdapterConfig memory live) = PriceAdapterLib.describe(recorded.addr);
      if (!known) {
        console2.log(
          string.concat(
            "DRIFT_DETECTED ",
            label,
            " is not a ",
            ConfigLib.L1_PRICE_ADAPTER,
            " or ",
            ConfigLib.L2_PRICE_ADAPTER,
            " (recorded as ",
            recorded.args.contractName,
            ")"
          )
        );
        ++drift;
        continue;
      }
      string[] memory fields = PriceAdapterLib.diff(recorded.args, live);
      for (uint256 j = 0; j < fields.length; ++j) {
        console2.log(string.concat("DRIFT_DETECTED ", label, " (recorded != on-chain): ", fields[j]));
      }
      drift += fields.length;
    }
  }

  /// @dev Bps settings aimed at a stock CommitteeVerifier: each one is drift.
  function _bpsDeclaredOnStockVerifier(
    string memory chainAlias,
    bytes4 tag,
    bool declaredRequireAll,
    bool declaredPricedTokens,
    BpsConfigLib.LaneBpsFee[] memory laneFees
  ) private pure returns (uint256 drift) {
    string memory suffix =
      string.concat(" - verifier ", ConfigLib.tagToString(tag), " is not a BpsFeeCommitteeVerifier");
    if (declaredRequireAll) {
      console2.log(string.concat("DRIFT_DETECTED requireAllTokensPriced declared", suffix));
      ++drift;
    }
    if (declaredPricedTokens) {
      console2.log(string.concat("DRIFT_DETECTED pricedTokens declared", suffix));
      ++drift;
    }
    for (uint256 j = 0; j < laneFees.length; ++j) {
      if (!_appliesTo(laneFees[j], chainAlias, tag) || !BpsConfigLib.isDeclared(laneFees[j].fee)) continue;
      console2.log(string.concat("DRIFT_DETECTED lane ", laneFees[j].laneName, " declares a bpsFeeConfig", suffix));
      ++drift;
    }
  }

  function _appliesTo(
    BpsConfigLib.LaneBpsFee memory lane,
    string memory chainAlias,
    bytes4 tag
  ) private pure returns (bool) {
    return _stringsEqual(lane.sourceAlias, chainAlias) && lane.versionTag == tag;
  }

  function _diffFeeConfig(
    string memory label,
    BpsFeeConfig memory expected,
    BpsFeeConfig memory actual
  ) private pure returns (uint256) {
    if (BpsConfigLib.feeConfigEq(expected, actual)) return 0;
    console2.log(string.concat("DRIFT_DETECTED ", label));
    console2.log("  expected:", _describeFee(expected));
    console2.log("  actual:  ", _describeFee(actual));
    return 1;
  }

  function _describeFee(
    BpsFeeConfig memory fee
  ) private pure returns (string memory) {
    return string.concat(
      "enabled=",
      vm.toString(fee.enabled),
      " feeBps=",
      vm.toString(uint256(fee.feeBps)),
      " minFeeUSDCents=",
      vm.toString(uint256(fee.minFeeUSDCents)),
      " capUSDCents=",
      vm.toString(uint256(fee.capUSDCents))
    );
  }

  /// @notice Every recorded address has code on the connected chain.
  /// @dev Runs after `run()` has matched the chainid, so a codeless address here is a bad
  ///      record, not a bad RPC: it is drift, and every other check skips that contract
  ///      (see the contract-level notes) instead of the whole run aborting.
  function checkReachability(
    Types.Deployment memory deployment
  ) public view returns (uint256 drift) {
    for (uint256 i = 0; i < deployment.verifiers.length; ++i) {
      if (_hasCode(deployment.verifiers[i].addr)) continue;
      console2.log(
        string.concat(
          "DRIFT_DETECTED verifier ",
          ConfigLib.tagToString(deployment.verifiers[i].versionTag),
          " has NO CODE at its recorded address (stale or wrong-chain record in config/deployments) - its checks are skipped"
        )
      );
      console2.log("  recorded:", deployment.verifiers[i].addr);
      ++drift;
    }
    drift += _reportCodeless("resolver", deployment.resolver);
    drift += _reportCodeless("factory", deployment.factory);
    drift += _reportCodeless("batchPrecondition", deployment.batchPrecondition);
  }

  /// @dev An unrecorded (zero) resolver, factory or BatchPrecondition is not drift; a recorded one with no code is.
  function _reportCodeless(
    string memory label,
    address recorded
  ) private view returns (uint256) {
    if (recorded == address(0) || _hasCode(recorded)) return 0;
    console2.log(
      string.concat(
        "DRIFT_DETECTED ",
        label,
        " has NO CODE at its recorded address (stale or wrong-chain record in config/deployments) - its checks are skipped"
      )
    );
    console2.log("  recorded:", recorded);
    return 1;
  }

  function _hasCode(
    address target
  ) private view returns (bool) {
    return target.code.length != 0;
  }

  // ---------------------------------------------------------------------------
  //  comparators — each logs the marker and returns 1 on mismatch, else 0
  // ---------------------------------------------------------------------------
  function _diffAddress(
    string memory label,
    address expected,
    address actual
  ) private pure returns (uint256) {
    if (expected == actual) return 0;
    console2.log(string.concat("DRIFT_DETECTED ", label));
    console2.log("  expected:", expected);
    console2.log("  actual:  ", actual);
    return 1;
  }

  function _diffUint(
    string memory label,
    uint256 expected,
    uint256 actual
  ) private pure returns (uint256) {
    if (expected == actual) return 0;
    console2.log(string.concat("DRIFT_DETECTED ", label));
    console2.log("  expected:", expected);
    console2.log("  actual:  ", actual);
    return 1;
  }

  function _diffBool(
    string memory label,
    bool expected,
    bool actual
  ) private pure returns (uint256) {
    if (expected == actual) return 0;
    console2.log(string.concat("DRIFT_DETECTED ", label));
    console2.log("  expected:", expected);
    console2.log("  actual:  ", actual);
    return 1;
  }

  /// @dev Prints each side in words too: the hex alone does not show which requests the
  ///      on-chain value admits, and a reserved bit set by other tooling is only visible there.
  function _diffFinality(
    string memory label,
    bytes4 expected,
    bytes4 actual
  ) private pure returns (uint256) {
    if (expected == actual) return 0;
    console2.log(string.concat("DRIFT_DETECTED ", label));
    console2.log("  expected:", ConfigLib.tagToString(expected), FinalityConfigLib.describe(expected));
    console2.log("  actual:  ", ConfigLib.tagToString(actual), FinalityConfigLib.describe(actual));
    return 1;
  }

  /// @dev Storage locations are a plain `string[]` on-chain (`BaseVerifier.s_storageLocations`,
  ///      cleared and re-pushed on every update), so ORDER is meaningful and compared.
  function _diffStrings(
    string memory label,
    string[] memory expected,
    string[] memory actual
  ) private pure returns (uint256) {
    bool same = expected.length == actual.length;
    for (uint256 i = 0; same && i < expected.length; ++i) {
      if (!_stringsEqual(expected[i], actual[i])) same = false;
    }
    if (same) return 0;
    console2.log(string.concat("DRIFT_DETECTED ", label));
    console2.log("  expected count:", expected.length);
    console2.log("  actual count:  ", actual.length);
    return 1;
  }

  /// @dev The on-chain signer set is an EnumerableSet, so its iteration order is
  ///      insertion order and carries no meaning — compared as a SET, not a list.
  ///      (Ordering only matters for the signatures supplied at verification time.)
  function _diffAddressSet(
    string memory label,
    address[] memory expected,
    address[] memory actual
  ) private pure returns (uint256) {
    uint256 mismatches = 0;
    for (uint256 i = 0; i < expected.length; ++i) {
      if (!_contains(actual, expected[i])) {
        if (mismatches++ == 0) console2.log(string.concat("DRIFT_DETECTED ", label));
        console2.log("  in config, MISSING on-chain:", expected[i]);
      }
    }
    for (uint256 i = 0; i < actual.length; ++i) {
      if (!_contains(expected, actual[i])) {
        if (mismatches++ == 0) console2.log(string.concat("DRIFT_DETECTED ", label));
        console2.log("  on-chain, NOT in config:    ", actual[i]);
      }
    }
    if (mismatches == 0) return 0;
    console2.log("  expected count:", expected.length);
    console2.log("  actual count:  ", actual.length);
    return 1;
  }

  function _contains(
    address[] memory set,
    address needle
  ) private pure returns (bool) {
    for (uint256 i = 0; i < set.length; ++i) {
      if (set[i] == needle) return true;
    }
    return false;
  }

  function _stringsEqual(
    string memory left,
    string memory right
  ) private pure returns (bool) {
    return keccak256(bytes(left)) == keccak256(bytes(right));
  }
}

/// @notice The script entry. `run()` loads the config, runs `checkChain` on a deployed
///         `DriftChecks`, and ends with the `CHECK_COMPLETE` line.
contract DriftCheck is DriftChecks {
  error DriftDetected(uint256 count);

  function run(
    string calldata chainAlias
  ) external {
    ConfigLib.assertChain(chainAlias);
    Types.ChainConfig memory chainConfig = ConfigLib.readChain(chainAlias);
    Types.Deployment memory deployment = ConfigLib.readDeployment(chainAlias);
    Types.OperatorConfig memory operator = ConfigLib.readOperator(chainAlias);
    Types.LaneCommittee[] memory lanes = ConfigLib.readLaneCommitteesForChain(chainAlias);
    BpsConfigLib.LaneBpsFee[] memory laneFees = BpsConfigLib.readLaneBpsFeesForChain(chainAlias);
    BpsConfigLib.VerifierBpsPolicy[] memory policies = BpsConfigLib.readVerifierPolicies(chainAlias);

    console2.log("[DriftCheck] chain:", chainAlias);
    console2.log("  lanes considered:", lanes.length);

    DriftChecks checks = new DriftChecks();
    vm.allowCheatcodes(address(checks));
    uint256 drift = checks.checkChain(deployment, chainConfig, operator, lanes, laneFees, policies);
    drift += CheckLib.tryCheck(
      address(checks), "lane selectors check", abi.encodeCall(checks.checkLaneSelectors, (operator, lanes))
    );

    if (drift > 0) {
      console2.log("DRIFT_DETECTED total mismatches:", drift);
    } else {
      console2.log("[DriftCheck] clean:", chainAlias);
    }
    CheckLib.logComplete(drift);
    if (drift > 0) revert DriftDetected(drift);
  }
}
