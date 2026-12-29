// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {BaseScript} from "../../src/lib/BaseScript.sol";
import {ConfigLib} from "../../src/lib/ConfigLib.sol";
import {Types} from "../../src/lib/Types.sol";
import {CommitteeVerifier} from "@chainlink/contracts-ccip/contracts/ccvs/CommitteeVerifier.sol";
import {VersionedVerifierResolver} from "@chainlink/contracts-ccip/contracts/ccvs/VersionedVerifierResolver.sol";
import {BaseVerifier} from "@chainlink/contracts-ccip/contracts/ccvs/components/BaseVerifier.sol";
import {IRouter} from "@chainlink/contracts-ccip/contracts/interfaces/IRouter.sol";
import {Ownable2Step} from "@chainlink/contracts/src/v0.8/shared/access/Ownable2Step.sol";
import {console2} from "forge-std/console2.sol";

/// @title PauseLane
/// @notice Pauses ONE lane's outbound traffic: zeroes `router` for the lane's destination
///         on the verifier the source resolver routes that destination to and, when it
///         differs, on the lane's versionTag verifier, keeping every other field as it is
///         on-chain. Skips a verifier whose router for the destination is already zero,
///         and records the pause in the lane file either way so `apply-remote-config` does
///         not undo it. Requires --rpc-url in BOTH output modes.
///
/// @dev Mid-rotation the two verifiers can have different owners, and calls needing
///      different executors must never share one batch: the whole batch would revert and
///      leave the active route open. So:
///        - same owner (or only one live): both pauses in one batch, `pause-lane-<lane>`.
///        - different owners: the default run pauses only the ROUTED (active) verifier, so
///          its pause depends on no other signer, and names the command for the rest.
///          `PAUSE_TARGET=declared`, run as the declared verifier's owner, pauses the
///          declared verifier alone, in its own batch `pause-lane-<lane>-declared`.
///      ApplyOutboundImplementationUpdates refuses to route a paused lane to a verifier
///      whose router is still live, so the cutover cannot reopen the lane meanwhile.
///
/// @dev Resume: delete `remoteChainConfig.router` from the lane file (or set the real
///      router) and run ApplyRemoteChainConfigUpdates.
///
/// Usage (the RPC is the lane's SOURCE chain):
///   OUTPUT_MODE=SAFE forge script script/configure/PauseLane.s.sol \
///     --sig "run(string)" sepolia-to-base_sepolia --rpc-url $SEPOLIA_RPC_URL
///   (EOA path: OUTPUT_MODE=EOA + --broadcast --aws; PAUSE_TARGET=declared for the
///   declared verifier when its owner differs)
contract PauseLane is BaseScript {
  /// @notice Single source of truth for the pause calldata.
  function callFor(
    address verifier,
    BaseVerifier.RemoteChainConfigArgs memory current
  ) public pure returns (Call memory call) {
    BaseVerifier.RemoteChainConfigArgs[] memory args = new BaseVerifier.RemoteChainConfigArgs[](1);
    args[0] = argsFor(current);
    call = Call({to: verifier, value: 0, data: abi.encodeCall(CommitteeVerifier.applyRemoteChainConfigUpdates, (args))});
  }

  /// @notice The on-chain config with only the router zeroed.
  /// @dev The contract has no partial update: every field is rewritten, so the values come
  ///      from the chain, not the lane file. A pause must not smuggle in config changes.
  function argsFor(
    BaseVerifier.RemoteChainConfigArgs memory current
  ) public pure returns (BaseVerifier.RemoteChainConfigArgs memory args) {
    require(current.remoteChainSelector != 0, "PauseLane: destination is not configured on this verifier");
    require(current.gasForVerification != 0, "PauseLane: destination is not configured on this verifier");
    args = current;
    args.router = IRouter(address(0));
  }

  /// @notice True when outbound to `destChainSelector` already reverts: router zero, or
  ///         never configured.
  function isPaused(
    address verifier,
    uint64 destChainSelector
  ) public view returns (bool) {
    return address(_currentConfig(verifier, destChainSelector).router) == address(0);
  }

  /// @notice Which verifier a run pauses when the two have different owners.
  enum Target {
    ROUTED, // default: the routed verifier, plus the declared one when it has the same owner
    DECLARED // only the declared verifier, in its own batch
  }
  
  /// @dev A pause batch is not pinned (see BaseScript, stale batches). Pinned, any change to
  ///      the lane between building and executing it, such as an allowlist edit, would make
  ///      the pause revert mid-incident, and it would wait on a BatchPrecondition deploy. A
  ///      late copy fails safe: it zeroes the router again, and the other fields it restores
  ///      do nothing while the router is zero and are rewritten from the lane config on resume.
  function _pinsRemoteChainConfig() internal pure override returns (bool) {
    return false;
  }

  function run(
    string calldata laneName
  ) external {
    Types.LaneConfig memory lane = ConfigLib.readLane(laneName);
    string memory chainAlias = lane.source.aliasName;
    _initOutput(chainAlias);
    _run(
      laneName,
      ConfigLib.lanePath(laneName),
      lane,
      ConfigLib.readDeployment(chainAlias),
      parseTarget(vm.envOr("PAUSE_TARGET", string("")))
    );
  }

  /// @notice PAUSE_TARGET: unset, empty or `routed` is ROUTED; `declared` is DECLARED.
  function parseTarget(
    string memory raw
  ) public pure returns (Target) {
    if (bytes(raw).length == 0 || _stringsEqual(raw, "routed")) return Target.ROUTED;
    if (_stringsEqual(raw, "declared")) return Target.DECLARED;
    revert(string.concat("PauseLane: PAUSE_TARGET must be routed or declared, got \"", raw, "\""));
  }

  /// @dev run() past output selection, with its config reads as parameters so a test can
  ///      drive it without the env or `config/`. Every path ends in one `_flush`.
  function _run(
    string memory laneName,
    string memory lanePath,
    Types.LaneConfig memory lane,
    Types.Deployment memory deployment,
    Target target
  ) internal {
    string memory chainAlias = lane.source.aliasName;
    address declared = ConfigLib.verifierByTag(deployment, lane.versionTag);
    _assertReachable(deployment.resolver, "resolver");
    // The second parameter is unused extraArgs on the interface.
    address routed =
      VersionedVerifierResolver(deployment.resolver).getOutboundImplementation(lane.dest.chainSelector, "");

    console2.log("[PauseLane] lane:", laneName);
    console2.log("  source chain:", chainAlias);
    console2.log("  dest selector:", lane.dest.chainSelector);
    console2.log("  declared verifier (lane versionTag):", declared);
    console2.log("  on-chain verifier (resolver route):", routed);

    bool declaredSeparate = declared != routed;
    if (target == Target.DECLARED) {
      require(
        declaredSeparate,
        "PauseLane: PAUSE_TARGET=declared, but the resolver already routes to the declared verifier - run without it"
      );
      _pauseIfLive(declared, lane.dest.chainSelector, "declared verifier");
      _flush(string.concat("pause-lane-", laneName, "-declared"));
    } else {
      // Decided before staging anything: in EOA mode a staged pause is already applied.
      // Split only when both need a call and their owners differ.
      bool split = declaredSeparate && _isLive(routed, lane.dest.chainSelector)
        && _isLive(declared, lane.dest.chainSelector) && !_sameOwner(routed, declared);
      if (routed == address(0)) {
        console2.log("[PauseLane] the resolver has no outbound route for this destination");
      } else {
        _pauseIfLive(routed, lane.dest.chainSelector, "on-chain verifier");
      }
      if (split) {
        _logDeclaredNext(laneName, declared);
      } else if (declaredSeparate) {
        _pauseIfLive(declared, lane.dest.chainSelector, "declared verifier");
      }
      // Reached with nothing staged too, so a stale batch from an earlier run is removed.
      _flush(string.concat("pause-lane-", laneName));
    }

    recordPause(lanePath, lane.remote.router);
  }

  /// @notice Writes `remoteChainConfig.router = 0x0` into the lane file unless it already
  ///         says so. `currentRouter` is the value the file resolves to today.
  function recordPause(
    string memory path,
    address currentRouter
  ) public {
    if (currentRouter == address(0) && vm.keyExistsJson(vm.readFile(path), ".remoteChainConfig.router")) {
      console2.log("[PauseLane] lane file already records the pause:", path);
      return;
    }
    vm.writeJson(vm.toString(address(0)), path, ".remoteChainConfig.router");
    console2.log("[PauseLane] lane file updated, router = 0x0:", path);
    console2.log("  commit it: the next apply-remote-config run reads it");
  }

  /// @dev Stages the pause on `verifier` unless its router for `destChainSelector` is
  ///      already zero. In SAFE mode the batch's Safe must own `verifier`.
  function _pauseIfLive(
    address verifier,
    uint64 destChainSelector,
    string memory label
  ) private {
    _assertReachable(verifier, label);
    BaseVerifier.RemoteChainConfigArgs memory current = _currentConfig(verifier, destChainSelector);
    console2.log(string.concat("[PauseLane] ", label, ":"), verifier);
    if (address(current.router) == address(0)) {
      if (current.gasForVerification == 0) {
        console2.log("  destination never configured on this verifier: outbound already rejects");
      } else {
        console2.log("  already paused on-chain: router is zero");
      }
    } else {
      if (outputMode == OutputMode.SAFE) requireExecutorIsCurrentOwner(verifier, outputSafeAddress);
      console2.log("  STAGED: router", address(current.router), "-> 0");
      _stage(callFor(verifier, current));
    }
  }

  /// @dev The declared verifier is live and has another owner than the routed one: it gets
  ///      its own run, so the routed verifier's pause never waits on a second signer.
  function _logDeclaredNext(
    string memory laneName,
    address declared
  ) private view {
    console2.log("[PauseLane] declared verifier:", declared);
    console2.log("  NOT STAGED: still live, and owned by", Ownable2Step(declared).owner());
    console2.log("  its owner differs from the on-chain verifier's, so it needs a separate batch");
    console2.log(
      string.concat(
        "  NEXT, as that owner and before apply-outbound-implementations: make pause-lane LANE=",
        laneName,
        " PAUSE_TARGET=declared"
      )
    );
  }

  /// @dev False for address(0) (no route) and for a verifier whose router is zero.
  function _isLive(
    address verifier,
    uint64 destChainSelector
  ) private view returns (bool) {
    if (verifier == address(0)) return false;
    _assertReachable(verifier, "verifier");
    return address(_currentConfig(verifier, destChainSelector).router) != address(0);
  }

  function _sameOwner(
    address a,
    address b
  ) private view returns (bool) {
    return Ownable2Step(a).owner() == Ownable2Step(b).owner();
  }

  function _currentConfig(
    address verifier,
    uint64 destChainSelector
  ) private view returns (BaseVerifier.RemoteChainConfigArgs memory current) {
    // the other return values are deliberately ignored
    // forge-lint: disable-next-line(unused-return)
    (current,) = CommitteeVerifier(verifier).getRemoteChainConfig(destChainSelector);
  }
}
