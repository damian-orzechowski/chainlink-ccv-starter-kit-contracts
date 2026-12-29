// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPriceAdapter} from "../../src/price-adapters/IPriceAdapter.sol";
import {IERC20Metadata} from "@openzeppelin/contracts@5.3.0/token/ERC20/extensions/IERC20Metadata.sol";
import {Vm} from "forge-std/Vm.sol";

/// @notice Deterministic linear price adapter for unit tests.
/// @dev    value = amount * usdCentsPerToken / 1e18, so `usdCentsPerToken` is the
///         USD-cent value of ONE whole (1e18) token. Set `shouldRevert` to
///         exercise adapter-failure handling.
/// @dev    BpsFeeCommitteeVerifier registers an adapter only when the token's
///         `decimals()` equals `tokenDecimals()` (18 here). Tests often price a bare
///         `makeAddr` token, so the constructor mocks `decimals() == 18` on a token with
///         no code. A token with code must report 18 decimals itself.
contract MockPriceAdapter is IPriceAdapter {
  Vm private constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

  address internal immutable TOKEN;
  uint256 public usdCentsPerToken;
  bool public shouldRevert;

  error MockAdapterReverted();

  // a test stub; zero is as valid a token fixture as any
  // forge-lint: disable-next-item(missing-zero-check)
  constructor(
    address token_,
    uint256 usdCentsPerToken_
  ) {
    TOKEN = token_;
    usdCentsPerToken = usdCentsPerToken_;
    if (token_.code.length == 0) {
      vm.mockCall(token_, abi.encodeCall(IERC20Metadata.decimals, ()), abi.encode(uint8(18)));
    }
  }

  function setUsdCentsPerToken(
    uint256 v
  ) external {
    usdCentsPerToken = v;
  }

  function setShouldRevert(
    bool v
  ) external {
    shouldRevert = v;
  }

  function token() external view returns (address) {
    return TOKEN;
  }

  function tokenDecimals() external pure returns (uint8) {
    return 18;
  }

  function getValueInUSDCents(
    uint256 amount
  ) external view returns (uint256) {
    if (shouldRevert) revert MockAdapterReverted();
    return (amount * usdCentsPerToken) / 1e18;
  }
}
