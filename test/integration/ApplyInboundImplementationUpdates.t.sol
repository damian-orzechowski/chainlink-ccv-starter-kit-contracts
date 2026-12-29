// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ApplyInboundImplementationUpdates} from "../../script/configure/ApplyInboundImplementationUpdates.s.sol";
import {BaseScript} from "../../src/lib/BaseScript.sol";
import {Types} from "../../src/lib/Types.sol";
import {CommitteeVerifierSetup} from "./CommitteeVerifierSetup.t.sol";
import {VersionedVerifierResolver} from "@chainlink/contracts-ccip/contracts/ccvs/VersionedVerifierResolver.sol";

/// @dev Exposes the internal lane-derived tag set for direct testing.
contract ApplyInboundImplementationUpdatesHarness is ApplyInboundImplementationUpdates {
  function dedupedDestTags(
    Types.LaneConfig[] memory lanes,
    string memory chainAlias
  ) external pure returns (bytes4[] memory) {
    return _dedupedDestTags(lanes, chainAlias);
  }

  /// @dev Drives run()'s body in SAFE mode with in-memory config: the env and `config/`
  ///      are process-global, so going through them would make the test order-sensitive.
  function runSafe(
    string calldata outputAlias,
    string calldata chainAlias,
    Types.Deployment memory deployment,
    Types.LaneConfig[] memory lanes
  ) external {
    _initOutput(OutputMode.SAFE, outputAlias, address(0x5AFE));
    _run(chainAlias, deployment, lanes, false);
  }

  /// @dev `runSafe` with ALLOW_INBOUND_REPLACE set to `allowReplace`.
  function runSafe(
    string calldata outputAlias,
    string calldata chainAlias,
    Types.Deployment memory deployment,
    Types.LaneConfig[] memory lanes,
    bool allowReplace
  ) external {
    _initOutput(OutputMode.SAFE, outputAlias, address(0x5AFE));
    _run(chainAlias, deployment, lanes, allowReplace);
  }
}

