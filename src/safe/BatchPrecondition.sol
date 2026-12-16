// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @title BatchPrecondition
/// @notice Lets a Safe batch refuse to run against state other than the state it was built
///         from. A batch puts a `requireUnchanged` call in front of the calls that rewrite
///         a setting; the Safe runs the batch through MultiSend, which reverts the whole
///         batch when any call reverts. A batch exported before a later change, such as a
///         lane pause, therefore cannot undo it: its precondition no longer holds.
/// @dev Ownerless, stateless and without constructor arguments, so it is deployed once per
///      chain through the CREATE2 factory at the same address everywhere, and needs no
///      administration. It only reads: the target is called with STATICCALL.
contract BatchPrecondition {
  /// @notice The read failed, so the state it pins cannot be compared.
  error ReadFailed(address target, bytes readCall);
  /// @notice The read returned other data than when the batch was built.
  error StateChanged(address target, bytes readCall, bytes32 expectedHash, bytes32 actualHash);

  /// @notice Reverts unless `target.staticcall(readCall)` succeeds and its return data
  ///         hashes to `expectedHash`.
  /// @param target       The contract whose state the batch depends on.
  /// @param readCall     ABI-encoded call to one of its view functions.
  /// @param expectedHash keccak256 of that call's return data when the batch was built.
  function requireUnchanged(
    address target,
    bytes calldata readCall,
    bytes32 expectedHash
  ) external view {
    (bool ok, bytes memory returned) = target.staticcall(readCall);
    if (!ok) revert ReadFailed(target, readCall);
    bytes32 actualHash = keccak256(returned);
    if (actualHash != expectedHash) revert StateChanged(target, readCall, expectedHash, actualHash);
  }
}
