// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {WstETHUSDL2PriceAdapter} from "../price-adapters/WstETHUSDL2PriceAdapter.sol";
import {WstETHUSDPriceAdapter} from "../price-adapters/WstETHUSDPriceAdapter.sol";
import {ConfigLib} from "./ConfigLib.sol";
import {Types} from "./Types.sol";
import {Vm} from "forge-std/Vm.sol";

/// @title PriceAdapterLib
/// @notice Price adapters are ownerless and immutable: their constructor arguments are
///         their whole configuration. Reads those arguments back from an adapter's
///         immutables and compares two sets of them field by field.
/// @dev Shared by DriftCheck (recorded in `config/deployments/<alias>.json` vs on-chain)
///      and SnapshotOperator (on-chain back into the operator schema).
library PriceAdapterLib {
  Vm private constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

  /// @notice Reads an adapter's constructor arguments back from its public immutables.
  /// @return known False when `adapter` has no code or is neither WstETHUSDPriceAdapter
  ///         nor WstETHUSDL2PriceAdapter (told apart by RATE_FEED, which only L2 has), or
  ///         when any getter of its kind reverts or does not return exactly one word.
  function describe(
    address adapter
  ) internal view returns (bool known, Types.PriceAdapterConfig memory c) {
    Types.PriceAdapterConfig memory none;
    // forge-lint: disable-next-line(boolean-cst)
    if (adapter.code.length == 0) return (false, none);
    bool ok;
    (ok, c.rateFeed) = _readAddress(adapter, WstETHUSDL2PriceAdapter(adapter).RATE_FEED.selector, true);
    if (ok) {
      c.contractName = ConfigLib.L2_PRICE_ADAPTER;
      (ok, c.token) = _readAddress(adapter, WstETHUSDL2PriceAdapter(adapter).TOKEN.selector, ok);
      (ok, c.rateMaxStaleness) = _readUint(adapter, WstETHUSDL2PriceAdapter(adapter).RATE_MAX_STALENESS.selector, ok);
      (ok, c.usdFeed) = _readAddress(adapter, WstETHUSDL2PriceAdapter(adapter).USD_FEED.selector, ok);
      (ok, c.usdMaxStaleness) = _readUint(adapter, WstETHUSDL2PriceAdapter(adapter).USD_MAX_STALENESS.selector, ok);
      (ok, c.sequencerUptimeFeed) =
        _readAddress(adapter, WstETHUSDL2PriceAdapter(adapter).SEQUENCER_UPTIME_FEED.selector, ok);
      (ok, c.gracePeriod) = _readUint(adapter, WstETHUSDL2PriceAdapter(adapter).GRACE_PERIOD.selector, ok);
      // forge-lint: disable-next-line(boolean-cst)
      if (!ok) return (false, none);
      // forge-lint: disable-next-line(boolean-cst)
      return (true, c);
    }
    c.rateFeed = address(0);
    (ok, c.usdMaxStaleness) = _readUint(adapter, WstETHUSDPriceAdapter(adapter).MAX_STALENESS.selector, true);
    // forge-lint: disable-next-line(boolean-cst)
    if (!ok) return (false, none);
    c.contractName = ConfigLib.L1_PRICE_ADAPTER;
    (ok, c.token) = _readAddress(adapter, WstETHUSDPriceAdapter(adapter).TOKEN.selector, ok);
    (ok, c.usdFeed) = _readAddress(adapter, WstETHUSDPriceAdapter(adapter).USD_FEED.selector, ok);
    // forge-lint: disable-next-line(boolean-cst)
    if (!ok) return (false, none);
    // forge-lint: disable-next-line(boolean-cst)
    return (true, c);
  }

  /// @dev One no-argument getter returning one word. Skipped, and false, once `ok` is false.
  function _readUint(
    address adapter,
    bytes4 selector,
    bool ok
  ) private view returns (bool, uint256) {
    // forge-lint: disable-next-line(boolean-cst)
    if (!ok) return (false, 0);
    (bool success, bytes memory ret) = adapter.staticcall(abi.encodeWithSelector(selector));
    // forge-lint: disable-next-line(boolean-cst)
    if (!success || ret.length != 32) return (false, 0);
    // forge-lint: disable-next-line(boolean-cst)
    return (true, abi.decode(ret, (uint256)));
  }

  /// @dev As `_readUint`, and false unless the word is a clean address.
  function _readAddress(
    address adapter,
    bytes4 selector,
    bool ok
  ) private view returns (bool, address) {
    (bool readOk, uint256 word) = _readUint(adapter, selector, ok);
    // forge-lint: disable-next-line(boolean-cst)
    if (!readOk || word >> 160 != 0) return (false, address(0));
    // casting to 'uint160' is safe because the upper 96 bits were checked to be zero
    // forge-lint: disable-next-line(unsafe-typecast, boolean-cst)
    return (true, address(uint160(word)));
  }

  /// @notice Every field where `actual` differs from `expected`, one
  ///         "<field> <expected> != <actual>" line each; empty when they agree.
  /// @dev Fields an adapter does not take are zero on both sides (the loaders and the
  ///      record write zeros there), so comparing all of them is exact for either kind.
  function diff(
    Types.PriceAdapterConfig memory expected,
    Types.PriceAdapterConfig memory actual
  ) internal pure returns (string[] memory lines) {
    lines = new string[](8);
    uint256 n = 0;
    if (keccak256(bytes(expected.contractName)) != keccak256(bytes(actual.contractName))) {
      lines[n++] = string.concat("contract ", expected.contractName, " != ", actual.contractName);
    }
    n = _address(lines, n, "token", expected.token, actual.token);
    n = _address(lines, n, "rateFeed", expected.rateFeed, actual.rateFeed);
    n = _uint(lines, n, "rateMaxStaleness", expected.rateMaxStaleness, actual.rateMaxStaleness);
    n = _address(lines, n, "usdFeed", expected.usdFeed, actual.usdFeed);
    n = _uint(lines, n, "usdMaxStaleness", expected.usdMaxStaleness, actual.usdMaxStaleness);
    n = _address(lines, n, "sequencerUptimeFeed", expected.sequencerUptimeFeed, actual.sequencerUptimeFeed);
    n = _uint(lines, n, "gracePeriod", expected.gracePeriod, actual.gracePeriod);
    assembly {
      mstore(lines, n)
    }
  }

  function _address(
    string[] memory lines,
    uint256 n,
    string memory field,
    address expected,
    address actual
  ) private pure returns (uint256) {
    if (expected == actual) return n;
    lines[n] = string.concat(field, " ", vm.toString(expected), " != ", vm.toString(actual));
    return n + 1;
  }

  function _uint(
    string[] memory lines,
    uint256 n,
    string memory field,
    uint256 expected,
    uint256 actual
  ) private pure returns (uint256) {
    if (expected == actual) return n;
    lines[n] = string.concat(field, " ", vm.toString(expected), " != ", vm.toString(actual));
    return n + 1;
  }
}
