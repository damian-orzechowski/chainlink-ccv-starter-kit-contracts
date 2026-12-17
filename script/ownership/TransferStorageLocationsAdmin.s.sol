// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {BaseScript} from "../../src/lib/BaseScript.sol";
import {ConfigLib} from "../../src/lib/ConfigLib.sol";
import {Types} from "../../src/lib/Types.sol";
import {CommitteeVerifier} from "@chainlink/contracts-ccip/contracts/ccvs/CommitteeVerifier.sol";
import {console2} from "forge-std/console2.sol";

/// @title TransferStorageLocationsAdmin
/// @notice Proposes a transfer of the storageLocationsAdmin role.
/// @dev The storageLocationsAdmin is a distinct two-step admin role on the
///      CommitteeVerifier, separate from the contract owner. Current admin proposes;
///      new admin accepts (AcceptStorageLocationsAdmin).
/// @dev Target call: CommitteeVerifier.transferStorageLocationsAdmin(address).
/// @dev A no-op when the configured admin already holds the role: the transfer to the
///      current admin reverts CannotTransferToSelf, so nothing is staged and any earlier
///      batch for the verifier is removed.
contract TransferStorageLocationsAdmin is BaseScript {
  /// @notice Single source of truth for the transfer-storageLocationsAdmin calldata.
  function callFor(
    address verifier,
    address proposedAdmin
  ) public pure returns (Call memory call) {
    call = Call({
      to: verifier, value: 0, data: abi.encodeCall(CommitteeVerifier.transferStorageLocationsAdmin, (proposedAdmin))
    });
  }

  function run(
    string calldata chainAlias,
    bytes4 versionTag
  ) external {
    _initOutput(chainAlias);
    _run(ConfigLib.readDeployment(chainAlias), ConfigLib.readOperator(chainAlias), versionTag);
  }

  /// @dev run() past output selection, with its config reads as parameters so a test can
  ///      drive it without the env or `config/`. Every path ends in the one `_flush`.
  function _run(
    Types.Deployment memory deployment,
    Types.OperatorConfig memory operator,
    bytes4 versionTag
  ) internal {
    address verifier = ConfigLib.verifierByTag(deployment, versionTag);
    _assertReachable(verifier, "verifier");
    address proposedAdmin = ConfigLib.verifierConfigByTag(operator, versionTag).roles.storageLocationsAdmin;
    require(proposedAdmin != address(0), "storageLocationsAdmin role unset");

    console2.log("[TransferStorageLocationsAdmin] versionTag:", ConfigLib.tagToString(versionTag));
    console2.log("  verifier:", verifier);
    if (CommitteeVerifier(verifier).getStorageLocationsAdmin() == proposedAdmin) {
      // Checked before the executor preflight: there is nothing for any executor to do.
      console2.log("  SKIP: the configured storageLocationsAdmin already holds the role - nothing to propose");
    } else {
      // SAFE-only: EOA runs execute now, so forge's pre-broadcast simulation already
      // reverts on a non-admin sender. Only a deferred batch can hide the mismatch.
      if (outputMode == OutputMode.SAFE) requireExecutorIsCurrentAdmin(verifier, outputSafeAddress);
      console2.log("  storageLocationsAdmin PROPOSED to:", proposedAdmin);
      console2.log("  (must acceptStorageLocationsAdmin() to take effect)");
      _stage(callFor(verifier, proposedAdmin));
    }
    // Reached with nothing staged too, so a stale batch from an earlier run is removed.
    _flush(string.concat("transfer-storage-locations-admin-", ConfigLib.tagToString(versionTag)));
  }

  /// @notice Reverts unless expectedExecutor is the verifier's current storageLocationsAdmin.
  /// @dev Thin wrapper: only the role getter is CommitteeVerifier-specific, the
  ///      assertion itself is BaseScript's. Mirrors CancelStorageLocationsAdmin.
  function requireExecutorIsCurrentAdmin(
    address verifier,
    address expectedExecutor
  ) public view {
    _requireExecutorHoldsRole(
      verifier,
      expectedExecutor,
      CommitteeVerifier(verifier).getStorageLocationsAdmin(),
      "current storageLocationsAdmin"
    );
  }
}
