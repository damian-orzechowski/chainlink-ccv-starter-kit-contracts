// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {DriftCheck} from "../../script/governance/DriftCheck.s.sol";
import {Types} from "../../src/lib/Types.sol";
import {ApplyInboundImplementationUpdatesHarness} from "./ApplyInboundImplementationUpdates.t.sol";
import {ApplyOutboundImplementationUpdatesHarness} from "./ApplyOutboundImplementationUpdates.t.sol";
import {CommitteeVerifierSetup} from "./CommitteeVerifierSetup.t.sol";
import {VersionedVerifierResolver} from "@chainlink/contracts-ccip/contracts/ccvs/VersionedVerifierResolver.sol";

/// @title ResolverMapsTest
/// @notice DriftCheck's resolver-map check and the two resolver apply scripts, run over the
///         same config against the real VersionedVerifierResolver: every drift is one entry
///         the scripts stage, and executing the batches they write leaves no drift.
contract ResolverMapsTest is CommitteeVerifierSetup {
  DriftCheck internal drift;
  ApplyInboundImplementationUpdatesHarness internal applyInbound;
  ApplyOutboundImplementationUpdatesHarness internal applyOutbound;

  string internal constant ALIAS = "zz-scratch-maps-chain";
  string internal constant REMOTE_ALIAS = "zz-scratch-maps-remote";
  uint64 internal constant LOCAL_SELECTOR = 1111;
  uint64 internal constant REMOTE_SELECTOR = 2222;
  uint64 internal constant OTHER_SELECTOR = 3333;

  function setUp() public override {
    super.setUp();
    _deploySecondVerifier();
    drift = new DriftCheck();
    applyInbound = new ApplyInboundImplementationUpdatesHarness();
    applyOutbound = new ApplyOutboundImplementationUpdatesHarness();
    applyInbound.setRemoveUndeclared(true);
    applyOutbound.setRemoveUndeclared(true);
  }

  // ---------------------------------------------------------------------------
  //  a declared entry the resolver does not hold
  // ---------------------------------------------------------------------------

  function test_freshChain_bothMapsAreStagedAndClear() public {
    _assertScriptsClearDrift("fresh-chain", _deployment(false), _operator(false), _lanesBothWays(VERSION_TAG), 2);

    assertEq(_inbound(VERSION_TAG), address(verifier));
    assertEq(_outbound(REMOTE_SELECTOR), address(verifier));
  }

  function test_chainThatOnlySends_inboundIsStagedWithoutALaneIntoIt() public {
    Types.LaneConfig[] memory lanes = new Types.LaneConfig[](1);
    lanes[0] = _laneOut(REMOTE_SELECTOR, VERSION_TAG);

    _assertScriptsClearDrift("only-sends", _deployment(false), _operator(false), lanes, 2);

    assertEq(_inbound(VERSION_TAG), address(verifier));
  }

  function test_newTagIsStagedBeforeAnyLanePinsIt() public {
    _mapInbound(VERSION_TAG, address(verifier));
    _mapOutbound(REMOTE_SELECTOR, address(verifier));

    _assertScriptsClearDrift("new-tag", _deployment(true), _operator(true), _lanesBothWays(VERSION_TAG), 1);

    assertEq(_inbound(VERSION_TAG_V2), address(verifierV2), "new tag mapped");
    assertEq(_inbound(VERSION_TAG), address(verifier), "old tag untouched");
    assertEq(_outbound(REMOTE_SELECTOR), address(verifier), "outbound still on the old tag");
  }

  function test_lanePinnedToTheNewTag_outboundIsRepointedAndTheOldTagStaysInbound() public {
    _mapInbound(VERSION_TAG, address(verifier));
    _mapInbound(VERSION_TAG_V2, address(verifierV2));
    _mapOutbound(REMOTE_SELECTOR, address(verifier));

    _assertScriptsClearDrift("lane-flipped", _deployment(true), _operator(true), _lanesBothWays(VERSION_TAG_V2), 1);

    assertEq(_outbound(REMOTE_SELECTOR), address(verifierV2), "outbound on the new tag");
    assertEq(_inbound(VERSION_TAG), address(verifier), "old tag still mapped inbound");
  }

  // ---------------------------------------------------------------------------
  //  an entry the resolver holds that config no longer declares
  // ---------------------------------------------------------------------------

  function test_retiredVerifier_entryAndRecordDeleted_inboundIsCleared() public {
    _mapInbound(VERSION_TAG, address(verifier));
    _mapInbound(VERSION_TAG_V2, address(verifierV2));
    _mapOutbound(REMOTE_SELECTOR, address(verifierV2));
    Types.OperatorConfig memory operator = _operator(false);
    operator.verifiers = _singleVerifierConfig(_fixtureVerifierConfig(VERSION_TAG_V2));
    Types.Deployment memory deployment = _deployment(false);
    deployment.verifiers = new Types.VerifierDeployment[](1);
    deployment.verifiers[0] = _verifierRecord(VERSION_TAG_V2, address(verifierV2));

    _assertScriptsClearDrift("retired-verifier", deployment, operator, _lanesBothWays(VERSION_TAG_V2), 1);

    assertEq(_inbound(VERSION_TAG), address(0), "undeclared tag cleared");
    assertEq(_inbound(VERSION_TAG_V2), address(verifierV2), "declared tag untouched");
  }

  function test_laneRemoved_outboundIsCleared() public {
    _mapInbound(VERSION_TAG, address(verifier));
    _mapOutbound(REMOTE_SELECTOR, address(verifier));
    _mapOutbound(OTHER_SELECTOR, address(verifier));

    _assertScriptsClearDrift("retired-lane", _deployment(false), _operator(false), _lanesBothWays(VERSION_TAG), 1);

    assertEq(_outbound(OTHER_SELECTOR), address(0), "undeclared destination cleared");
    assertEq(_outbound(REMOTE_SELECTOR), address(verifier), "declared destination untouched");
  }

  function test_withoutTheOptIns_undeclaredEntriesAreNotStagedAndStayDrift() public {
    _mapInbound(VERSION_TAG, address(verifier));
    _mapInbound(VERSION_TAG_V2, address(verifierV2));
    _mapOutbound(REMOTE_SELECTOR, address(verifier));
    _mapOutbound(OTHER_SELECTOR, address(verifier));
    applyInbound.setRemoveUndeclared(false);
    applyOutbound.setRemoveUndeclared(false);
    Types.Deployment memory deployment = _deployment(true);
    Types.OperatorConfig memory operator = _operator(false);
    Types.LaneConfig[] memory lanes = _lanesBothWays(VERSION_TAG);

    assertEq(_drift(deployment, operator, lanes), 2, "one undeclared entry per map");
    assertEq(_stagedCount(deployment, operator, lanes), 0, "neither is staged without its opt-in");
  }

  // ---------------------------------------------------------------------------
  //  a declared entry no script can stage
  // ---------------------------------------------------------------------------

  function test_declaredTagNeverDeployed_isDriftAndApplyInboundRefuses() public {
    _mapInbound(VERSION_TAG, address(verifier));
    _mapOutbound(REMOTE_SELECTOR, address(verifier));
    Types.Deployment memory deployment = _deployment(false);
    Types.OperatorConfig memory operator = _operator(true);
    Types.LaneConfig[] memory lanes = _lanesBothWays(VERSION_TAG);

    assertEq(drift.checkUnrecorded(deployment, operator), 1, "the declared tag has no verifier to map");
    assertEq(_drift(deployment, operator, lanes), 0, "and the resolver maps do not count it again");

    vm.expectRevert(
      bytes(
        string.concat(
          "ConfigLib: no verifier with versionTag 0x00010002 recorded for ", ALIAS, " - deploy that verifier first"
        )
      )
    );
    applyInbound.runSafe("test/resolver-maps-never-deployed", ALIAS, deployment, operator, lanes);
  }

  // ---------------------------------------------------------------------------
  //  helpers
  // ---------------------------------------------------------------------------

  /// @dev Asserts `expectedDrift` equals the number of entries the two scripts stage,
  ///      executes the batches they write, then asserts no drift and nothing left to stage.
  function _assertScriptsClearDrift(
    string memory name,
    Types.Deployment memory deployment,
    Types.OperatorConfig memory operator,
    Types.LaneConfig[] memory lanes,
    uint256 expectedDrift
  ) internal {
    assertEq(_drift(deployment, operator, lanes), expectedDrift, "drift before");
    assertEq(_stagedCount(deployment, operator, lanes), expectedDrift, "one staged entry per drift");

    string memory outputAlias = string.concat("test/resolver-maps-", name);
    applyInbound.runSafe(outputAlias, ALIAS, deployment, operator, lanes);
    applyOutbound.runSafe(outputAlias, ALIAS, deployment, lanes);
    _execIfWritten(_batchPath(outputAlias, "apply-inbound-implementations"));
    _execIfWritten(_batchPath(outputAlias, "apply-outbound-implementations"));

    assertEq(_drift(deployment, operator, lanes), 0, "drift after");
    assertEq(_stagedCount(deployment, operator, lanes), 0, "nothing left to stage");
  }

  function _execIfWritten(
    string memory path
  ) internal {
    if (vm.exists(path)) assertEq(_execBatch(path), 1, "one call per script");
  }

  function _drift(
    Types.Deployment memory deployment,
    Types.OperatorConfig memory operator,
    Types.LaneConfig[] memory lanes
  ) internal view returns (uint256) {
    Types.LaneCommittee[] memory paired = new Types.LaneCommittee[](lanes.length);
    for (uint256 i = 0; i < lanes.length; ++i) {
      paired[i].lane = lanes[i];
    }
    return drift.checkResolverImplementations(deployment, operator, paired);
  }

  /// @dev Upserts plus removals, over both scripts.
  function _stagedCount(
    Types.Deployment memory deployment,
    Types.OperatorConfig memory operator,
    Types.LaneConfig[] memory lanes
  ) internal view returns (uint256) {
    (VersionedVerifierResolver.InboundImplementationArgs[] memory inboundArgs, uint256 declared) =
      applyInbound.argsFor(deployment, operator);
    (VersionedVerifierResolver.OutboundImplementationArgs[] memory outboundArgs, uint256 matched) =
      applyOutbound.argsFor(lanes, ALIAS, deployment);
    assertLe(inboundArgs.length, declared, "upserts are declared tags");
    assertLe(outboundArgs.length, matched, "upserts are lanes from this chain");
    return inboundArgs.length + applyInbound.removalsFor(deployment, operator).length + outboundArgs.length
      + applyOutbound.removalsFor(lanes, ALIAS, deployment).length;
  }

  /// @param both Record VERSION_TAG_V2's verifier next to VERSION_TAG's.
  function _deployment(
    bool both
  ) internal view returns (Types.Deployment memory deployment) {
    deployment = _fixtureDeployment(ALIAS);
    if (!both) return deployment;
    deployment.verifiers = new Types.VerifierDeployment[](2);
    deployment.verifiers[0] = _verifierRecord(VERSION_TAG, address(verifier));
    deployment.verifiers[1] = _verifierRecord(VERSION_TAG_V2, address(verifierV2));
  }

  /// @param both Declare VERSION_TAG_V2 next to VERSION_TAG.
  function _operator(
    bool both
  ) internal view returns (Types.OperatorConfig memory operator) {
    operator.aliasName = ALIAS;
    operator.verifiers = new Types.VerifierConfig[](both ? 2 : 1);
    operator.verifiers[0] = _fixtureVerifierConfig(VERSION_TAG);
    if (both) operator.verifiers[1] = _fixtureVerifierConfig(VERSION_TAG_V2);
  }

  /// @dev One lane from this chain to REMOTE_SELECTOR and one back, both pinned to `tag`.
  function _lanesBothWays(
    bytes4 tag
  ) internal pure returns (Types.LaneConfig[] memory lanes) {
    lanes = new Types.LaneConfig[](2);
    lanes[0] = _laneOut(REMOTE_SELECTOR, tag);
    lanes[1].name = "remote_to_local";
    lanes[1].source = Types.LaneEndpoint({aliasName: REMOTE_ALIAS, chainSelector: REMOTE_SELECTOR});
    lanes[1].dest = Types.LaneEndpoint({aliasName: ALIAS, chainSelector: LOCAL_SELECTOR});
    lanes[1].versionTag = tag;
  }

  function _laneOut(
    uint64 destSelector,
    bytes4 tag
  ) internal pure returns (Types.LaneConfig memory lane) {
    lane.name = "local_to_remote";
    lane.source = Types.LaneEndpoint({aliasName: ALIAS, chainSelector: LOCAL_SELECTOR});
    lane.dest = Types.LaneEndpoint({aliasName: REMOTE_ALIAS, chainSelector: destSelector});
    lane.versionTag = tag;
  }

  function _mapInbound(
    bytes4 version,
    address impl
  ) internal {
    resolver.applyInboundImplementationUpdates(applyInbound.toInboundArgs(version, impl));
  }

  function _mapOutbound(
    uint64 destSelector,
    address impl
  ) internal {
    VersionedVerifierResolver.OutboundImplementationArgs[] memory args =
      new VersionedVerifierResolver.OutboundImplementationArgs[](1);
    args[0] = VersionedVerifierResolver.OutboundImplementationArgs({destChainSelector: destSelector, verifier: impl});
    resolver.applyOutboundImplementationUpdates(args);
  }

  function _inbound(
    bytes4 version
  ) internal view returns (address) {
    return resolver.getInboundImplementation(abi.encodePacked(version));
  }

  function _outbound(
    uint64 destSelector
  ) internal view returns (address) {
    return resolver.getOutboundImplementation(destSelector, "");
  }
}