/// @notice Exercises the ApplyInboundImplementationUpdates builder against the real
///         audited VersionedVerifierResolver (deployed by the fixture, owned by this test).
contract ApplyInboundImplementationUpdatesTest is CommitteeVerifierSetup {
  ApplyInboundImplementationUpdatesHarness internal script;

  bytes4 internal constant VERSION = 0x00010001;

  function setUp() public override {
    super.setUp();
    script = new ApplyInboundImplementationUpdatesHarness();
  }

  function _applyInbound(
    bytes4 version,
    address impl
  ) internal returns (bool ok) {
    BaseScript.Call memory call = script.callFor(address(resolver), script.toInboundArgs(version, impl));
    assertEq(call.to, address(resolver), "target is resolver");
    (ok,) = call.to.call(call.data); // msg.sender == owner (this test)
  }

  function _inboundImplementation(
    bytes4 version
  ) internal view returns (address) {
    return resolver.getInboundImplementation(abi.encodePacked(version));
  }

  function test_callFor_setsInboundImplementation() public {
    assertTrue(_applyInbound(VERSION, address(verifier)), "apply failed");
    assertEq(_inboundImplementation(VERSION), address(verifier), "version -> verifier mapping");
  }

  function test_zeroVerifier_clearsMapping() public {
    assertTrue(_applyInbound(VERSION, address(verifier)), "set failed");
    assertTrue(_applyInbound(VERSION, address(0)), "clear failed");
    assertEq(_inboundImplementation(VERSION), address(0), "mapping cleared");
  }

  function test_reverts_whenVersionZeroWithNonZeroVerifier() public {
    // version == 0 with a non-zero verifier -> InvalidVersion.
    assertFalse(_applyInbound(bytes4(0), address(verifier)), "should have reverted");
  }

  function test_reverts_whenCallerNotOwner() public {
    BaseScript.Call memory call = script.callFor(address(resolver), script.toInboundArgs(VERSION, address(verifier)));
    vm.prank(address(0xBAD));
    (bool ok,) = call.to.call(call.data); // onlyOwner
    assertFalse(ok, "non-owner should not update inbound implementations");
  }

  function test_toInboundArgs_translatesFields() public view {
    VersionedVerifierResolver.InboundImplementationArgs[] memory args = script.toInboundArgs(VERSION, address(verifier));
    assertEq(args.length, 1);
    assertEq(args[0].version, VERSION);
    assertEq(args[0].verifier, address(verifier));
  }

  // ---------------------------------------------------------------------------
  //  _dedupedDestTags: the tag set derived from lanes whose DEST is this chain
  // ---------------------------------------------------------------------------

  function _lane(
    string memory sourceAlias,
    string memory destAlias,
    bytes4 versionTag
  ) private pure returns (Types.LaneConfig memory lane) {
    lane.source.aliasName = sourceAlias;
    lane.dest.aliasName = destAlias;
    lane.versionTag = versionTag;
  }

  /// @dev In-memory lanes: the selection logic is tag-agnostic, so this needs no
  ///      catalog entries beyond what the tags themselves assert.
  function test_dedupedDestTags_filtersByDestAndDeduplicates() public view {
    Types.LaneConfig[] memory lanes = new Types.LaneConfig[](4);
    lanes[0] = _lane("a", "x", 0x00010001);
    lanes[1] = _lane("b", "x", 0x00010001); // duplicate tag, same dest
    lanes[2] = _lane("c", "x", 0x00010002); // second tag, same dest
    lanes[3] = _lane("x", "d", 0x00010001); // x is SOURCE here: excluded

    bytes4[] memory tags = script.dedupedDestTags(lanes, "x");
    assertEq(tags.length, 2, "two unique tags serve lanes into x");
    assertEq(tags[0], bytes4(0x00010001), "first tag in lane order");
    assertEq(tags[1], bytes4(0x00010002), "second tag deduplicated in");

    bytes4[] memory destOnly = script.dedupedDestTags(lanes, "d");
    assertEq(destOnly.length, 1, "only the x->d lane targets d");
    assertEq(destOnly[0], bytes4(0x00010001));
  }

  function test_dedupedDestTags_emptyWhenNoLaneTargetsChain() public view {
    Types.LaneConfig[] memory lanes = new Types.LaneConfig[](1);
    lanes[0] = _lane("a", "b", 0x00010001);

    assertEq(script.dedupedDestTags(lanes, "elsewhere").length, 0, "no lane has this chain as destination");
  }

  // ---------------------------------------------------------------------------
  //  run: a run that stages nothing still clears the previous run's batch
  // ---------------------------------------------------------------------------

  string internal constant DEST_ALIAS = "zz-scratch-dest-chain";

  function test_run_noDestLanes_removesStaleBatch() public {
    string memory outputAlias = "test/inbound-no-dest-lanes";
    string memory path = _plantStaleBatch(outputAlias, "apply-inbound-implementations");

    script.runSafe(outputAlias, DEST_ALIAS, _fixtureDeployment(DEST_ALIAS), new Types.LaneConfig[](0));

    assertFalse(vm.exists(path), "stale batch removed rather than left importable");
  }

  function test_run_everyVersionCurrent_removesStaleBatch() public {
    string memory outputAlias = "test/inbound-every-version-current";
    string memory path = _plantStaleBatch(outputAlias, "apply-inbound-implementations");
    assertTrue(_applyInbound(VERSION, address(verifier)), "setup: apply failed");
    Types.LaneConfig[] memory lanes = new Types.LaneConfig[](1);
    lanes[0] = _lane("zz-scratch-src-chain", DEST_ALIAS, VERSION);

    script.runSafe(outputAlias, DEST_ALIAS, _fixtureDeployment(DEST_ALIAS), lanes);

    assertFalse(vm.exists(path), "stale batch removed rather than left importable");
  }

  // ---------------------------------------------------------------------------
  //  run: a tag already mapped to another verifier is not re-pointed (L-22)
  // ---------------------------------------------------------------------------

  address internal constant OLD_VERIFIER = address(0x01D);

  function _destLanes() internal pure returns (Types.LaneConfig[] memory lanes) {
    lanes = new Types.LaneConfig[](1);
    lanes[0] = _lane("zz-scratch-src-chain", DEST_ALIAS, VERSION);
  }

  function test_run_liveTagMappedElsewhere_refusesWithoutOverride() public {
    assertTrue(_applyInbound(VERSION, OLD_VERIFIER), "setup: tag live on the old verifier");
    vm.expectRevert(
      bytes(
        string.concat(
          "ApplyInboundImplementationUpdates: tag 0x00010001 already maps to verifier ",
          vm.toString(OLD_VERIFIER),
          " on the resolver; re-pointing it to ",
          vm.toString(address(verifier)),
          " sends messages still pending under it to the new verifier - rotate to a new tag,"
          " or set ALLOW_INBOUND_REPLACE=true once nothing is pending under the old one"
        )
      )
    );
    script.runSafe("test/inbound-live-tag-refused", DEST_ALIAS, _fixtureDeployment(DEST_ALIAS), _destLanes());
  }

  function test_run_liveTagMappedElsewhere_overrideStagesTheRemap() public {
    string memory outputAlias = "test/inbound-live-tag-override";
    string memory path = _plantStaleBatch(outputAlias, "apply-inbound-implementations");
    assertTrue(_applyInbound(VERSION, OLD_VERIFIER), "setup: tag live on the old verifier");

    script.runSafe(outputAlias, DEST_ALIAS, _fixtureDeployment(DEST_ALIAS), _destLanes(), true);

    assertTrue(vm.contains(vm.readFile(path), "\"data\""), "the remap is staged");
  }

  function test_run_unmappedTag_stagesWithoutOverride() public {
    string memory outputAlias = "test/inbound-unmapped-tag";
    string memory path = _plantStaleBatch(outputAlias, "apply-inbound-implementations");
    assertEq(_inboundImplementation(VERSION), address(0), "setup: tag not mapped yet");

    script.runSafe(outputAlias, DEST_ALIAS, _fixtureDeployment(DEST_ALIAS), _destLanes());

    assertTrue(vm.contains(vm.readFile(path), "\"data\""), "first mapping of a tag needs no override");
  }

  //  run: the recorded verifier is checked on-chain before it is staged
  // ---------------------------------------------------------------------------
  function _recordedVerifierError(
    address verifierAddr,
    string memory reason
  ) internal pure returns (bytes memory) {
    return bytes(
      string.concat(
        "ConfigLib: verifier ", vm.toString(verifierAddr), " recorded for 0x00010001 on ", DEST_ALIAS, reason
      )
    );
  }

  function _oneDestLane() internal pure returns (Types.LaneConfig[] memory lanes) {
    lanes = new Types.LaneConfig[](1);
    lanes[0] = _lane("zz-scratch-src-chain", DEST_ALIAS, VERSION);
  }

  function test_run_revertsWhenRecordedVerifierHasNoCode() public {
    address codeless = address(0xC0DE1E55);
    Types.Deployment memory deployment = _fixtureDeployment(DEST_ALIAS);
    deployment.verifiers = _verifiersOf(codeless);
    Types.LaneConfig[] memory lanes = _oneDestLane();
    bytes memory err = _recordedVerifierError(codeless, " has no code - deploy never landed, or wrong --rpc-url?");

    vm.expectRevert(err);
    script.runSafe("test/inbound-codeless-verifier", DEST_ALIAS, deployment, lanes);
  }

  function test_run_revertsWhenRecordedVerifierReportsAnotherTag() public {
    _deploySecondVerifier();
    Types.Deployment memory deployment = _fixtureDeployment(DEST_ALIAS);
    deployment.verifiers = _verifiersOf(address(verifierV2));
    Types.LaneConfig[] memory lanes = _oneDestLane();
    bytes memory err = _recordedVerifierError(address(verifierV2), " reports versionTag 0x00010002");

    vm.expectRevert(err);
    script.runSafe("test/inbound-mislabeled-verifier", DEST_ALIAS, deployment, lanes);
  }
}
