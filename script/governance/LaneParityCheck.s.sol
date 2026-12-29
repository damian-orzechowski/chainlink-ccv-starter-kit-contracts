// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {BpsFeeConfig} from "../../src/bps/BpsFeeConfig.sol";
import {BpsConfigLib} from "../../src/lib/BpsConfigLib.sol";
import {CheckLib} from "../../src/lib/CheckLib.sol";
import {ConfigLib} from "../../src/lib/ConfigLib.sol";
import {Types} from "../../src/lib/Types.sol";
import {DriftChecks} from "./DriftCheck.s.sol";
import {CommitteeVerifier} from "@chainlink/contracts-ccip/contracts/ccvs/CommitteeVerifier.sol";
import {VersionedVerifierResolver} from "@chainlink/contracts-ccip/contracts/ccvs/VersionedVerifierResolver.sol";
import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";

/// @title LaneParityCheck
/// @notice READ-ONLY check of the invariants a lane must satisfy ACROSS its two chains.
///         `DriftCheck` asks "does chain X match X's config?" — one alias, one RPC. It
///         cannot ask "are A's half and B's half mutually consistent?", and a lane whose
///         halves disagree passes drift on both sides while every message fails on first
///         use.
///
/// @dev `remoteChainConfig` is keyed by DEST selector and lives on the SOURCE chain. The
///      signer set is declared in the SOURCE chain's operator config and applied on the
///      DEST chain, keyed by the source selector.
/// @dev The source leg's per-lane verifier state (remote chain config, allowlist, bps
///      settings) is compared by `DriftChecks`' own `checkLanes` and `checkBpsFees`, run
///      on an instance `LaneParityChecks` deploys and scoped to the lane.
/// @dev Emits the same `DRIFT_DETECTED` marker as `DriftCheck` and ends each leg with the
///      same `CHECK_COMPLETE mismatches=<n>` line, so one wrapper shape covers both. The
///      checks live in `LaneParityChecks`; the source and dest legs run theirs on a
///      deployed instance through `CheckLib.tryCheck`, so a check that reverts (an
///      unrecorded or unreachable verifier, another kind of contract at a recorded
///      address) is one mismatch. A wrong RPC or a config file that does not load stops
///      the leg before its end (exit 2, not 1).
///
/// Usage:
///   forge script script/governance/LaneParityCheck.s.sol --tc LaneParityCheck --sig "runConfig(string)" <lane>
///   forge script script/governance/LaneParityCheck.s.sol --tc LaneParityCheck --sig "runSource(string)" <lane> --rpc-url $SOURCE_RPC
///   forge script script/governance/LaneParityCheck.s.sol --tc LaneParityCheck --sig "runDest(string)"   <lane> --rpc-url $DEST_RPC
///   script/governance/lane-parity-check.sh <lane> $SOURCE_RPC $DEST_RPC
contract LaneParityChecks is Script {
  DriftChecks private immutable i_driftChecks;

  constructor() {
    i_driftChecks = new DriftChecks();
    vm.allowCheatcodes(address(i_driftChecks));
  }

  // ===========================================================================
  //  TIER 1 — config vs config. No RPC. Runs anywhere.
  // ===========================================================================

  /// @notice Invariants derivable from committed files alone. Takes structs so CI and
  ///         tests can call it without file fixtures.
  function checkConfigParity(
    Types.LaneConfig memory lane,
    Types.ChainConfig memory sourceChain,
    Types.ChainConfig memory destChain,
    Types.Deployment memory sourceDeployment,
    Types.Deployment memory destDeployment
  ) public pure returns (uint256 mismatches) {
    mismatches = checkLaneConfig(lane, sourceChain, destChain);
    mismatches += checkRecordedDeployments(lane, sourceDeployment, destDeployment);
  }

  /// @notice The config-vs-config half: needs no deployment records, so it also gates a
  ///         lane before anything is deployed.
  function checkLaneConfig(
    Types.LaneConfig memory lane,
    Types.ChainConfig memory sourceChain,
    Types.ChainConfig memory destChain
  ) public pure returns (uint256 mismatches) {
    mismatches += checkLaneSelectors(lane, sourceChain, destChain);

    // BaseVerifier reverts DestGasCannotBeZero regardless of the router value.
    if (lane.remote.gasForVerification == 0) mismatches += _report("lane gasForVerification is zero");

    // router == 0 is the outbound kill switch: a valid state, so NOTE not mismatch.
    if (lane.remote.router == address(0)) {
      console2.log("  NOTE lane router is zero: outbound is PAUSED for this lane (not a mismatch)");
    }
    string memory routerError = ConfigLib.laneRouterError(lane, sourceChain);
    if (bytes(routerError).length != 0) mismatches += _report(routerError);
  }

  /// @notice The record half as `runConfig` applies it. No record on either chain is the
  ///         pre-deploy state: a NOTE, and nothing is compared. A record on one chain only
  ///         is a mismatch, and the recorded side is still checked for this lane.
  function checkDeploymentRecords(
    Types.LaneConfig memory lane,
    Types.Deployment memory sourceDeployment,
    Types.Deployment memory destDeployment,
    bool sourceRecorded,
    bool destRecorded
  ) public pure returns (uint256 mismatches) {
    if (sourceRecorded && destRecorded) return checkRecordedDeployments(lane, sourceDeployment, destDeployment);
    if (!sourceRecorded && !destRecorded) {
      console2.log("  NOTE no deployment record on either chain (pre-deploy): record checks skipped");
      return 0;
    }
    if (sourceRecorded) {
      mismatches += _reportUnrecorded(lane.dest.aliasName, "dest", "source");
      mismatches += _checkRecordedSide(lane, sourceDeployment, "source");
    } else {
      mismatches += _reportUnrecorded(lane.source.aliasName, "source", "dest");
      mismatches += _checkRecordedSide(lane, destDeployment, "dest");
    }
  }

  /// @notice The record half: what deploy wrote must cover this lane on both sides.
  function checkRecordedDeployments(
    Types.LaneConfig memory lane,
    Types.Deployment memory sourceDeployment,
    Types.Deployment memory destDeployment
  ) public pure returns (uint256 mismatches) {
    // Identical salt is necessary but not sufficient (factory address and initcode must
    // match too), so the recorded addresses are compared as well.
    mismatches += _diffAddress(
      "recorded resolver address must be identical", sourceDeployment.resolver, destDeployment.resolver
    );
    if (sourceDeployment.resolver != address(0) && destDeployment.resolver != address(0)) {
      mismatches += _diffBytes32(
        "recorded resolver salt must be identical",
        sourceDeployment.resolverParams.salt,
        destDeployment.resolverParams.salt
      );
    }

    // The lane's verifier must be deployed on BOTH endpoints: the tag in
    // `verifierResults` originates on the source, and the dest verifier rejects any tag
    // != its own immutable tag — so each side needs a verifier deployed for THIS tag.
    mismatches += _checkRecordedSide(lane, sourceDeployment, "source");
    mismatches += _checkRecordedSide(lane, destDeployment, "dest");
  }

  /// @dev One side's record covers the lane: a verifier for its tag and a resolver.
  function _checkRecordedSide(
    Types.LaneConfig memory lane,
    Types.Deployment memory deployment,
    string memory side
  ) private pure returns (uint256 mismatches) {
    if (!ConfigLib.hasVerifierTag(deployment, lane.versionTag)) {
      mismatches += _report(
        string.concat(side, " records no verifier for lane versionTag ", ConfigLib.tagToString(lane.versionTag))
      );
    }
    if (deployment.resolver == address(0)) mismatches += _report(string.concat(side, " resolver not recorded"));
  }

  function _reportUnrecorded(
    string memory aliasName,
    string memory side,
    string memory otherSide
  ) private pure returns (uint256) {
    return _report(
      string.concat(
        "no deployment record for ",
        side,
        ": ",
        ConfigLib.deploymentPath(aliasName),
        " does not exist, but the ",
        otherSide,
        " record does - deploy ",
        aliasName,
        " or fix the file name"
      )
    );
  }

  /// @notice Each lane selector against its chain config's.
  function checkLaneSelectors(
    Types.LaneConfig memory lane,
    Types.ChainConfig memory sourceChain,
    Types.ChainConfig memory destChain
  ) public pure returns (uint256 mismatches) {
    // A stale selector registers the outbound implementation under a key no message arrives with.
    mismatches += _diffUint(
      "source selector: lane vs chain config", sourceChain.chainSelector, lane.source.chainSelector
    );
    mismatches += _diffUint("dest selector: lane vs chain config", destChain.chainSelector, lane.dest.chainSelector);
  }

  // ===========================================================================
  //  TIER 2 — on-chain, one chain per leg
  // ===========================================================================

  /// @notice Source-side invariants, keyed by DEST selector. All checks target the
  ///         verifier serving the LANE's versionTag. The verifier's per-lane state is
  ///         compared by `DriftChecks.checkLanes` (remote chain config, allowlist) and
  ///         `DriftChecks.checkBpsFees` (fee config, requireAllTokensPriced, price adapters),
  ///         each given only this lane and this verifier.
  function checkSourceSide(
    Types.LaneConfig memory lane,
    Types.Deployment memory sourceDeployment,
    BpsFeeConfig memory laneFee,
    BpsConfigLib.VerifierBpsPolicy[] memory policies
  ) public view returns (uint256 mismatches) {
    address verifier = ConfigLib.verifierByTag(sourceDeployment, lane.versionTag);
    _assertReachable(verifier, sourceDeployment.resolver, "source");

    address outbound = _outboundImplementation(sourceDeployment.resolver, lane.dest.chainSelector);
    mismatches += _diffAddress("source outbound implementation for dest selector", verifier, outbound);

    bytes4 sourceTag = CommitteeVerifier(verifier).versionTag();
    if (sourceTag != lane.versionTag) {
      console2.log(
        "DRIFT_DETECTED source verifier tag != lane tag (IMMUTABLE - messages leave with the verifier's tag)"
      );
      console2.log("  lane:  ", ConfigLib.tagToString(lane.versionTag));
      console2.log("  source:", ConfigLib.tagToString(sourceTag));
      ++mismatches;
    }

    Types.OperatorConfig memory source;
    source.aliasName = lane.source.aliasName;
    Types.LaneCommittee[] memory lanes = new Types.LaneCommittee[](1);
    lanes[0].lane = lane;
    mismatches += i_driftChecks.checkLanes(sourceDeployment, source, lanes);

    Types.Deployment memory scoped;
    scoped.aliasName = lane.source.aliasName;
    scoped.verifiers = new Types.VerifierDeployment[](1);
    scoped.verifiers[0] = _verifierEntry(sourceDeployment, lane.versionTag);
    scoped.priceAdapters = sourceDeployment.priceAdapters;
    BpsConfigLib.LaneBpsFee[] memory laneFees = new BpsConfigLib.LaneBpsFee[](1);
    laneFees[0] = BpsConfigLib.LaneBpsFee({
      laneName: lane.name,
      sourceAlias: lane.source.aliasName,
      destSelector: lane.dest.chainSelector,
      versionTag: lane.versionTag,
      fee: laneFee
    });
    mismatches += i_driftChecks.checkBpsFees(scoped, laneFees, policies);
  }

  /// @notice Destination-side invariants. The signer set is keyed by source selector and
  ///         the inbound implementation by the lane's `versionTag`; both live on the
  ///         dest verifier recorded for that tag.
  /// @dev Lane-scoped by design, so it does NOT enumerate the dest verifier's other
  ///      signature configs: a retired lane has no file to name here, and an orphan from
  ///      another lane would fail this lane's parity for a reason it does not own. The
  ///      closed-world check (an on-chain committee no lane declares) is
  ///      `DriftCheck.checkSignatureConfigs`, which sees every lane for the chain.
  function checkDestSide(
    Types.LaneCommittee memory entry,
    bytes4 versionTag,
    Types.Deployment memory destDeployment
  ) public view returns (uint256 mismatches) {
    Types.LaneConfig memory lane = entry.lane;
    address verifier = ConfigLib.verifierByTag(destDeployment, versionTag);
    _assertReachable(verifier, destDeployment.resolver, "dest");

    address inbound = _inboundImplementation(destDeployment.resolver, versionTag);
    mismatches += _diffAddress("dest inbound implementation for lane versionTag", verifier, inbound);

    bytes4 destTag = CommitteeVerifier(verifier).versionTag();
    if (destTag != versionTag) {
      console2.log("DRIFT_DETECTED dest verifier tag != lane tag (IMMUTABLE - every message would fail)");
      console2.log("  lane:", ConfigLib.tagToString(versionTag));
      console2.log("  dest:", ConfigLib.tagToString(destTag));
      ++mismatches;
    }

    (address[] memory signers, uint8 threshold) =
      CommitteeVerifier(verifier).getSignatureConfig(lane.source.chainSelector);
    if (threshold == 0) {
      mismatches += _report("dest signatureConfig for source selector is UNSET (threshold 0)");
    } else {
      mismatches += _diffUint("dest signatureConfig threshold", entry.committee.threshold, threshold);
      mismatches += _diffSigners("dest signatureConfig signers", entry.committee.signers, signers);
    }
  }

  // ===========================================================================
  //  helpers
  // ===========================================================================

  function _assertReachable(
    address verifier,
    address resolver,
    string memory side
  ) private view {
    require(verifier.code.length != 0, string.concat("LaneParityCheck: no code at ", side, " verifier (wrong RPC?)"));
    require(resolver.code.length != 0, string.concat("LaneParityCheck: no code at ", side, " resolver (wrong RPC?)"));
  }

  function _verifierEntry(
    Types.Deployment memory deployment,
    bytes4 tag
  ) private pure returns (Types.VerifierDeployment memory entry) {
    for (uint256 i = 0; i < deployment.verifiers.length; ++i) {
      if (deployment.verifiers[i].versionTag == tag) return deployment.verifiers[i];
    }
  }

  function _outboundImplementation(
    address resolver,
    uint64 destSelector
  ) private view returns (address implementation) {
    VersionedVerifierResolver.OutboundImplementationArgs[] memory all =
      VersionedVerifierResolver(resolver).getAllOutboundImplementations();
    for (uint256 i = 0; i < all.length; ++i) {
      if (all[i].destChainSelector == destSelector) return all[i].verifier;
    }
  }

  function _inboundImplementation(
    address resolver,
    bytes4 version
  ) private view returns (address implementation) {
    VersionedVerifierResolver.InboundImplementationArgs[] memory all =
      VersionedVerifierResolver(resolver).getAllInboundImplementations();
    for (uint256 i = 0; i < all.length; ++i) {
      if (all[i].version == version) return all[i].verifier;
    }
  }

  // ---- comparators: log the marker, return 1 on mismatch ----

  function _report(
    string memory label
  ) private pure returns (uint256) {
    console2.log(string.concat("DRIFT_DETECTED ", label));
    return 1;
  }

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

  function _diffBytes32(
    string memory label,
    bytes32 expected,
    bytes32 actual
  ) private pure returns (uint256) {
    if (expected == actual) return 0;
    console2.log(string.concat("DRIFT_DETECTED ", label));
    console2.log("  expected:", vm.toString(expected));
    console2.log("  actual:  ", vm.toString(actual));
    return 1;
  }

  /// @dev Set comparison: the on-chain signer set is an EnumerableSet, so order carries
  ///      no meaning (same rule as `DriftCheck`).
  function _diffSigners(
    string memory label,
    address[] memory expected,
    address[] memory actual
  ) private pure returns (uint256) {
    bool same = expected.length == actual.length;
    for (uint256 i = 0; same && i < expected.length; ++i) {
      bool found = false;
      for (uint256 j = 0; j < actual.length; ++j) {
        if (expected[i] == actual[j]) {
          found = true;
          break;
        }
      }
      if (!found) same = false;
    }
    if (same) return 0;
    console2.log(string.concat("DRIFT_DETECTED ", label));
    console2.log("  expected count:", expected.length);
    console2.log("  actual count:  ", actual.length);
    return 1;
  }
}

