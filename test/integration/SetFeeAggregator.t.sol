// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {SetFeeAggregator} from "../../script/configure/SetFeeAggregator.s.sol";
import {BaseScript} from "../../src/lib/BaseScript.sol";
import {ConfigLib} from "../../src/lib/ConfigLib.sol";
import {Types} from "../../src/lib/Types.sol";
import {CommitteeVerifierSetup} from "./CommitteeVerifierSetup.t.sol";

/// @dev Drives run()'s body in SAFE mode with in-memory config: the env and `config/` are
///      process-global, so going through them would make the test order-sensitive.
contract SetFeeAggregatorHarness is SetFeeAggregator {
  function runSafe(
    string calldata outputAlias,
    string calldata chainAlias,
    Types.OperatorConfig memory operator,
    Types.Deployment memory deployment
  ) external {
    _initOutput(OutputMode.SAFE, outputAlias, address(0x5AFE));
    _run(chainAlias, operator, deployment);
  }
}

/// @notice Exercises the resolver SetFeeAggregator builder against the real audited
///         VersionedVerifierResolver (deployed by the fixture, owned by this test).
contract SetFeeAggregatorTest is CommitteeVerifierSetup {
  SetFeeAggregator internal script;

  address internal constant RESOLVER_FEE_AGG = address(0xFEE2);

  function setUp() public override {
    super.setUp();
    script = new SetFeeAggregator();
  }

  function _applyFeeAggregator(
    address feeAggregator
  ) internal returns (bool ok) {
    BaseScript.Call memory call = script.callFor(address(resolver), feeAggregator);
    assertEq(call.to, address(resolver), "target is resolver");
    (ok,) = call.to.call(call.data); // msg.sender == owner (this test)
  }

  function test_callFor_setsResolverFeeAggregator() public {
    assertTrue(_applyFeeAggregator(RESOLVER_FEE_AGG), "apply failed");
    assertEq(resolver.getFeeAggregator(), RESOLVER_FEE_AGG, "resolver feeAggregator");
  }

  function test_reverts_whenCallerNotOwner() public {
    BaseScript.Call memory call = script.callFor(address(resolver), RESOLVER_FEE_AGG);
    vm.prank(address(0xBAD));
    (bool ok,) = call.to.call(call.data); // onlyOwner
    assertFalse(ok, "non-owner should not set resolver fee aggregator");
  }

  function test_readsResolverFeeAggregator_fromExampleRoles() public view {
    Types.OperatorConfig memory operator = ConfigLib.readOperatorByPath("config/operator/chains/sepolia.example.json");
    // The resolver fee aggregator is DISTINCT from the verifier's (see roles example).
    assertEq(
      operator.resolver.roles.feeAggregator, address(0x2000000000000000000000000000000000000005), "resolver fee agg"
    );
    assertTrue(
      operator.resolver.roles.feeAggregator != ConfigLib.verifierConfigByTag(operator, VERSION_TAG).roles.feeAggregator,
      "two distinct fee destinations"
    );
  }

  // ---- feeAggregator policy: fatal unless ALLOW_ZERO_FEE_AGGREGATOR waives it ----

  function test_nonZeroFeeAggregator_passesWithoutWaiver() public view {
    script.validateFeeAggregator(RESOLVER_FEE_AGG);
  }

  function test_reverts_zeroFeeAggregatorWithoutWaiver() public {
    vm.expectRevert(bytes(script.ZERO_FEE_AGGREGATOR_ERROR()));
    script.validateFeeAggregator(address(0));
  }

  function test_allowZeroFeeAggregator_waivesZero() public {
    script.setAllowZeroFeeAggregator(true);
    script.validateFeeAggregator(address(0));
  }

  // ---- run: the recorded resolver must have code before a call is staged ----

  string internal constant CHAIN_ALIAS = "zz-scratch-chain";

  function _operator() internal pure returns (Types.OperatorConfig memory operator) {
    operator.resolver.roles.feeAggregator = RESOLVER_FEE_AGG;
  }

  function test_run_revertsWhenRecordedResolverHasNoCode() public {
    address codeless = address(0xC0DE1E55);
    Types.Deployment memory deployment = _fixtureDeployment(CHAIN_ALIAS);
    deployment.resolver = codeless;
    SetFeeAggregatorHarness harness = new SetFeeAggregatorHarness();
    Types.OperatorConfig memory operator = _operator();
    bytes memory err = bytes(
      string.concat("BaseScript: no code at resolver ", vm.toString(codeless), " - wrong --rpc-url, or none passed?")
    );

    vm.expectRevert(err);
    harness.runSafe("test/set-fee-aggregator-codeless", CHAIN_ALIAS, operator, deployment);
  }

  function test_run_revertsWhenResolverNotRecorded() public {
    Types.Deployment memory deployment = _fixtureDeployment(CHAIN_ALIAS);
    deployment.resolver = address(0);
    SetFeeAggregatorHarness harness = new SetFeeAggregatorHarness();
    Types.OperatorConfig memory operator = _operator();

    vm.expectRevert("BaseScript: resolver is unset - not recorded in config?");
    harness.runSafe("test/set-fee-aggregator-unrecorded", CHAIN_ALIAS, operator, deployment);
  }

  function test_run_stagesCallForDeployedResolver() public {
    string memory outputAlias = "test/set-fee-aggregator-deployed";
    string memory path = string.concat("out/safe/", outputAlias, "/set-fee-aggregator-resolver.json");

    new SetFeeAggregatorHarness().runSafe(outputAlias, CHAIN_ALIAS, _operator(), _fixtureDeployment(CHAIN_ALIAS));

    assertTrue(vm.exists(path), "batch written for the deployed resolver");
    vm.removeFile(path);
  }
}
