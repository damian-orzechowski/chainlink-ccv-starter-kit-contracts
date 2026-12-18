// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {BaseScript} from "../../src/lib/BaseScript.sol";
import {BatchPrecondition} from "../../src/safe/BatchPrecondition.sol";
import {CommitteeVerifierSetup} from "./CommitteeVerifierSetup.t.sol";
import {CommitteeVerifier} from "@chainlink/contracts-ccip/contracts/ccvs/CommitteeVerifier.sol";
import {VersionedVerifierResolver} from "@chainlink/contracts-ccip/contracts/ccvs/VersionedVerifierResolver.sol";
import {BaseVerifier} from "@chainlink/contracts-ccip/contracts/ccvs/components/BaseVerifier.sol";
import {IRouter} from "@chainlink/contracts-ccip/contracts/interfaces/IRouter.sol";

/// @dev Stages calls in SAFE mode and returns the batch exactly as it would be written.
contract StaleBatchHarness is BaseScript {
  function init(
    address precondition
  ) external {
    _initOutput(OutputMode.SAFE, "test/stale-batch", address(0x5AFE));
    _useBatchPrecondition(precondition);
  }

  function stage(
    address to,
    bytes calldata data
  ) external {
    _stage(to, data);
  }

  function batch() external view returns (Call[] memory) {
    return _withPreconditions();
  }

  function flush(
    string calldata name
  ) external {
    _flush(name);
  }
}

/// @dev As PauseLane: its batches are not pinned.
contract UnpinnedBatchHarness is StaleBatchHarness {
  function _pinsRemoteChainConfig() internal pure override returns (bool) {
    return false;
  }
}

