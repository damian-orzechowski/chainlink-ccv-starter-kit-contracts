// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ApplyOutboundImplementationUpdates} from "../../script/configure/ApplyOutboundImplementationUpdates.s.sol";
import {BaseScript} from "../../src/lib/BaseScript.sol";
import {Types} from "../../src/lib/Types.sol";
import {CommitteeVerifierSetup} from "./CommitteeVerifierSetup.t.sol";
import {VersionedVerifierResolver} from "@chainlink/contracts-ccip/contracts/ccvs/VersionedVerifierResolver.sol";
import {BaseVerifier} from "@chainlink/contracts-ccip/contracts/ccvs/components/BaseVerifier.sol";
import {IRouter} from "@chainlink/contracts-ccip/contracts/interfaces/IRouter.sol";

/// @dev Drives run()'s body in SAFE mode with in-memory config: the env and `config/` are
///      process-global, so going through them would make the test order-sensitive.
contract ApplyOutboundImplementationUpdatesHarness is ApplyOutboundImplementationUpdates {
  function runSafe(
    string calldata outputAlias,
    string calldata chainAlias,
    Types.Deployment memory deployment,
    Types.LaneConfig[] memory lanes
  ) external {
    _initOutput(OutputMode.SAFE, outputAlias, address(0x5AFE));
    _run(chainAlias, deployment, lanes);
  }
}

