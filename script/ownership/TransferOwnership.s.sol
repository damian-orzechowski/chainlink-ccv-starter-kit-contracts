// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {BaseScript} from "../../src/lib/BaseScript.sol";
import {ConfigLib} from "../../src/lib/ConfigLib.sol";
import {Types} from "../../src/lib/Types.sol";
import {Ownable2Step} from "@chainlink/contracts/src/v0.8/shared/access/Ownable2Step.sol";
import {IOwnable} from "@chainlink/contracts/src/v0.8/shared/interfaces/IOwnable.sol";
import {console2} from "forge-std/console2.sol";

/// @title TransferOwnership
/// @notice Proposes an ownership transfer. Two-step ownable: the CURRENT owner proposes
///         here; the new owner accepts separately (AcceptOwnership).
/// @dev Generic over target ("verifier:<versionTag>" | "resolver" | "factory"); the tag
///      form selects a verifier when several are recorded. New owner is read
///      from config/operator/chains/<alias>.json.
/// @dev HANDOVER ORDER: grant-new-before-revoke-old; only revoke the old holder
///      AFTER on-chain acceptance is confirmed (DriftCheck goes clean on the new owner).
///      The accept leg is prepared and executed by the incoming holder, not here.
/// @dev Preflight reads chain state, so --rpc-url is required even in SAFE mode. In SAFE
///      mode the batch is refused unless SAFE_ADDRESS is the current on-chain owner; EOA
///      runs get the same guarantee from forge's pre-broadcast simulation reverting.
/// @dev A no-op when the configured owner already owns the target: transferOwnership to
///      the current owner reverts CannotTransferToSelf, so nothing is staged and any
///      earlier batch for the target is removed.
///
/// Usage:
///   OUTPUT_MODE=SAFE forge script script/ownership/TransferOwnership.s.sol \
///     --sig "run(string,string)" sepolia verifier:0x00010001
contract TransferOwnership is BaseScript {
  function callFor(
    address to,
    address proposedOwner
  ) public pure returns (Call memory call) {
    call = Call({to: to, value: 0, data: abi.encodeCall(IOwnable.transferOwnership, (proposedOwner))});
  }

  function run(
    string calldata chainAlias,
    string calldata target
  ) external {
    _initOutput(chainAlias);
    _run(ConfigLib.readDeployment(chainAlias), ConfigLib.readOperator(chainAlias), target);
  }

  /// @dev run() past output selection, with its config reads as parameters so a test can
  ///      drive it without the env or `config/`. Every path ends in the one `_flush`.
  function _run(
    Types.Deployment memory deployment,
    Types.OperatorConfig memory operator,
    string memory rawTarget
  ) internal {
    // One spelling per contract, for the logs and above all the batch file name.
    string memory target = ConfigLib.canonicalTarget(rawTarget);
    address to = ConfigLib.targetAddress(deployment, target);
    address proposedOwner = ConfigLib.targetOwner(operator, target);
    require(proposedOwner != address(0), string.concat("TransferOwnership: ", target, " owner role unset"));
    _assertReachable(to, target);

    console2.log("[TransferOwnership]", target);
    console2.log("  target:", to);
    if (Ownable2Step(to).owner() == proposedOwner) {
      // Checked before the executor preflight: there is nothing for any executor to do.
      console2.log("  SKIP: the configured owner already owns it - nothing to propose");
    } else {
      // SAFE-only: EOA runs execute now, so forge's pre-broadcast simulation already
      // reverts on a non-owner sender.
      if (outputMode == OutputMode.SAFE) requireExecutorIsCurrentOwner(to, outputSafeAddress);
      console2.log("  owner PROPOSED to:", proposedOwner);
      console2.log("  (must acceptOwnership() to take effect)");
      _stage(callFor(to, proposedOwner));
    }
    // Reached with nothing staged too, so a stale batch from an earlier run is removed.
    _flush(string.concat("transfer-owner-", target));
  }
}