/// @notice The script entry: one function per leg, each ending with the `CHECK_COMPLETE`
///         line.
contract LaneParityCheck is LaneParityChecks {
  error ParityMismatch(uint256 count);

  /// @notice Config-vs-config invariants. Needs no chain.
  function runConfig(
    string calldata laneName
  ) external view {
    Types.LaneConfig memory lane = ConfigLib.readLaneUnchecked(laneName);
    _header(
      lane,
      "config",
      "files only: selectors, lane router, tag recorded on both chains, recorded salt + resolver identical"
    );
    uint256 mismatches =
      checkLaneConfig(lane, ConfigLib.readChain(lane.source.aliasName), ConfigLib.readChain(lane.dest.aliasName));
    mismatches += checkDeploymentRecords(
      lane,
      ConfigLib.readDeploymentOrEmpty(lane.source.aliasName),
      ConfigLib.readDeploymentOrEmpty(lane.dest.aliasName),
      vm.exists(ConfigLib.deploymentPath(lane.source.aliasName)),
      vm.exists(ConfigLib.deploymentPath(lane.dest.aliasName))
    );
    _finish(lane, "config", mismatches);
  }

  /// @notice Run with `--rpc-url` pointing at the lane's SOURCE chain.
  function runSource(
    string calldata laneName
  ) external {
    Types.LaneConfig memory lane = ConfigLib.readLaneUnchecked(laneName);
    _header(
      lane,
      "source",
      "on the source chain: outbound implementation, remote chain config, allowlist, bps settings for the dest selector"
    );
    _requireSelectorsMatchChains(lane, "source");
    // The resolver sits at the same address on every chain, so the code checks below
    // cannot catch a swapped RPC — only the connected chainid can.
    ConfigLib.assertChain(lane.source.aliasName);
    Types.Deployment memory deployment = ConfigLib.readDeployment(lane.source.aliasName);
    BpsFeeConfig memory laneFee = BpsConfigLib.readLaneBpsFeeByPath(ConfigLib.lanePath(laneName)).fee;
    BpsConfigLib.VerifierBpsPolicy[] memory policies = BpsConfigLib.readVerifierPolicies(lane.source.aliasName);
    LaneParityChecks checks = _deployChecks();
    _finish(
      lane,
      "source",
      CheckLib.tryCheck(
        address(checks),
        "source side check",
        abi.encodeCall(checks.checkSourceSide, (lane, deployment, laneFee, policies))
      )
    );
  }

  /// @notice Run with `--rpc-url` pointing at the lane's DEST chain.
  /// @dev The expected tag is the LANE's: the inbound map is keyed by the versionTag the
  ///      lane pins, which the contract forces to be identical on both legs.
  function runDest(
    string calldata laneName
  ) external {
    Types.LaneConfig memory lane = ConfigLib.readLaneUnchecked(laneName);
    _header(lane, "dest", "on the dest chain: inbound implementation for the lane tag, verifier tag, signer set");
    _requireSelectorsMatchChains(lane, "dest");
    ConfigLib.assertChain(lane.dest.aliasName);
    Types.LaneCommittee memory entry = Types.LaneCommittee({lane: lane, committee: ConfigLib.committeeFor(lane)});
    Types.Deployment memory deployment = ConfigLib.readDeployment(lane.dest.aliasName);
    LaneParityChecks checks = _deployChecks();
    _finish(
      lane,
      "dest",
      CheckLib.tryCheck(
        address(checks), "dest side check", abi.encodeCall(checks.checkDestSide, (entry, lane.versionTag, deployment))
      )
    );
  }

  /// @dev The instance the source and dest checks run on.
  function _deployChecks() private returns (LaneParityChecks checks) {
    checks = new LaneParityChecks();
    vm.allowCheatcodes(address(checks));
  }

  function _header(
    Types.LaneConfig memory lane,
    string memory leg,
    string memory legDetail
  ) private pure {
    console2.log("[LaneParityCheck] lane:", lane.name);
    console2.log(string.concat("  leg: ", leg, " - ", legDetail));
    console2.log("  source:", lane.source.aliasName);
    console2.log("  dest:  ", lane.dest.aliasName);
  }

  /// @notice Ends the leg as a mismatch when a lane selector is not its chain file's, so
  ///         no on-chain value is read under the wrong key.
  function _requireSelectorsMatchChains(
    Types.LaneConfig memory lane,
    string memory leg
  ) private view {
    uint256 mismatches =
      checkLaneSelectors(lane, ConfigLib.readChain(lane.source.aliasName), ConfigLib.readChain(lane.dest.aliasName));
    if (mismatches > 0) _finish(lane, leg, mismatches);
  }

  function _finish(
    Types.LaneConfig memory lane,
    string memory leg,
    uint256 mismatches
  ) private pure {
    if (mismatches > 0) {
      console2.log("DRIFT_DETECTED total lane parity mismatches:", mismatches);
    } else {
      console2.log(string.concat("[LaneParityCheck] ", leg, " leg OK: ", lane.name));
    }
    CheckLib.logComplete(mismatches);
    if (mismatches > 0) revert ParityMismatch(mismatches);
  }
}
