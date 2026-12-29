// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {SweepFees} from "../../script/fees/SweepFees.s.sol";
import {BaseScript} from "../../src/lib/BaseScript.sol";
import {Types} from "../../src/lib/Types.sol";
import {MockERC20} from "../mocks/MockERC20.sol";
import {FeeScriptsSetup} from "./FeeScriptsSetup.t.sol";

/// @dev Drives run()'s body in SAFE mode with in-memory config: the env and `config/` are
///      process-global, so going through them would make the test order-sensitive.
contract SweepFeesHarness is SweepFees {
  function runSafe(
    string calldata outputAlias,
    Types.Deployment memory deployment,
    Types.OperatorConfig memory operator,
    address[] memory feeTokens,
    bool skipZeroBalances
  ) external {
    _initOutput(OutputMode.SAFE, outputAlias, address(0x5AFE));
    _run(deployment.aliasName, deployment, operator, feeTokens, skipZeroBalances);
  }

  function runSafeScoped(
    string calldata outputAlias,
    Types.Deployment memory deployment,
    Types.OperatorConfig memory operator,
    address[] memory feeTokens,
    bool skipZeroBalances,
    Scope memory scope
  ) external {
    _initOutput(OutputMode.SAFE, outputAlias, address(0x5AFE));
    _run(deployment.aliasName, deployment, operator, feeTokens, skipZeroBalances, scope);
  }
}

/// @dev Code with a catch-all fallback that returns nothing: every call to it "succeeds".
contract SilentFallback {
  fallback() external {}
}

/// @dev Code with a catch-all fallback that returns 16 bytes: too short for any word.
contract ShortFallback {
  fallback() external {
    assembly {
      mstore(0, 1)
      return(0, 16)
    }
  }
}