/// @notice Exercises the ApplyOutboundImplementationUpdates builder against the real
///         audited VersionedVerifierResolver (deployed by the fixture, owned by this test).
contract ApplyOutboundImplementationUpdatesTest is CommitteeVerifierSetup {
  ApplyOutboundImplementationUpdates internal script;

  uint64 internal constant DEST_FUJI = 14767482510784806043;
  uint64 internal constant DEST_AMOY = 16281711391670634445;

  function setUp() public override {
    super.setUp();
    script = new ApplyOutboundImplementationUpdates();
  }

  function _singleArg(
    uint64 destSelector,
    address impl
  ) internal pure returns (VersionedVerifierResolver.OutboundImplementationArgs[] memory args) {
    args = new VersionedVerifierResolver.OutboundImplementationArgs[](1);
    args[0] = VersionedVerifierResolver.OutboundImplementationArgs({destChainSelector: destSelector, verifier: impl});
  }

  function _applyOutbound(
    VersionedVerifierResolver.OutboundImplementationArgs[] memory args
  ) internal returns (bool ok) {
    BaseScript.Call memory call = script.callFor(address(resolver), args);
    assertEq(call.to, address(resolver), "target is resolver");
    (ok,) = call.to.call(call.data); // msg.sender == owner (this test)
  }

  function _outboundImplementation(
    uint64 destSelector
  ) internal view returns (address) {
    return resolver.getOutboundImplementation(destSelector, "");
  }

  function test_callFor_setsOutboundImplementation() public {
    assertTrue(_applyOutbound(_singleArg(DEST_FUJI, address(verifier))), "apply failed");
    assertEq(_outboundImplementation(DEST_FUJI), address(verifier), "dest -> verifier mapping");
  }

  function test_appliesMultipleDestinationsInOneCall() public {
    VersionedVerifierResolver.OutboundImplementationArgs[] memory args =
      new VersionedVerifierResolver.OutboundImplementationArgs[](2);
    args[0] =
      VersionedVerifierResolver.OutboundImplementationArgs({destChainSelector: DEST_FUJI, verifier: address(verifier)});
    args[1] =
      VersionedVerifierResolver.OutboundImplementationArgs({destChainSelector: DEST_AMOY, verifier: address(verifier)});

    assertTrue(_applyOutbound(args), "batch apply failed");
    assertEq(_outboundImplementation(DEST_FUJI), address(verifier), "fuji mapped");
    assertEq(_outboundImplementation(DEST_AMOY), address(verifier), "amoy mapped");
  }

  function test_zeroVerifier_clearsMapping() public {
    assertTrue(_applyOutbound(_singleArg(DEST_FUJI, address(verifier))), "set failed");
    assertTrue(_applyOutbound(_singleArg(DEST_FUJI, address(0))), "clear failed");
    assertEq(_outboundImplementation(DEST_FUJI), address(0), "mapping cleared");
  }

  function test_reverts_whenDestSelectorZeroWithNonZeroVerifier() public {
    assertFalse(_applyOutbound(_singleArg(0, address(verifier))), "should have reverted");
  }

  // ---- isCurrent: what keeps a re-run from restaging applied destinations ----
  // The write never reverts on a matching entry, so nothing on-chain forces this to be
  // right — a wrong answer either restages every lane or silently skips a real change.

  function test_isCurrent_falseBeforeAnythingIsApplied() public view {
    assertFalse(script.isCurrent(address(resolver), DEST_FUJI, address(verifier)), "unset destination is not current");
  }

  function test_isCurrent_trueAfterApply() public {
    assertTrue(_applyOutbound(_singleArg(DEST_FUJI, address(verifier))), "apply failed");
    assertTrue(script.isCurrent(address(resolver), DEST_FUJI, address(verifier)), "applied destination is current");
  }

  function test_isCurrent_falseWhenMappedToADifferentVerifier() public {
    assertTrue(_applyOutbound(_singleArg(DEST_FUJI, address(0xBEEF))), "apply failed");
    assertFalse(
      script.isCurrent(address(resolver), DEST_FUJI, address(verifier)), "a different verifier must not read as current"
    );
  }

  function test_isCurrent_isPerDestination() public {
    assertTrue(_applyOutbound(_singleArg(DEST_FUJI, address(verifier))), "apply failed");
    assertFalse(script.isCurrent(address(resolver), DEST_AMOY, address(verifier)), "an untouched destination");
  }

  function test_isCurrent_falseAfterMappingCleared() public {
    assertTrue(_applyOutbound(_singleArg(DEST_FUJI, address(verifier))), "set failed");
    assertTrue(_applyOutbound(_singleArg(DEST_FUJI, address(0))), "clear failed");
    assertFalse(script.isCurrent(address(resolver), DEST_FUJI, address(verifier)), "cleared destination needs writing");
  }

  function test_reverts_whenCallerNotOwner() public {
    BaseScript.Call memory call = script.callFor(address(resolver), _singleArg(DEST_FUJI, address(verifier)));
    vm.prank(address(0xBAD));
    (bool ok,) = call.to.call(call.data); // onlyOwner
    assertFalse(ok, "non-owner should not update outbound implementations");
  }

  // ---------------------------------------------------------------------------
  //  argsFor: selection, skip and ordering across a lane set
  // ---------------------------------------------------------------------------

  string internal constant SRC_ALIAS = "zz-scratch-src-chain";

  function _deployment() internal view returns (Types.Deployment memory deployment) {
    deployment.aliasName = SRC_ALIAS;
    deployment.resolver = address(resolver);
    deployment.verifiers = _verifiersOf(address(verifier));
  }

  function _outboundLane(
    string memory sourceAlias,
    uint64 destSelector,
    bytes4 tag
  ) internal pure returns (Types.LaneConfig memory lane) {
    lane.name = "test-lane";
    lane.source.aliasName = sourceAlias;
    lane.dest.chainSelector = destSelector;
    lane.versionTag = tag;
  }

  function test_argsFor_skipsLanesFromAnotherChain() public view {
    Types.LaneConfig[] memory lanes = new Types.LaneConfig[](2);
    lanes[0] = _outboundLane(SRC_ALIAS, DEST_FUJI, VERSION_TAG);
    lanes[1] = _outboundLane("zz-scratch-other-chain", DEST_AMOY, VERSION_TAG);

    (VersionedVerifierResolver.OutboundImplementationArgs[] memory args, uint256 matched) =
      script.argsFor(lanes, SRC_ALIAS, _deployment());

    assertEq(matched, 1, "only the lane sourced on this chain matched");
    assertEq(args.length, 1);
    assertEq(args[0].destChainSelector, DEST_FUJI);
    assertEq(args[0].verifier, address(verifier), "mapped to the verifier serving its tag");
  }

  /// @dev The array length IS the staged count: the over-allocated tail must not survive.
  function test_argsFor_lengthIsTheStagedCount() public view {
    Types.LaneConfig[] memory lanes = new Types.LaneConfig[](3);
    lanes[0] = _outboundLane(SRC_ALIAS, DEST_FUJI, VERSION_TAG);
    lanes[1] = _outboundLane("zz-scratch-other-chain", 999, VERSION_TAG);
    lanes[2] = _outboundLane(SRC_ALIAS, DEST_AMOY, VERSION_TAG);

    (VersionedVerifierResolver.OutboundImplementationArgs[] memory args, uint256 matched) =
      script.argsFor(lanes, SRC_ALIAS, _deployment());

    assertEq(matched, 2, "two lanes matched the filter");
    assertEq(args.length, 2, "trimmed from the 3-slot upper bound");
    assertEq(args[0].destChainSelector, DEST_FUJI, "lane order preserved");
    assertEq(args[1].destChainSelector, DEST_AMOY, "lane order preserved");
  }

  /// @dev A destination already routed to that verifier counts as matched, stages nothing.
  function test_argsFor_skipsDestinationAlreadyCurrentButStillCountsIt() public {
    assertTrue(_applyOutbound(_singleArg(DEST_FUJI, address(verifier))), "setup: apply failed");

    (VersionedVerifierResolver.OutboundImplementationArgs[] memory args, uint256 matched) =
      script.argsFor(_oneLane(_outboundLane(SRC_ALIAS, DEST_FUJI, VERSION_TAG)), SRC_ALIAS, _deployment());

    assertEq(matched, 1, "the lane still matched");
    assertEq(args.length, 0, "but nothing to stage");
  }

  function test_argsFor_revertsOnZeroDestSelector() public {
    vm.expectRevert("ApplyOutboundImplementationUpdates: destChainSelector cannot be zero");
    // the expected revert is the assertion; the call returns no value
    // forge-lint: disable-next-line(unused-return)
    script.argsFor(_oneLane(_outboundLane(SRC_ALIAS, 0, VERSION_TAG)), SRC_ALIAS, _deployment());
  }

  // ---- argsFor: the recorded verifier is checked on-chain before it is staged ----

  function _deploymentRecording(
    address verifierAddr
  ) internal view returns (Types.Deployment memory deployment) {
    deployment = _deployment();
    deployment.verifiers = _verifiersOf(verifierAddr);
  }

  function _recordedVerifierError(
    address verifierAddr,
    string memory reason
  ) internal pure returns (bytes memory) {
    return bytes(
      string.concat(
        "ConfigLib: verifier ", vm.toString(verifierAddr), " recorded for 0x00010001 on ", SRC_ALIAS, reason
      )
    );
  }

  function test_argsFor_revertsWhenRecordedVerifierHasNoCode() public {
    address codeless = address(0xC0DE1E55);
    Types.LaneConfig[] memory lanes = _oneLane(_outboundLane(SRC_ALIAS, DEST_FUJI, VERSION_TAG));
    Types.Deployment memory deployment = _deploymentRecording(codeless);
    bytes memory err = _recordedVerifierError(codeless, " has no code - deploy never landed, or wrong --rpc-url?");

    vm.expectRevert(err);
    // the expected revert is the assertion; the call returns no value
    // forge-lint: disable-next-line(unused-return)
    script.argsFor(lanes, SRC_ALIAS, deployment);
  }

  function test_argsFor_revertsWhenRecordedAddressIsNotAVerifier() public {
    Types.LaneConfig[] memory lanes = _oneLane(_outboundLane(SRC_ALIAS, DEST_FUJI, VERSION_TAG));
    Types.Deployment memory deployment = _deploymentRecording(address(factory));
    bytes memory err = _recordedVerifierError(address(factory), " does not answer versionTag() - not a verifier");

    vm.expectRevert(err);
    // the expected revert is the assertion; the call returns no value
    // forge-lint: disable-next-line(unused-return)
    script.argsFor(lanes, SRC_ALIAS, deployment);
  }

  function test_argsFor_revertsWhenRecordedVerifierReportsAnotherTag() public {
    _deploySecondVerifier();
    Types.LaneConfig[] memory lanes = _oneLane(_outboundLane(SRC_ALIAS, DEST_FUJI, VERSION_TAG));
    Types.Deployment memory deployment = _deploymentRecording(address(verifierV2));
    bytes memory err = _recordedVerifierError(address(verifierV2), " reports versionTag 0x00010002");

    vm.expectRevert(err);
    // the expected revert is the assertion; the call returns no value
    // forge-lint: disable-next-line(unused-return)
    script.argsFor(lanes, SRC_ALIAS, deployment);
  }

  /// @dev A mislabeled record the resolver already routes to still fails, rather than reading as current.
  function test_argsFor_revertsOnMislabeledVerifierAlreadyRouted() public {
    _deploySecondVerifier();
    assertTrue(_applyOutbound(_singleArg(DEST_FUJI, address(verifierV2))), "setup: apply failed");
    Types.LaneConfig[] memory lanes = _oneLane(_outboundLane(SRC_ALIAS, DEST_FUJI, VERSION_TAG));
    Types.Deployment memory deployment = _deploymentRecording(address(verifierV2));
    bytes memory err = _recordedVerifierError(address(verifierV2), " reports versionTag 0x00010002");

    vm.expectRevert(err);
    // the expected revert is the assertion; the call returns no value
    // forge-lint: disable-next-line(unused-return)
    script.argsFor(lanes, SRC_ALIAS, deployment);
  }

  /// @dev The point of batching: two matched lanes become ONE call that applies both.
  function test_batchedCall_appliesEveryMatchedLaneInOneCall() public {
    Types.LaneConfig[] memory lanes = new Types.LaneConfig[](2);
    lanes[0] = _outboundLane(SRC_ALIAS, DEST_FUJI, VERSION_TAG);
    lanes[1] = _outboundLane(SRC_ALIAS, DEST_AMOY, VERSION_TAG);

    (VersionedVerifierResolver.OutboundImplementationArgs[] memory args, uint256 matched) =
      script.argsFor(lanes, SRC_ALIAS, _deployment());
    assertEq(matched, 2);
    assertEq(args.length, 2, "both lanes staged");

    assertTrue(_applyOutbound(args), "the single batched call applied");
    assertEq(_outboundImplementation(DEST_FUJI), address(verifier));
    assertEq(_outboundImplementation(DEST_AMOY), address(verifier));
  }

  function _oneLane(
    Types.LaneConfig memory lane
  ) internal pure returns (Types.LaneConfig[] memory lanes) {
    lanes = new Types.LaneConfig[](1);
    lanes[0] = lane;
  }

  // ---------------------------------------------------------------------------
  //  removalsFor: destinations the resolver maps that no lane from this chain declares
  // ---------------------------------------------------------------------------

  string internal constant BATCH = "apply-outbound-implementations";

  function test_removalsFor_withoutTheOptIn_stagesNothing() public {
    assertTrue(_applyOutbound(_singleArg(DEST_AMOY, address(verifier))), "setup: apply failed");

    VersionedVerifierResolver.OutboundImplementationArgs[] memory removals =
      script.removalsFor(new Types.LaneConfig[](0), SRC_ALIAS, _deployment());

    assertEq(removals.length, 0, "undeclared destination only warned about");
  }

  function test_removalsFor_withTheOptIn_stagesEveryUndeclaredDestination() public {
    assertTrue(_applyOutbound(_singleArg(DEST_FUJI, address(verifier))), "setup: apply failed");
    assertTrue(_applyOutbound(_singleArg(DEST_AMOY, address(verifier))), "setup: apply failed");
    Types.LaneConfig[] memory lanes = new Types.LaneConfig[](2);
    lanes[0] = _outboundLane(SRC_ALIAS, DEST_FUJI, VERSION_TAG);
    lanes[1] = _outboundLane("zz-scratch-other-chain", DEST_AMOY, VERSION_TAG);
    script.setRemoveUndeclared(true);

    VersionedVerifierResolver.OutboundImplementationArgs[] memory removals =
      script.removalsFor(lanes, SRC_ALIAS, _deployment());

    assertEq(removals.length, 1, "the declared destination stays");
    assertEq(removals[0].destChainSelector, DEST_AMOY, "a lane from another chain does not declare it here");
    assertEq(removals[0].verifier, address(0), "a removal maps the destination to zero");
  }

  function test_removalsFor_declaredDestinationMappedElsewhere_isNotARemoval() public {
    assertTrue(_applyOutbound(_singleArg(DEST_FUJI, address(0xBAD))), "setup: apply failed");
    script.setRemoveUndeclared(true);

    VersionedVerifierResolver.OutboundImplementationArgs[] memory removals =
      script.removalsFor(_oneLane(_outboundLane(SRC_ALIAS, DEST_FUJI, VERSION_TAG)), SRC_ALIAS, _deployment());

    assertEq(removals.length, 0, "argsFor re-points it");
  }

  // ---------------------------------------------------------------------------
  //  run: upserts and removals go out as one call
  // ---------------------------------------------------------------------------

  function test_run_withTheOptIn_upsertsAndRemovesInOneCall() public {
    string memory outputAlias = "test/outbound-upsert-and-remove";
    assertTrue(_applyOutbound(_singleArg(DEST_AMOY, address(verifier))), "setup: apply failed");
    ApplyOutboundImplementationUpdatesHarness harness = new ApplyOutboundImplementationUpdatesHarness();
    harness.setRemoveUndeclared(true);

    harness.runSafe(outputAlias, SRC_ALIAS, _deployment(), _oneLane(_outboundLane(SRC_ALIAS, DEST_FUJI, VERSION_TAG)));

    assertEq(_execBatch(_batchPath(outputAlias, BATCH)), 1, "one call carries both");
    assertEq(_outboundImplementation(DEST_FUJI), address(verifier), "declared destination mapped");
    assertEq(_outboundImplementation(DEST_AMOY), address(0), "undeclared destination cleared");
    assertEq(resolver.getAllOutboundImplementations().length, 1, "and no longer listed");
  }

  function test_run_withTheOptIn_clearsADestinationWhenNoLaneRemains() public {
    string memory outputAlias = "test/outbound-remove-last-destination";
    assertTrue(_applyOutbound(_singleArg(DEST_AMOY, address(verifier))), "setup: apply failed");
    ApplyOutboundImplementationUpdatesHarness harness = new ApplyOutboundImplementationUpdatesHarness();
    harness.setRemoveUndeclared(true);

    harness.runSafe(outputAlias, SRC_ALIAS, _deployment(), new Types.LaneConfig[](0));

    assertEq(_execBatch(_batchPath(outputAlias, BATCH)), 1, "the removal is staged with no lane matched");
    assertEq(resolver.getAllOutboundImplementations().length, 0, "outbound map empty");
  }

  function test_run_withoutTheOptIn_leavesTheUndeclaredDestinationMapped() public {
    string memory outputAlias = "test/outbound-undeclared-left";
    string memory path = _plantStaleBatch(outputAlias, BATCH);
    assertTrue(_applyOutbound(_singleArg(DEST_AMOY, address(verifier))), "setup: apply failed");

    new ApplyOutboundImplementationUpdatesHarness()
      .runSafe(outputAlias, SRC_ALIAS, _deployment(), new Types.LaneConfig[](0));

    assertFalse(vm.exists(path), "nothing staged");
    assertEq(_outboundImplementation(DEST_AMOY), address(verifier), "still mapped");
  }

  // ---------------------------------------------------------------------------
  //  run: a run that stages nothing still clears the previous run's batch
  // ---------------------------------------------------------------------------

  function test_run_nothingToDo_removesStaleBatch() public {
    string memory outputAlias = "test/outbound-nothing-to-do";
    string memory path = _plantStaleBatch(outputAlias, "apply-outbound-implementations");
    assertTrue(_applyOutbound(_singleArg(DEST_FUJI, address(verifier))), "setup: apply failed");

    new ApplyOutboundImplementationUpdatesHarness()
      .runSafe(outputAlias, SRC_ALIAS, _deployment(), _oneLane(_outboundLane(SRC_ALIAS, DEST_FUJI, VERSION_TAG)));

    assertFalse(vm.exists(path), "stale batch removed rather than left importable");
  }

  function test_run_noOutboundLanes_removesStaleBatch() public {
    string memory outputAlias = "test/outbound-no-outbound-lanes";
    string memory path = _plantStaleBatch(outputAlias, "apply-outbound-implementations");

    new ApplyOutboundImplementationUpdatesHarness()
      .runSafe(outputAlias, SRC_ALIAS, _deployment(), new Types.LaneConfig[](0));

    assertFalse(vm.exists(path), "stale batch removed rather than left importable");
  }

  // ---------------------------------------------------------------------------
  //  argsFor: a cutover must not reopen a paused lane
  // ---------------------------------------------------------------------------

  address internal constant LIVE_ROUTER = address(0x0BF3dE8c5D3e8A2B34D2BEeB17ABfCeBaf363A59);

  /// @dev Sets DEST_FUJI's remote chain config on the fixture verifier.
  function _configureFuji(
    address router
  ) internal {
    BaseVerifier.RemoteChainConfigArgs[] memory args = new BaseVerifier.RemoteChainConfigArgs[](1);
    args[0] = BaseVerifier.RemoteChainConfigArgs({
      router: IRouter(router),
      remoteChainSelector: DEST_FUJI,
      allowlistEnabled: false,
      feeUSDCents: 50,
      gasForVerification: 200000,
      payloadSizeBytes: 32
    });
    verifier.applyRemoteChainConfigUpdates(args);
  }

  function test_argsFor_refusesToRouteAPausedLaneToALiveVerifier() public {
    _configureFuji(LIVE_ROUTER);
    // The lane file records the pause: router 0x0.
    Types.LaneConfig memory lane = _outboundLane(SRC_ALIAS, DEST_FUJI, VERSION_TAG);

    vm.expectRevert(
      bytes(
        string.concat(
          "ApplyOutboundImplementationUpdates: lane test-lane is paused (router 0x0 in its lane file), but verifier ",
          vm.toString(address(verifier)),
          " still has a live router for its destination - routing to it would reopen the lane; run make pause-lane",
          " LANE=test-lane PAUSE_TARGET=declared first, as that verifier's owner"
        )
      )
    );
    // the expected revert is the assertion; the call returns no value
    // forge-lint: disable-next-line(unused-return)
    script.argsFor(_oneLane(lane), SRC_ALIAS, _deployment());
  }

  function test_argsFor_routesAPausedLaneToAPausedVerifier() public {
    _configureFuji(address(0));
    (
      VersionedVerifierResolver.OutboundImplementationArgs[] memory args,
      // only the staged calls matter here
      // forge-lint: disable-next-line(unused-return)
    ) = script.argsFor(_oneLane(_outboundLane(SRC_ALIAS, DEST_FUJI, VERSION_TAG)), SRC_ALIAS, _deployment());
    assertEq(args.length, 1, "staged: the verifier is paused too");
  }

  function test_argsFor_routesALiveLaneToALiveVerifier() public {
    _configureFuji(LIVE_ROUTER);
    Types.LaneConfig memory lane = _outboundLane(SRC_ALIAS, DEST_FUJI, VERSION_TAG);
    lane.remote.router = LIVE_ROUTER;
    (
      VersionedVerifierResolver.OutboundImplementationArgs[] memory args,
      // only the staged calls matter here
      // forge-lint: disable-next-line(unused-return)
    ) = script.argsFor(_oneLane(lane), SRC_ALIAS, _deployment());
    assertEq(args.length, 1, "staged: the lane is not paused");
  }
}
