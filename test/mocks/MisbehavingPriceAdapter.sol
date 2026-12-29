// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @notice Price adapter for tests that answers `getValueInUSDCents` in one
///         chosen way: a fixed value, a short return, an endless loop, or a
///         long return whose first word is the value.
contract MisbehavingPriceAdapter {
  enum Mode {
    Value,
    ShortReturn,
    BurnGas,
    LongReturn
  }

  address internal immutable TOKEN;
  Mode public mode;
  uint256 public value;
  uint256 public returnLength;

  // a test stub; zero is as valid a token fixture as any
  // forge-lint: disable-next-item(missing-zero-check)
  constructor(
    address token_
  ) {
    TOKEN = token_;
  }

  function setValue(
    uint256 v
  ) external {
    mode = Mode.Value;
    value = v;
  }

  function setShortReturn(
    uint256 length
  ) external {
    mode = Mode.ShortReturn;
    returnLength = length;
  }

  function setBurnGas() external {
    mode = Mode.BurnGas;
  }

  function setLongReturn(
    uint256 v,
    uint256 length
  ) external {
    mode = Mode.LongReturn;
    value = v;
    returnLength = length;
  }

  function token() external view returns (address) {
    return TOKEN;
  }

  function tokenDecimals() external pure returns (uint8) {
    return 18;
  }

  function getValueInUSDCents(
    uint256
  ) external view returns (uint256 valueUSDCents) {
    Mode m = mode;
    if (m == Mode.Value) return value;
    if (m == Mode.BurnGas) {
      while (true) {
        ++valueUSDCents;
      }
    }
    uint256 v = value;
    uint256 length = returnLength;
    assembly ("memory-safe") {
      let ptr := mload(0x40)
      mstore(ptr, v)
      return(ptr, length)
    }
  }
}
