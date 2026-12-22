// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {console2} from "forge-std/console2.sol";

/// @title CheckLib
/// @notice What DriftCheck and LaneParityCheck share with their shell wrappers
///         (`script/governance/_check-result.sh`): the line that ends a finished run,
///         and a way to run one check so that a revert inside it is one finding.
library CheckLib {
  Vm private constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

  uint256 private constant MAX_REASON_BYTES = 256;
  /// @dev A check runs with gasleft() / GAS_DIVISOR.
  uint256 private constant GAS_DIVISOR = 8;
  /// @dev How much of a check's return or revert data is copied.
  uint256 private constant MAX_RETURN_BYTES = 4096;
  bytes1 private constant UNPRINTABLE = "?";

  /// @notice Logs `CHECK_COMPLETE mismatches=<n>`. A check script logs it last, on a
  ///         clean run and on one that found mismatches alike.
  function logComplete(
    uint256 mismatches
  ) internal pure {
    console2.log(string.concat("CHECK_COMPLETE mismatches=", vm.toString(mismatches)));
  }

  /// @notice Staticcalls `check` on `target` and returns the mismatch count it returns.
  ///         When the call reverts or returns anything but one word, logs
  ///         `DRIFT_DETECTED <name> could not finish: <reason>` and returns 1. The call
  ///         gets an eighth of the gas left, and at most 4096 bytes of what it returns are
  ///         copied.
  /// @param target A deployed contract holding the check, other than the running script.
  /// @param name   What the finding calls the check.
  /// @param check  The ABI-encoded call. It must return one uint256.
  function tryCheck(
    address target,
    string memory name,
    bytes memory check
  ) internal view returns (uint256) {
    (bool ok, uint256 returned, bytes memory ret) = _staticcall(target, check, gasleft() / GAS_DIVISOR);
    if (ok && returned == 32) return abi.decode(ret, (uint256));
    string memory reason = ok ? "it returned no mismatch count" : revertReason(ret);
    console2.log(string.concat("DRIFT_DETECTED ", name, " could not finish: ", reason));
    return 1;
  }

  /// @dev `returned` is the full size of the return or revert data; `ret` holds its first
  ///      MAX_RETURN_BYTES.
  function _staticcall(
    address target,
    bytes memory data,
    uint256 gasLimit
  ) private view returns (bool ok, uint256 returned, bytes memory ret) {
    ret = new bytes(MAX_RETURN_BYTES);
    // solhint-disable-next-line no-inline-assembly
    assembly ("memory-safe") {
      ok := staticcall(gasLimit, target, add(data, 0x20), mload(data), 0, 0)
      returned := returndatasize()
      let copied := returned
      if gt(copied, MAX_RETURN_BYTES) { copied := MAX_RETURN_BYTES }
      returndatacopy(add(ret, 0x20), 0, copied)
      mstore(ret, copied)
    }
  }

  /// @notice Revert data as one printable line: the text of an `Error(string)`, else the
  ///         data in hex. Bytes outside printable ASCII become `?`, and the result is
  ///         cut at 256 bytes.
  function revertReason(
    bytes memory ret
  ) internal pure returns (string memory) {
    if (ret.length == 0) return "reverted with no reason, or ran out of gas";
    if (ret.length < 68 || !_isErrorString(ret)) return _clip(bytes(vm.toString(ret)));

    // 4-byte selector, 32-byte offset, 32-byte length, then the text.
    uint256 length = 0;
    for (uint256 i = 36; i < 68; ++i) {
      length = (length << 8) | uint8(ret[i]);
    }
    if (length > ret.length - 68) return _clip(bytes(vm.toString(ret)));

    bytes memory text = new bytes(length);
    for (uint256 i = 0; i < length; ++i) {
      text[i] = ret[68 + i];
    }
    return _clip(text);
  }

  /// @dev True when `ret` starts with the selector of `Error(string)`, 0x08c379a0.
  function _isErrorString(
    bytes memory ret
  ) private pure returns (bool) {
    return ret[0] == 0x08 && ret[1] == 0xc3 && ret[2] == 0x79 && ret[3] == 0xa0;
  }

  function _clip(
    bytes memory text
  ) private pure returns (string memory) {
    uint256 length = text.length > MAX_REASON_BYTES ? MAX_REASON_BYTES : text.length;
    bytes memory out = new bytes(length);
    for (uint256 i = 0; i < length; ++i) {
      out[i] = text[i] < 0x20 || text[i] > 0x7e ? UNPRINTABLE : text[i];
    }
    return string(out);
  }
}