/// @notice L-28: a Safe batch exported before a pause or an allowlist change must not be
///         able to undo it. Each test builds a batch, changes the chain, then executes the
///         batch's calls in order as the Safe would (MultiSend reverts them all when one
///         reverts, so the first revert is the outcome).
contract StaleSafeBatchTest is CommitteeVerifierSetup {
  uint64 internal constant DEST = 2222;
  uint64 internal constant OTHER_DEST = 3333;
  address internal constant ROUTER = address(0x2007);
  address internal constant SENDER = address(0x5E11);

  BatchPrecondition internal precondition;
  StaleBatchHarness internal harness;

  function setUp() public override {
    super.setUp();
    // Deployed like DeployBatchPrecondition does: CREATE2 through the factory.
    precondition =
      BatchPrecondition(factory.createAndCall(type(BatchPrecondition).creationCode, RESOLVER_SALT, new bytes[](0)));
    harness = new StaleBatchHarness();
    harness.init(address(precondition));
    _applyRemote(DEST, ROUTER, false);
    _applyRemote(OTHER_DEST, ROUTER, false);
  }

  function _remoteArgs(
    uint64 dest,
    address router,
    bool allowlistEnabled
  ) internal pure returns (BaseVerifier.RemoteChainConfigArgs[] memory args) {
    args = new BaseVerifier.RemoteChainConfigArgs[](1);
    args[0] = BaseVerifier.RemoteChainConfigArgs({
      router: IRouter(router),
      remoteChainSelector: dest,
      allowlistEnabled: allowlistEnabled,
      feeUSDCents: 25,
      gasForVerification: 200_000,
      payloadSizeBytes: 96
    });
  }

  function _remoteCall(
    uint64 dest,
    address router,
    bool allowlistEnabled
  ) internal pure returns (bytes memory) {
    return
      abi.encodeCall(CommitteeVerifier.applyRemoteChainConfigUpdates, (_remoteArgs(dest, router, allowlistEnabled)));
  }

  function _applyRemote(
    uint64 dest,
    address router,
    bool allowlistEnabled
  ) internal {
    verifier.applyRemoteChainConfigUpdates(_remoteArgs(dest, router, allowlistEnabled));
  }

  function _allowlistCall(
    uint64 dest,
    bool enabled,
    address added
  ) internal pure returns (bytes memory) {
    BaseVerifier.AllowlistConfigArgs[] memory args = new BaseVerifier.AllowlistConfigArgs[](1);
    args[0].destChainSelector = dest;
    args[0].allowlistEnabled = enabled;
    args[0].addedAllowlistedSenders = new address[](added == address(0) ? 0 : 1);
    if (added != address(0)) args[0].addedAllowlistedSenders[0] = added;
    return abi.encodeCall(CommitteeVerifier.applyAllowlistUpdates, (args));
  }

  /// @dev Executes `calls` in order as the Safe (this test owns the verifier and resolver).
  ///      Returns the index of the first call that reverted, or calls.length.
  function _execute(
    BaseScript.Call[] memory calls
  ) internal returns (uint256 failedAt, bytes memory reason) {
    for (uint256 i = 0; i < calls.length; ++i) {
      (bool ok, bytes memory ret) = calls[i].to.call(calls[i].data);
      if (!ok) return (i, ret);
    }
    return (calls.length, "");
  }

  function _router(
    uint64 dest
  ) internal view returns (address) {
    // only the router is under test; the allowlist return is ignored
    // forge-lint: disable-next-line(unused-return)
    (BaseVerifier.RemoteChainConfigArgs memory current,) = verifier.getRemoteChainConfig(dest);
    return address(current.router);
  }

  // ---------------------------------------------------------------------------

  function test_batch_putsOnePreconditionInFrontOfARemoteConfigRewrite() public {
    harness.stage(address(verifier), _remoteCall(DEST, ROUTER, false));
    BaseScript.Call[] memory calls = harness.batch();
    assertEq(calls.length, 2, "precondition + the staged call");
    assertEq(calls[0].to, address(precondition), "precondition first");
    assertEq(calls[1].to, address(verifier), "then the staged call");
  }

  function test_freshBatch_executes() public {
    harness.stage(address(verifier), _remoteCall(DEST, address(0x2008), false));
    (uint256 failedAt,) = _execute(harness.batch());
    assertEq(failedAt, 2, "every call ran");
    assertEq(_router(DEST), address(0x2008), "applied");
  }

  /// @dev The finding's scenario: a remote-config batch prepared before a pause would put
  ///      the router back.
  function test_staleBatch_cannotUndoAPause() public {
    harness.stage(address(verifier), _remoteCall(DEST, ROUTER, false));
    BaseScript.Call[] memory stale = harness.batch();

    _applyRemote(DEST, address(0), false); // pause-lane executes first

    (uint256 failedAt, bytes memory reason) = _execute(stale);
    assertEq(failedAt, 0, "the precondition reverts before the rewrite");
    // the first 4 bytes of the revert data are the error selector
    // forge-lint: disable-next-line(unsafe-typecast)
    assertEq(bytes4(reason), BatchPrecondition.StateChanged.selector, "StateChanged");
    assertEq(_router(DEST), address(0), "still paused");
  }

  /// @dev A batch that would turn the allowlist off, prepared before a sender restriction.
  function test_staleBatch_cannotUndoAnAllowlistRestriction() public {
    harness.stage(address(verifier), _allowlistCall(DEST, false, address(0)));
    BaseScript.Call[] memory stale = harness.batch();

    verifier.applyAllowlistUpdates(_allowlistArgs(DEST, true, SENDER)); // restriction approved first

    (uint256 failedAt,) = _execute(stale);
    assertEq(failedAt, 0, "the precondition reverts before the rewrite");
    (BaseVerifier.RemoteChainConfigArgs memory current, address[] memory senders) = verifier.getRemoteChainConfig(DEST);
    assertTrue(current.allowlistEnabled, "allowlist still on");
    assertEq(senders.length, 1, "sender restriction kept");
  }

  function _allowlistArgs(
    uint64 dest,
    bool enabled,
    address added
  ) internal pure returns (BaseVerifier.AllowlistConfigArgs[] memory args) {
    args = new BaseVerifier.AllowlistConfigArgs[](1);
    args[0].destChainSelector = dest;
    args[0].allowlistEnabled = enabled;
    args[0].addedAllowlistedSenders = new address[](1);
    args[0].addedAllowlistedSenders[0] = added;
  }

  function test_staleBatch_aChangeToAnotherDestinationDoesNotBlockIt() public {
    harness.stage(address(verifier), _remoteCall(DEST, address(0x2008), false));
    BaseScript.Call[] memory calls = harness.batch();

    _applyRemote(OTHER_DEST, address(0), false); // unrelated destination paused

    (uint256 failedAt,) = _execute(calls);
    assertEq(failedAt, calls.length, "only the destinations the batch rewrites are pinned");
  }

  function test_batch_oneCheckPerVerifierAndDestination() public {
    harness.stage(address(verifier), _remoteCall(DEST, ROUTER, false));
    harness.stage(address(verifier), _allowlistCall(DEST, false, address(0)));
    harness.stage(address(verifier), _remoteCall(OTHER_DEST, ROUTER, false));
    BaseScript.Call[] memory calls = harness.batch();
    assertEq(calls.length, 2 + 3, "DEST pinned once, OTHER_DEST once, then the three calls");
    assertEq(calls[0].to, address(precondition));
    assertEq(calls[1].to, address(precondition));
    assertEq(calls[2].to, address(verifier));
  }

  function test_batch_otherCallsAreNotGuarded() public {
    VersionedVerifierResolver.InboundImplementationArgs[] memory args =
      new VersionedVerifierResolver.InboundImplementationArgs[](1);
    args[0] = VersionedVerifierResolver.InboundImplementationArgs({version: VERSION_TAG, verifier: address(verifier)});
    harness.stage(address(resolver), abi.encodeCall(resolver.applyInboundImplementationUpdates, (args)));

    StaleBatchHarness noPrecondition = new StaleBatchHarness();
    noPrecondition.init(address(0));
    noPrecondition.stage(address(resolver), abi.encodeCall(resolver.applyInboundImplementationUpdates, (args)));

    assertEq(harness.batch().length, 1, "no precondition added");
    assertEq(noPrecondition.batch().length, 1, "and none needed");
  }

  function test_batch_refusesWithoutABatchPrecondition() public {
    StaleBatchHarness noPrecondition = new StaleBatchHarness();
    noPrecondition.init(address(0));
    noPrecondition.stage(address(verifier), _remoteCall(DEST, ROUTER, false));
    vm.expectRevert(
      bytes(
        "BaseScript: this batch rewrites a verifier's remote chain config, and no BatchPrecondition is deployed"
        " to stop a stale copy of it from undoing a later pause - run make deploy-batch-precondition first"
      )
    );
    // the expected revert is the assertion; the return never materialises
    // forge-lint: disable-next-line(unused-return)
    noPrecondition.batch();
  }

  function test_batch_aPauseNeedsNoBatchPrecondition() public {
    UnpinnedBatchHarness pause = new UnpinnedBatchHarness();
    pause.init(address(0));
    pause.stage(address(verifier), _remoteCall(DEST, address(0), false));
    BaseScript.Call[] memory calls = pause.batch();
    assertEq(calls.length, 1, "the staged call alone");
    assertEq(calls[0].to, address(verifier));
  }

  function test_batch_aPauseIsNotPinnedEvenWithABatchPrecondition() public {
    UnpinnedBatchHarness pause = new UnpinnedBatchHarness();
    pause.init(address(precondition));
    pause.stage(address(verifier), _remoteCall(DEST, address(0), false));
    BaseScript.Call[] memory calls = pause.batch();
    assertEq(calls.length, 1, "the staged call alone");
    assertEq(calls[0].to, address(verifier));
  }

  /// @dev An allowlist edit that lands between building and executing a pause must not
  ///      block the pause.
  function test_pauseBatch_executesAfterAnUnrelatedChange() public {
    _applyRemote(DEST, ROUTER, false);
    UnpinnedBatchHarness pause = new UnpinnedBatchHarness();
    pause.init(address(precondition));
    pause.stage(address(verifier), _remoteCall(DEST, address(0), false));
    BaseScript.Call[] memory calls = pause.batch();

    verifier.applyAllowlistUpdates(_allowlistArgs(DEST, true, SENDER)); // lands first

    (uint256 failedAt,) = _execute(calls);
    assertEq(failedAt, calls.length, "every call ran");
    assertEq(_router(DEST), address(0), "paused");
  }

  function test_flush_writesThePreconditionFirst() public {
    harness.stage(address(verifier), _remoteCall(DEST, ROUTER, false));
    harness.flush("guarded");
    string memory json = vm.readFile("out/safe/test/stale-batch/guarded.json");
    assertEq(vm.parseJsonAddress(json, ".transactions[0].to"), address(precondition), "precondition first");
    assertEq(vm.parseJsonAddress(json, ".transactions[1].to"), address(verifier), "then the rewrite");
  }
}
