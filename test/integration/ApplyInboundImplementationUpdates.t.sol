// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ApplyInboundImplementationUpdates} from "../../script/configure/ApplyInboundImplementationUpdates.s.sol";
import {BaseScript} from "../../src/lib/BaseScript.sol";
import {Types} from "../../src/lib/Types.sol";
import {CommitteeVerifierSetup} from "./CommitteeVerifierSetup.t.sol";
import {VersionedVerifierResolver} from "@chainlink/contracts-ccip/contracts/ccvs/VersionedVerifierResolver.sol";

contract ApplyInboundImplementationUpdatesHarness is ApplyInboundImplementationUpdates {
  /// @dev Drives run()'s body in SAFE mode with in-memory config: the env and `config/`
  ///      are process-global, so going through them would make the test order-sensitive.
  function runSafe(
    string calldata outputAlias,
    string calldata chainAlias,
    Types.Deployment memory deployment,
    Types.OperatorConfig memory operator,
    Types.LaneConfig[] memory lanes
  ) external {
    _initOutput(OutputMode.SAFE, outputAlias, address(0x5AFE));
    _run(chainAlias, deployment, operator, lanes, false);
  }

  /// @dev `runSafe` with ALLOW_INBOUND_REPLACE set to `allowReplace`.
  function runSafe(
    string calldata outputAlias,
    string calldata chainAlias,
    Types.Deployment memory deployment,
    Types.OperatorConfig memory operator,
    Types.LaneConfig[] memory lanes,
    bool allowReplace
  ) external {
    _initOutput(OutputMode.SAFE, outputAlias, address(0x5AFE));
    _run(chainAlias, deployment, operator, lanes, allowReplace);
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
  //  fixtures: the operator file's verifiers[] entries are the declared tag set
  // ---------------------------------------------------------------------------

  string internal constant DEST_ALIAS = "zz-scratch-dest-chain";
  string internal constant BATCH = "apply-inbound-implementations";

  function _lane(
    string memory sourceAlias,
    string memory destAlias,
    bytes4 versionTag
  ) private pure returns (Types.LaneConfig memory lane) {
    lane.name = "test-lane";
    lane.source.aliasName = sourceAlias;
    lane.dest.aliasName = destAlias;
    lane.versionTag = versionTag;
  }

  function _oneDestLane() internal pure returns (Types.LaneConfig[] memory lanes) {
    lanes = new Types.LaneConfig[](1);
    lanes[0] = _lane("zz-scratch-src-chain", DEST_ALIAS, VERSION);
  }

  function _noLanes() internal pure returns (Types.LaneConfig[] memory) {
    return new Types.LaneConfig[](0);
  }

  /// @dev Declares VERSION only.
  function _operator() internal view returns (Types.OperatorConfig memory operator) {
    operator.aliasName = DEST_ALIAS;
    operator.verifiers = _singleVerifierConfig(_fixtureVerifierConfig(VERSION));
  }

  /// @dev Declares VERSION and VERSION_TAG_V2, in that order.
  function _operatorBoth() internal view returns (Types.OperatorConfig memory operator) {
    operator.aliasName = DEST_ALIAS;
    operator.verifiers = new Types.VerifierConfig[](2);
    operator.verifiers[0] = _fixtureVerifierConfig(VERSION);
    operator.verifiers[1] = _fixtureVerifierConfig(VERSION_TAG_V2);
  }

  /// @dev Records VERSION and VERSION_TAG_V2; deploys the second verifier.
  function _deploymentBoth() internal returns (Types.Deployment memory deployment) {
    _deploySecondVerifier();
    deployment = _fixtureDeployment(DEST_ALIAS);
    deployment.verifiers = new Types.VerifierDeployment[](2);
    deployment.verifiers[0] = _verifierRecord(VERSION, address(verifier));
    deployment.verifiers[1] = _verifierRecord(VERSION_TAG_V2, address(verifierV2));
  }

  // ---------------------------------------------------------------------------
  //  argsFor: one upsert per declared tag the resolver does not map yet
  // ---------------------------------------------------------------------------

  function test_argsFor_stagesADeclaredTagNotMappedYet() public view {
    (VersionedVerifierResolver.InboundImplementationArgs[] memory args, uint256 declared) =
      script.argsFor(_fixtureDeployment(DEST_ALIAS), _operator());

    assertEq(declared, 1, "one tag declared");
    assertEq(args.length, 1, "and staged");
    assertEq(args[0].version, VERSION);
    assertEq(args[0].verifier, address(verifier), "mapped to its recorded verifier");
  }

  function test_argsFor_skipsTagAlreadyCurrentButStillCountsIt() public {
    assertTrue(_applyInbound(VERSION, address(verifier)), "setup: apply failed");

    (VersionedVerifierResolver.InboundImplementationArgs[] memory args, uint256 declared) =
      script.argsFor(_fixtureDeployment(DEST_ALIAS), _operator());

    assertEq(declared, 1, "the tag still counts as declared");
    assertEq(args.length, 0, "but nothing to stage");
  }

  function test_argsFor_stagesOnlyTheTagThatChanged() public {
    Types.Deployment memory deployment = _deploymentBoth();
    assertTrue(_applyInbound(VERSION, address(verifier)), "setup: apply failed");

    (VersionedVerifierResolver.InboundImplementationArgs[] memory args, uint256 declared) =
      script.argsFor(deployment, _operatorBoth());

    assertEq(declared, 2, "two tags declared");
    assertEq(args.length, 1, "trimmed to the staged count");
    assertEq(args[0].version, VERSION_TAG_V2);
    assertEq(args[0].verifier, address(verifierV2));
  }

  function test_argsFor_restagesATagMappedToAnotherVerifier() public {
    assertTrue(_applyInbound(VERSION, address(0xBAD)), "setup: apply failed");

    (VersionedVerifierResolver.InboundImplementationArgs[] memory args, uint256 declared) =
      script.argsFor(_fixtureDeployment(DEST_ALIAS), _operator());

    assertEq(declared, 1);
    assertEq(args.length, 1);
    assertEq(args[0].verifier, address(verifier), "back to the recorded verifier");
  }

  function test_argsFor_leavesOutARecordedVerifierTheOperatorFileDoesNotDeclare() public {
    Types.Deployment memory deployment = _deploymentBoth();

    (VersionedVerifierResolver.InboundImplementationArgs[] memory args, uint256 declared) =
      script.argsFor(deployment, _operator());

    assertEq(declared, 1, "only VERSION is declared");
    assertEq(args.length, 1);
    assertEq(args[0].version, VERSION, "the undeclared recorded tag is not staged");
  }

  function test_argsFor_revertsWhenADeclaredTagHasNoRecordedVerifier() public {
    Types.Deployment memory deployment = _fixtureDeployment(DEST_ALIAS);
    Types.OperatorConfig memory operator = _operatorBoth();

    vm.expectRevert(
      bytes(
        string.concat(
          "ConfigLib: no verifier with versionTag 0x00010002 recorded for ", DEST_ALIAS, " - deploy that verifier first"
        )
      )
    );
    // the expected revert is the assertion; the call returns no value
    // forge-lint: disable-next-line(unused-return)
    script.argsFor(deployment, operator);
  }

  // ---------------------------------------------------------------------------
  //  removalsFor: versions the resolver maps that no verifiers[] entry declares
  // ---------------------------------------------------------------------------

  function test_removalsFor_withoutTheOptIn_stagesNothing() public {
    Types.Deployment memory deployment = _deploymentBoth();
    assertTrue(_applyInbound(VERSION_TAG_V2, address(verifierV2)), "setup: apply failed");

    assertEq(script.removalsFor(deployment, _operator()).length, 0, "undeclared version only warned about");
  }

  function test_removalsFor_withTheOptIn_stagesEveryUndeclaredVersion() public {
    _deploySecondVerifier();
    assertTrue(_applyInbound(VERSION, address(verifier)), "setup: apply failed");
    assertTrue(_applyInbound(VERSION_TAG_V2, address(verifierV2)), "setup: apply failed");
    assertTrue(_applyInbound(0xDEADBEEF, address(0xBAD)), "setup: apply failed");
    script.setRemoveUndeclared(true);

    VersionedVerifierResolver.InboundImplementationArgs[] memory removals =
      script.removalsFor(_fixtureDeployment(DEST_ALIAS), _operator());

    assertEq(removals.length, 2, "both undeclared versions, not the declared one");
    assertEq(removals[0].version, VERSION_TAG_V2, "a retired verifier's version");
    assertEq(removals[1].version, bytes4(0xDEADBEEF), "a version config never declared");
    assertEq(removals[0].verifier, address(0), "a removal maps the version to zero");
    assertEq(removals[1].verifier, address(0), "a removal maps the version to zero");
  }

  function test_removalsFor_withTheOptIn_revertsWhenTheVersionIsStillRecorded() public {
    Types.Deployment memory deployment = _deploymentBoth();
    Types.OperatorConfig memory operator = _operator();
    assertTrue(_applyInbound(VERSION_TAG_V2, address(verifierV2)), "setup: apply failed");
    script.setRemoveUndeclared(true);

    vm.expectRevert(
      bytes(
        string.concat(
          "ApplyInboundImplementationUpdates: versionTag 0x00010002 has no verifiers[] entry",
          " but is still in the deployment record of ",
          DEST_ALIAS,
          " - restore the verifiers[] entry, or delete the record entry first if the verifier is retired"
        )
      )
    );
    // the expected revert is the assertion; the call returns no value
    // forge-lint: disable-next-line(unused-return)
    script.removalsFor(deployment, operator);
  }

  function test_removalsFor_nothingUndeclared_isEmpty() public {
    assertTrue(_applyInbound(VERSION, address(verifier)), "setup: apply failed");
    script.setRemoveUndeclared(true);

    assertEq(script.removalsFor(_fixtureDeployment(DEST_ALIAS), _operator()).length, 0, "declared version stays");
  }

  // ---------------------------------------------------------------------------
  //  run: upserts and removals go out as one call
  // ---------------------------------------------------------------------------

  function test_run_stagesADeclaredTagNoLanePins() public {
    string memory outputAlias = "test/inbound-no-lane-pins-tag";
    Types.Deployment memory deployment = _deploymentBoth();
    assertTrue(_applyInbound(VERSION, address(verifier)), "setup: apply failed");

    script.runSafe(outputAlias, DEST_ALIAS, deployment, _operatorBoth(), _oneDestLane());

    assertEq(_execBatch(_batchPath(outputAlias, BATCH)), 1, "one call");
    assertEq(_inboundImplementation(VERSION_TAG_V2), address(verifierV2), "the new tag is mapped");
    assertEq(_inboundImplementation(VERSION), address(verifier), "the lane's tag is untouched");
  }

  function test_run_stagesADeclaredTagOnAChainNoLaneTargets() public {
    string memory outputAlias = "test/inbound-no-dest-lanes";

    script.runSafe(outputAlias, DEST_ALIAS, _fixtureDeployment(DEST_ALIAS), _operator(), _noLanes());

    assertEq(_execBatch(_batchPath(outputAlias, BATCH)), 1, "one call");
    assertEq(_inboundImplementation(VERSION), address(verifier));
  }

  function test_run_withTheOptIn_upsertsAndRemovesInOneCall() public {
    string memory outputAlias = "test/inbound-upsert-and-remove";
    _deploySecondVerifier();
    assertTrue(_applyInbound(VERSION_TAG_V2, address(verifierV2)), "setup: apply failed");
    script.setRemoveUndeclared(true);

    script.runSafe(outputAlias, DEST_ALIAS, _fixtureDeployment(DEST_ALIAS), _operator(), _oneDestLane());

    assertEq(_execBatch(_batchPath(outputAlias, BATCH)), 1, "one call carries both");
    assertEq(_inboundImplementation(VERSION), address(verifier), "declared tag mapped");
    assertEq(_inboundImplementation(VERSION_TAG_V2), address(0), "undeclared tag cleared");
    assertEq(resolver.getAllInboundImplementations().length, 1, "and no longer listed");
  }

  function test_run_withoutTheOptIn_leavesTheUndeclaredVersionMapped() public {
    string memory outputAlias = "test/inbound-undeclared-left";
    string memory path = _plantStaleBatch(outputAlias, BATCH);
    Types.Deployment memory deployment = _deploymentBoth();
    assertTrue(_applyInbound(VERSION, address(verifier)), "setup: apply failed");
    assertTrue(_applyInbound(VERSION_TAG_V2, address(verifierV2)), "setup: apply failed");

    script.runSafe(outputAlias, DEST_ALIAS, deployment, _operator(), _oneDestLane());

    assertFalse(vm.exists(path), "nothing staged");
    assertEq(_inboundImplementation(VERSION_TAG_V2), address(verifierV2), "still mapped");
  }

  function test_run_revertsWhenALaneIntoTheChainPinsAnUndeclaredTag() public {
    Types.Deployment memory deployment = _deploymentBoth();
    Types.LaneConfig[] memory lanes = new Types.LaneConfig[](1);
    lanes[0] = _lane("zz-scratch-src-chain", DEST_ALIAS, VERSION_TAG_V2);
    Types.OperatorConfig memory operator = _operator();
    script.setRemoveUndeclared(true);

    vm.expectRevert(
      bytes(
        string.concat(
          "ApplyInboundImplementationUpdates: lane test-lane pins versionTag 0x00010002,",
          " which has no verifiers[] entry in config/operator/chains/",
          DEST_ALIAS,
          ".json"
        )
      )
    );
    script.runSafe("test/inbound-lane-pins-undeclared", DEST_ALIAS, deployment, operator, lanes);
  }

  function test_run_aLaneFromTheChainMayPinAnUndeclaredTag() public {
    string memory outputAlias = "test/inbound-source-lane-ignored";
    Types.LaneConfig[] memory lanes = new Types.LaneConfig[](1);
    lanes[0] = _lane(DEST_ALIAS, "zz-scratch-other-chain", VERSION_TAG_V2);

    script.runSafe(outputAlias, DEST_ALIAS, _fixtureDeployment(DEST_ALIAS), _operator(), lanes);

    assertEq(_execBatch(_batchPath(outputAlias, BATCH)), 1, "only lanes INTO the chain are checked");
  }

  // ---------------------------------------------------------------------------
  //  run: a run that stages nothing still clears the previous run's batch
  // ---------------------------------------------------------------------------

  function test_run_noDeclaredVerifiers_removesStaleBatch() public {
    string memory outputAlias = "test/inbound-no-declared-verifiers";
    string memory path = _plantStaleBatch(outputAlias, BATCH);
    Types.OperatorConfig memory operator;
    operator.aliasName = DEST_ALIAS;

    script.runSafe(outputAlias, DEST_ALIAS, _fixtureDeployment(DEST_ALIAS), operator, _noLanes());

    assertFalse(vm.exists(path), "stale batch removed rather than left importable");
  }

  function test_run_everyVersionCurrent_removesStaleBatch() public {
    string memory outputAlias = "test/inbound-every-version-current";
    string memory path = _plantStaleBatch(outputAlias, BATCH);
    assertTrue(_applyInbound(VERSION, address(verifier)), "setup: apply failed");

    script.runSafe(outputAlias, DEST_ALIAS, _fixtureDeployment(DEST_ALIAS), _operator(), _oneDestLane());

    assertFalse(vm.exists(path), "stale batch removed rather than left importable");
  }

  // ---------------------------------------------------------------------------
  //  run: a tag already mapped to another verifier is not re-pointed (L-22)
  // ---------------------------------------------------------------------------

  address internal constant OLD_VERIFIER = address(0x01D);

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
    script.runSafe(
      "test/inbound-live-tag-refused", DEST_ALIAS, _fixtureDeployment(DEST_ALIAS), _operator(), _oneDestLane()
    );
  }

  function test_run_liveTagMappedElsewhere_overrideStagesTheRemap() public {
    string memory outputAlias = "test/inbound-live-tag-override";
    string memory path = _plantStaleBatch(outputAlias, "apply-inbound-implementations");
    assertTrue(_applyInbound(VERSION, OLD_VERIFIER), "setup: tag live on the old verifier");

    script.runSafe(outputAlias, DEST_ALIAS, _fixtureDeployment(DEST_ALIAS), _operator(), _oneDestLane(), true);

    assertTrue(vm.contains(vm.readFile(path), "\"data\""), "the remap is staged");
  }

  function test_run_unmappedTag_stagesWithoutOverride() public {
    string memory outputAlias = "test/inbound-unmapped-tag";
    string memory path = _plantStaleBatch(outputAlias, "apply-inbound-implementations");
    assertEq(_inboundImplementation(VERSION), address(0), "setup: tag not mapped yet");

    script.runSafe(outputAlias, DEST_ALIAS, _fixtureDeployment(DEST_ALIAS), _operator(), _oneDestLane());

    assertTrue(vm.contains(vm.readFile(path), "\"data\""), "first mapping of a tag needs no override");
  }

  // ---------------------------------------------------------------------------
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

  function test_run_revertsWhenRecordedVerifierHasNoCode() public {
    address codeless = address(0xC0DE1E55);
    Types.Deployment memory deployment = _fixtureDeployment(DEST_ALIAS);
    deployment.verifiers = _verifiersOf(codeless);
    Types.OperatorConfig memory operator = _operator();
    Types.LaneConfig[] memory lanes = _oneDestLane();
    bytes memory err = _recordedVerifierError(codeless, " has no code - deploy never landed, or wrong --rpc-url?");

    vm.expectRevert(err);
    script.runSafe("test/inbound-codeless-verifier", DEST_ALIAS, deployment, operator, lanes);
  }

  function test_run_revertsWhenRecordedVerifierReportsAnotherTag() public {
    _deploySecondVerifier();
    Types.Deployment memory deployment = _fixtureDeployment(DEST_ALIAS);
    deployment.verifiers = _verifiersOf(address(verifierV2));
    Types.OperatorConfig memory operator = _operator();
    Types.LaneConfig[] memory lanes = _oneDestLane();
    bytes memory err = _recordedVerifierError(address(verifierV2), " reports versionTag 0x00010002");

    vm.expectRevert(err);
    script.runSafe("test/inbound-mislabeled-verifier", DEST_ALIAS, deployment, operator, lanes);
  }

  /// @dev A mislabeled record the resolver already routes to still fails, rather than reading as current.
  function test_run_revertsOnMislabeledVerifierAlreadyMapped() public {
    _deploySecondVerifier();
    assertTrue(_applyInbound(VERSION, address(verifierV2)), "setup: apply failed");
    Types.Deployment memory deployment = _fixtureDeployment(DEST_ALIAS);
    deployment.verifiers = _verifiersOf(address(verifierV2));
    Types.OperatorConfig memory operator = _operator();
    Types.LaneConfig[] memory lanes = _oneDestLane();
    bytes memory err = _recordedVerifierError(address(verifierV2), " reports versionTag 0x00010002");

    vm.expectRevert(err);
    script.runSafe("test/inbound-mislabeled-verifier-mapped", DEST_ALIAS, deployment, operator, lanes);
  }
}
