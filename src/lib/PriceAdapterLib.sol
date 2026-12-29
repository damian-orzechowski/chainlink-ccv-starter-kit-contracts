// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {WstETHUSDL2PriceAdapter} from "../price-adapters/WstETHUSDL2PriceAdapter.sol";
import {WstETHUSDPriceAdapter} from "../price-adapters/WstETHUSDPriceAdapter.sol";
import {ConfigLib} from "./ConfigLib.sol";
import {Types} from "./Types.sol";
import {AggregatorV3Interface} from "@chainlink/contracts/src/v0.8/shared/interfaces/AggregatorV3Interface.sol";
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
  ///         nor WstETHUSDL2PriceAdapter (told apart by RATE_FEED, which only L2 has).
  function describe(
    address adapter
  ) internal view returns (bool known, Types.PriceAdapterConfig memory c) {
    // A typed call to a codeless address fails in ABI decoding, which try/catch cannot catch.
    if (adapter.code.length == 0) return (known, c);
    try WstETHUSDL2PriceAdapter(adapter).RATE_FEED() returns (AggregatorV3Interface rateFeed) {
      WstETHUSDL2PriceAdapter l2 = WstETHUSDL2PriceAdapter(adapter);
      c.contractName = ConfigLib.L2_PRICE_ADAPTER;
      c.token = l2.TOKEN();
      c.rateFeed = address(rateFeed);
      c.rateMaxStaleness = l2.RATE_MAX_STALENESS();
      c.usdFeed = address(l2.USD_FEED());
      c.usdMaxStaleness = l2.USD_MAX_STALENESS();
      c.sequencerUptimeFeed = address(l2.SEQUENCER_UPTIME_FEED());
      c.gracePeriod = l2.GRACE_PERIOD();
      known = true;
      return (known, c);
    } catch {}
    try WstETHUSDPriceAdapter(adapter).MAX_STALENESS() returns (uint256 maxStaleness) {
      WstETHUSDPriceAdapter l1 = WstETHUSDPriceAdapter(adapter);
      c.contractName = ConfigLib.L1_PRICE_ADAPTER;
      c.token = l1.TOKEN();
      c.usdFeed = address(l1.USD_FEED());
      c.usdMaxStaleness = maxStaleness;
      known = true;
    } catch {}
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