/// @notice Exercises buildSweepBatch - the composed config-in, batch-out seam run()
///         drives - and its parts, against the real audited contracts.
contract SweepFeesTest is FeeScriptsSetup {
  SweepFees internal script;

  function setUp() public override {
    super.setUp();
    script = new SweepFees();
  }

  // ---------------------------------------------------------------------------
  //  sweepableTokens: entry validation
  // ---------------------------------------------------------------------------

  /// @dev L-29: a broken entry in the append-only feeTokens is skipped, not fatal: it
  ///      must not block the healthy tokens.
  function test_sweepableTokens_skipsZeroAddress() public view {
    address[] memory tokens = _bothTokens();
    tokens[1] = address(0);

    address[] memory kept = script.sweepableTokens(address(verifier), tokens, true);
    assertEq(kept.length, 1, "the zero entry is dropped");
    assertEq(kept[0], address(tokenA));
  }

  function test_sweepableTokens_skipsCodelessToken() public view {
    address[] memory tokens = new address[](2);
    tokens[0] = address(0x60057);
    tokens[1] = address(tokenA);

    address[] memory kept = script.sweepableTokens(address(verifier), tokens, true);
    assertEq(kept.length, 1, "the codeless entry is dropped");
    assertEq(kept[0], address(tokenA));
  }

  /// @dev An address with code that is not an ERC20 (here: the resolver itself) is
  ///      dropped at build time instead of reverting the withdraw on-chain.
  function test_sweepableTokens_skipsNonErc20() public view {
    address[] memory tokens = new address[](2);
    tokens[0] = address(resolver);
    tokens[1] = address(tokenA);

    address[] memory kept = script.sweepableTokens(address(verifier), tokens, true);
    assertEq(kept.length, 1, "the non-ERC20 entry is dropped");
    assertEq(kept[0], address(tokenA));
  }

  // ---------------------------------------------------------------------------
  //  sweepableTokens: the SKIP_ZERO_BALANCES filter
  // ---------------------------------------------------------------------------

  function test_sweepableTokens_keepsOnlyHeldTokens() public view {
    address[] memory verifierKept = script.sweepableTokens(address(verifier), _bothTokens(), true);
    assertEq(verifierKept.length, 2, "verifier holds tokenA and tokenB");
    assertEq(verifierKept[0], address(tokenA));
    assertEq(verifierKept[1], address(tokenB));

    address[] memory resolverKept = script.sweepableTokens(address(resolver), _bothTokens(), true);
    assertEq(resolverKept.length, 1, "resolver holds only tokenA");
    assertEq(resolverKept[0], address(tokenA));
  }

  function test_sweepableTokens_emptyWhenTargetHoldsNothing() public view {
    address[] memory kept = script.sweepableTokens(address(0xFEE), _bothTokens(), true);
    assertEq(kept.length, 0, "no balances, nothing kept");
  }

  /// @dev Flag off: every configured token is staged regardless of balance, so a batch
  ///      executed much later also sweeps fees that accrue in between.
  function test_sweepableTokens_disabledFlagKeepsAllTokens() public view {
    address[] memory kept = script.sweepableTokens(address(0xFEE), _bothTokens(), false);
    assertEq(kept.length, 2, "flag off: full list, balances ignored");
    assertEq(kept[0], address(tokenA));
    assertEq(kept[1], address(tokenB));
  }

  // ---------------------------------------------------------------------------
  //  buildSweepBatch: config + chain state in, the whole batch out
  // ---------------------------------------------------------------------------

  function _rolesWithAggregators(
    address verifierAggregator,
    address resolverAggregator
  ) private pure returns (Types.OperatorConfig memory operator) {
    operator.verifiers = new Types.VerifierConfig[](1);
    operator.verifiers[0].versionTag = VERSION_TAG;
    operator.verifiers[0].roles.feeAggregator = verifierAggregator;
    operator.resolver.roles.feeAggregator = resolverAggregator;
  }

  function test_batch_stagesBothWhenFullyConfigured() public view {
    BaseScript.Call[] memory calls =
      script.buildSweepBatch(_deployment(), _rolesWithAggregators(VERIFIER_AGG, RESOLVER_AGG), _bothTokens(), true);

    assertEq(calls.length, 2, "verifier + resolver");
    assertEq(calls[0].to, address(verifier), "verifier first");
    assertEq(calls[1].to, address(resolver), "resolver second");
    assertEq(
      keccak256(calls[0].data),
      keccak256(script.buildWithdrawCall(address(verifier), _bothTokens()).data),
      "verifier sweeps both held tokens"
    );

    // The batch must carry the FILTERED list: the resolver holds no tokenB, and the
    // executing test cannot catch this (the on-chain withdraw skips zeros anyway).
    address[] memory onlyA = new address[](1);
    onlyA[0] = address(tokenA);
    assertEq(
      keccak256(calls[1].data),
      keccak256(script.buildWithdrawCall(address(resolver), onlyA).data),
      "resolver call omits the token it does not hold"
    );
  }

  /// @dev The point of per-contract gating: the verifier not being in use (no aggregator
  ///      on-chain or in config) must not block the resolver's accrued fees, and vice versa.
  function test_batch_unusedVerifierDoesNotBlockResolver() public {
    _setVerifierAggregator(address(0));

    BaseScript.Call[] memory calls =
      script.buildSweepBatch(_deployment(), _rolesWithAggregators(address(0), RESOLVER_AGG), _bothTokens(), true);

    assertEq(calls.length, 1, "verifier skipped, resolver staged");
    assertEq(calls[0].to, address(resolver));
  }

  function test_batch_unusedResolverDoesNotBlockVerifier() public {
    resolver.setFeeAggregator(address(0));

    BaseScript.Call[] memory calls =
      script.buildSweepBatch(_deployment(), _rolesWithAggregators(VERIFIER_AGG, address(0)), _bothTokens(), true);

    assertEq(calls.length, 1, "resolver skipped, verifier staged");
    assertEq(calls[0].to, address(verifier));
  }

  /// @dev A contract holding nothing is skipped without blocking the other either.
  function test_batch_noBalanceSkipsOnlyThatContract() public view {
    address[] memory onlyB = new address[](1);
    onlyB[0] = address(tokenB); // the resolver holds only tokenA

    BaseScript.Call[] memory calls =
      script.buildSweepBatch(_deployment(), _rolesWithAggregators(VERIFIER_AGG, RESOLVER_AGG), onlyB, true);

    assertEq(calls.length, 1, "resolver has no tokenB; verifier staged");
    assertEq(calls[0].to, address(verifier));
  }

  function test_batch_emptyWhenNothingSweepable() public {
    _setVerifierAggregator(address(0));
    resolver.setFeeAggregator(address(0));

    BaseScript.Call[] memory calls =
      script.buildSweepBatch(_deployment(), _rolesWithAggregators(address(0), address(0)), _bothTokens(), true);

    assertEq(calls.length, 0, "both skipped: nothing sweepable");
  }

  /// @dev Fees accrue on old verifiers from in-flight messages while they drain, so
  ///      the batch must cover EVERY recorded verifier, each with the filtered token
  ///      list it actually holds.
  function test_batch_sweepsEveryVerifier() public {
    _deploySecondVerifier(); // its constructor aggregator is FEE_AGGREGATOR
    tokenA.mint(address(verifierV2), 5e18); // gen 2 holds only tokenA

    Types.Deployment memory deployment = _deployment();
    deployment.verifiers = new Types.VerifierDeployment[](2);
    deployment.verifiers[0].versionTag = VERSION_TAG;
    deployment.verifiers[0].addr = address(verifier);
    deployment.verifiers[1].versionTag = VERSION_TAG_V2;
    deployment.verifiers[1].addr = address(verifierV2);
    Types.OperatorConfig memory operator = _rolesWithAggregators(VERIFIER_AGG, RESOLVER_AGG);
    operator.verifiers = new Types.VerifierConfig[](2);
    operator.verifiers[0].versionTag = VERSION_TAG;
    operator.verifiers[0].roles.feeAggregator = VERIFIER_AGG;
    operator.verifiers[1].versionTag = VERSION_TAG_V2;
    operator.verifiers[1].roles.feeAggregator = FEE_AGGREGATOR;

    BaseScript.Call[] memory calls = script.buildSweepBatch(deployment, operator, _bothTokens(), true);

    assertEq(calls.length, 3, "verifier 1 + verifier 2 + resolver");
    assertEq(calls[0].to, address(verifier), "verifier 1 first");
    assertEq(calls[1].to, address(verifierV2), "verifier 2 second");
    assertEq(calls[2].to, address(resolver), "resolver last");

    address[] memory onlyA = new address[](1);
    onlyA[0] = address(tokenA);
    assertEq(
      keccak256(calls[1].data),
      keccak256(script.buildWithdrawCall(address(verifierV2), onlyA).data),
      "verifier 2 sweeps only the token it holds"
    );
  }

  /// @dev A recorded verifier with no roles entry cannot be aggregator-checked, so it is
  ///      skipped as a problem; the others still sweep.
  function test_batch_skipsVerifierWithNoRolesEntry() public {
    _deploySecondVerifier();
    tokenA.mint(address(verifierV2), 5e18);

    Types.Deployment memory deployment = _deployment();
    deployment.verifiers = new Types.VerifierDeployment[](2);
    deployment.verifiers[0].versionTag = VERSION_TAG;
    deployment.verifiers[0].addr = address(verifier);
    deployment.verifiers[1].versionTag = VERSION_TAG_V2;
    deployment.verifiers[1].addr = address(verifierV2);
    Types.OperatorConfig memory operator = _rolesWithAggregators(VERIFIER_AGG, RESOLVER_AGG); // only verifier 1

    (BaseScript.Call[] memory calls, uint256 problems) =
      script.buildSweepBatch(deployment, operator, _bothTokens(), true, _all());

    assertEq(problems, 1, "verifier 2 reported");
    assertEq(calls.length, 2, "verifier 1 + resolver still swept");
    assertEq(calls[0].to, address(verifier));
    assertEq(calls[1].to, address(resolver));
  }

  function test_batch_skipsUndeclaredIntent() public view {
    (BaseScript.Call[] memory calls, uint256 problems) = script.buildSweepBatch(
      _deployment(), _rolesWithAggregators(address(0), RESOLVER_AGG), _bothTokens(), true, _all()
    );
    assertEq(problems, 1, "verifier aggregator only on-chain: drift");
    assertEq(calls.length, 1, "the resolver still sweeps");
    assertEq(calls[0].to, address(resolver));
  }

  /// @dev An unset on-chain aggregator with one intended in config is drift like any
  ///      other mismatch, not the not-in-use skip.
  function test_batch_skipsIntendedButUnsetAggregator() public {
    _setVerifierAggregator(address(0));

    (BaseScript.Call[] memory calls, uint256 problems) = script.buildSweepBatch(
      _deployment(), _rolesWithAggregators(VERIFIER_AGG, RESOLVER_AGG), _bothTokens(), true, _all()
    );
    assertEq(problems, 1);
    assertEq(calls.length, 1);
    assertEq(calls[0].to, address(resolver));
  }

  /// @dev Drift on the resolver never sends its fees to an unintended address: it is
  ///      skipped, and the verifier still sweeps.
  function test_batch_skipsAggregatorDrift() public view {
    (BaseScript.Call[] memory calls, uint256 problems) = script.buildSweepBatch(
      _deployment(), _rolesWithAggregators(VERIFIER_AGG, address(0xD41F7)), _bothTokens(), true, _all()
    );
    assertEq(problems, 1);
    assertEq(calls.length, 1, "resolver skipped");
    assertEq(calls[0].to, address(verifier));
  }

  // ---------------------------------------------------------------------------
  //  L-29: one broken entry never blocks the chain's sweep
  // ---------------------------------------------------------------------------

  /// @dev The finding's case: a recorded verifier with no code (stale or wrong-chain
  ///      record) used to revert the whole run, blocking the resolver's fees.
  function test_batch_phantomVerifierDoesNotBlockResolver() public view {
    Types.Deployment memory deployment = _deployment();
    deployment.verifiers[0].addr = address(0xDEAD0001);

    (BaseScript.Call[] memory calls, uint256 problems) =
      script.buildSweepBatch(deployment, _rolesWithAggregators(VERIFIER_AGG, RESOLVER_AGG), _bothTokens(), true, _all());
    assertEq(problems, 1);
    assertEq(calls.length, 1);
    assertEq(calls[0].to, address(resolver));
  }

  function test_batch_wrongContractAtVerifierDoesNotBlockResolver() public view {
    Types.Deployment memory deployment = _deployment();
    deployment.verifiers[0].addr = address(tokenA); // code, but no getDynamicConfig

    (BaseScript.Call[] memory calls, uint256 problems) =
      script.buildSweepBatch(deployment, _rolesWithAggregators(VERIFIER_AGG, RESOLVER_AGG), _bothTokens(), true, _all());
    assertEq(problems, 1);
    assertEq(calls.length, 1);
    assertEq(calls[0].to, address(resolver));
  }

  function test_batch_brokenTokenDoesNotBlockHealthyTokens() public view {
    address[] memory tokens = new address[](3);
    tokens[0] = address(tokenA);
    tokens[1] = address(0x60057); // codeless
    tokens[2] = address(resolver); // not an ERC20

    (BaseScript.Call[] memory calls, uint256 problems) =
      script.buildSweepBatch(_deployment(), _rolesWithAggregators(VERIFIER_AGG, RESOLVER_AGG), tokens, true, _all());
    // codeless once (validated once for the run); non-ERC20 once per contract.
    assertEq(problems, 3);
    address[] memory onlyA = new address[](1);
    onlyA[0] = address(tokenA);
    assertEq(calls.length, 2);
    assertEq(keccak256(calls[1].data), keccak256(script.buildWithdrawCall(address(resolver), onlyA).data));
  }

  /// @dev A fallback that answers every call with nothing or too little would make a
  ///      typed call's result undecodable, a revert try/catch cannot catch. Such a token is
  ///      skipped like any other non-ERC20 and the healthy token is still swept.
  function test_batch_tokenWithAFallbackDoesNotAbortTheRun() public {
    address[] memory tokens = new address[](3);
    tokens[0] = address(tokenA);
    tokens[1] = address(new SilentFallback());
    tokens[2] = address(new ShortFallback());

    (BaseScript.Call[] memory calls, uint256 problems) =
      script.buildSweepBatch(_deployment(), _rolesWithAggregators(VERIFIER_AGG, RESOLVER_AGG), tokens, true, _all());
    assertEq(problems, 4, "both tokens, once per contract");
    address[] memory onlyA = new address[](1);
    onlyA[0] = address(tokenA);
    assertEq(calls.length, 2);
    assertEq(keccak256(calls[0].data), keccak256(script.buildWithdrawCall(address(verifier), onlyA).data));
    assertEq(keccak256(calls[1].data), keccak256(script.buildWithdrawCall(address(resolver), onlyA).data));
  }

  function test_batch_fallbackAtVerifierDoesNotBlockResolver() public {
    Types.Deployment memory deployment = _deployment();
    deployment.verifiers[0].addr = address(new SilentFallback());

    (BaseScript.Call[] memory calls, uint256 problems) =
      script.buildSweepBatch(deployment, _rolesWithAggregators(VERIFIER_AGG, RESOLVER_AGG), _bothTokens(), true, _all());
    assertEq(problems, 1);
    assertEq(calls.length, 1);
    assertEq(calls[0].to, address(resolver));
  }

  function test_batch_fallbackAtResolverDoesNotBlockVerifier() public {
    Types.Deployment memory deployment = _deployment();
    deployment.resolver = address(new ShortFallback());

    (BaseScript.Call[] memory calls, uint256 problems) =
      script.buildSweepBatch(deployment, _rolesWithAggregators(VERIFIER_AGG, RESOLVER_AGG), _bothTokens(), true, _all());
    assertEq(problems, 1);
    assertEq(calls.length, 1);
    assertEq(calls[0].to, address(verifier));
  }

  /// @dev A resolver-only deployment (no verifier recorded) still sweeps the resolver.
  function test_batch_noVerifierRecordedStillSweepsResolver() public view {
    Types.Deployment memory deployment = _deployment();
    deployment.verifiers = new Types.VerifierDeployment[](0);

    (BaseScript.Call[] memory calls, uint256 problems) =
      script.buildSweepBatch(deployment, _rolesWithAggregators(VERIFIER_AGG, RESOLVER_AGG), _bothTokens(), true, _all());
    assertEq(problems, 0);
    assertEq(calls.length, 1);
    assertEq(calls[0].to, address(resolver));
  }

  // ---------------------------------------------------------------------------
  //  SWEEP_TARGET / SWEEP_TOKENS
  // ---------------------------------------------------------------------------

  /// @dev Every contract and every configured token: the zero Scope.
  function _all() internal pure returns (SweepFees.Scope memory scope) {
    return scope;
  }

  function test_scope_resolverOnly() public view {
    SweepFees.Scope memory scope = script.parseScope("resolver", new address[](0));
    // a phantom verifier is not even looked at
    Types.Deployment memory deployment = _deployment();
    deployment.verifiers[0].addr = address(0xDEAD0001);

    (BaseScript.Call[] memory calls, uint256 problems) =
      script.buildSweepBatch(deployment, _rolesWithAggregators(VERIFIER_AGG, RESOLVER_AGG), _bothTokens(), true, scope);
    assertEq(problems, 0);
    assertEq(calls.length, 1);
    assertEq(calls[0].to, address(resolver));
  }

  function test_scope_oneVerifier() public view {
    SweepFees.Scope memory scope = script.parseScope("0x00010001", new address[](0));
    // only the calls are under test here
    // forge-lint: disable-start(unused-return)
    (BaseScript.Call[] memory calls,) = script.buildSweepBatch(
      _deployment(), _rolesWithAggregators(VERIFIER_AGG, RESOLVER_AGG), _bothTokens(), true, scope
    );
    // forge-lint: disable-end(unused-return)
    assertEq(calls.length, 1);
    assertEq(calls[0].to, address(verifier));
  }

  /// @dev The build-time-invisible case: a token that reverts on transfer is left out.
  function test_scope_tokens() public view {
    address[] memory onlyB = new address[](1);
    onlyB[0] = address(tokenB);
    SweepFees.Scope memory scope = script.parseScope("", onlyB);

    // only the calls are under test here
    // forge-lint: disable-start(unused-return)
    (BaseScript.Call[] memory calls,) = script.buildSweepBatch(
      _deployment(), _rolesWithAggregators(VERIFIER_AGG, RESOLVER_AGG), _bothTokens(), true, scope
    );
    // forge-lint: disable-end(unused-return)
    assertEq(calls.length, 1, "only the verifier holds tokenB");
    assertEq(keccak256(calls[0].data), keccak256(script.buildWithdrawCall(address(verifier), onlyB).data));
  }

  function test_scope_rejectsUnconfiguredToken() public {
    address[] memory typo = new address[](1);
    typo[0] = address(0x7E57);
    SweepFees.Scope memory scope = script.parseScope("", typo);
    vm.expectRevert(
      bytes(
        string.concat(
          "SweepFees: SWEEP_TOKENS entry ", vm.toString(address(0x7E57)), " is not in config/chains feeTokens"
        )
      )
    );
    // forge-lint: disable-next-line(unused-return)
    script.buildSweepBatch(_deployment(), _rolesWithAggregators(VERIFIER_AGG, RESOLVER_AGG), _bothTokens(), true, scope);
  }

  function test_scope_rejectsUnrecordedVerifier() public {
    SweepFees.Scope memory scope = script.parseScope("0x00010009", new address[](0));
    vm.expectRevert(bytes("SweepFees: SWEEP_TARGET 0x00010009 is not a recorded verifier"));
    // forge-lint: disable-next-line(unused-return)
    script.buildSweepBatch(_deployment(), _rolesWithAggregators(VERIFIER_AGG, RESOLVER_AGG), _bothTokens(), true, scope);
  }

  function test_scope_rejectsMalformedTarget() public {
    vm.expectRevert(
      bytes("SweepFees: SWEEP_TARGET must be `resolver` or a 4-byte versionTag like 0x00010001, got verifiers")
    );
    // forge-lint: disable-next-line(unused-return)
    script.parseScope("verifiers", new address[](0));
  }

  function test_run_targetedRunWritesItsOwnBatch() public {
    string memory outputAlias = "test/sweep-targeted";
    string memory full = _plantStaleBatch(outputAlias, "sweep-fees");

    new SweepFeesHarness()
      .runSafeScoped(
        outputAlias,
        _deployment(),
        _rolesWithAggregators(VERIFIER_AGG, RESOLVER_AGG),
        _bothTokens(),
        true,
        script.parseScope("resolver", new address[](0))
      );

    string memory targeted = string.concat("out/safe/", outputAlias, "/sweep-fees-resolver.json");
    assertTrue(vm.exists(targeted), "targeted batch written under its own name");
    assertTrue(vm.exists(full), "the full-sweep batch is not touched");
    vm.removeFile(targeted);
    vm.removeFile(full);
  }

  /// @dev A deployed contract whose getter reverts is the wrong contract at the
  ///      recorded address, not an unset aggregator.
  function test_readAggregators_revertsOnWrongContract() public {
    vm.expectRevert(
      bytes("SweepFees: verifier getDynamicConfig() did not answer - not a CommitteeVerifier at this address?")
    );
    // the expected revert is the assertion; the return never materialises
    // forge-lint: disable-next-line(unused-return)
    script.readAggregators(address(tokenA), address(resolver));
  }

  // ---------------------------------------------------------------------------
  //  Executing the sweep
  // ---------------------------------------------------------------------------

  function test_executingSweep_movesBalancesToEachContractsOwnAggregator() public {
    BaseScript.Call[] memory calls =
      script.buildSweepBatch(_deployment(), _rolesWithAggregators(VERIFIER_AGG, RESOLVER_AGG), _bothTokens(), true);

    for (uint256 i = 0; i < calls.length; ++i) {
      (bool ok,) = calls[i].to.call(calls[i].data); // permissionless, any sender
      assertTrue(ok, "sweep call reverted");
    }

    // Verifier balances went to the VERIFIER's aggregator...
    assertEq(tokenA.balanceOf(VERIFIER_AGG), VERIFIER_BAL_A, "tokenA -> verifier aggregator");
    assertEq(tokenB.balanceOf(VERIFIER_AGG), VERIFIER_BAL_B, "tokenB -> verifier aggregator");
    assertEq(tokenA.balanceOf(address(verifier)), 0, "verifier drained of tokenA");
    assertEq(tokenB.balanceOf(address(verifier)), 0, "verifier drained of tokenB");

    // ...and resolver balances to the RESOLVER's, which is a different address.
    assertEq(tokenA.balanceOf(RESOLVER_AGG), RESOLVER_BAL_A, "tokenA -> resolver aggregator");
    assertEq(tokenA.balanceOf(address(resolver)), 0, "resolver drained of tokenA");

    // The two destinations must not be conflated.
    assertEq(tokenB.balanceOf(RESOLVER_AGG), 0, "resolver had no tokenB to sweep");
    assertTrue(VERIFIER_AGG != RESOLVER_AGG, "fixture must use distinct aggregators");
  }

  /// @dev FeeTokenHandler skips zero balances inside an otherwise successful sweep, so a
  ///      token the contract never accrued is harmless in the list (the
  ///      SKIP_ZERO_BALANCES=false path stages exactly such lists).
  function test_sweepTolerates_tokenWithZeroBalance() public {
    BaseScript.Call memory call = script.buildWithdrawCall(address(resolver), _bothTokens());

    (bool ok,) = call.to.call(call.data);
    assertTrue(ok, "zero-balance token must not revert the sweep");
    assertEq(tokenA.balanceOf(RESOLVER_AGG), RESOLVER_BAL_A);
    assertEq(tokenB.balanceOf(RESOLVER_AGG), 0);
  }

  // ---------------------------------------------------------------------------
  //  run: a run that stages nothing still clears the previous run's batch
  // ---------------------------------------------------------------------------

  function test_run_noFeeTokens_removesStaleBatch() public {
    string memory outputAlias = "test/sweep-no-fee-tokens";
    string memory path = _plantStaleBatch(outputAlias, "sweep-fees");

    new SweepFeesHarness()
      .runSafe(outputAlias, _deployment(), _rolesWithAggregators(VERIFIER_AGG, RESOLVER_AGG), new address[](0), true);

    assertFalse(vm.exists(path), "stale batch removed rather than left importable");
  }

  function test_run_nothingSweepable_removesStaleBatch() public {
    string memory outputAlias = "test/sweep-nothing-sweepable";
    string memory path = _plantStaleBatch(outputAlias, "sweep-fees");
    // A real fee token that neither contract holds: both are skipped, nothing is staged.
    address[] memory feeTokens = new address[](1);
    feeTokens[0] = address(new MockERC20("Unheld Fee Token", "NONE"));

    new SweepFeesHarness()
      .runSafe(outputAlias, _deployment(), _rolesWithAggregators(VERIFIER_AGG, RESOLVER_AGG), feeTokens, true);

    assertFalse(vm.exists(path), "stale batch removed rather than left importable");
  }
}
