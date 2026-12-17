// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {WstETHUSDL2PriceAdapter} from "../price-adapters/WstETHUSDL2PriceAdapter.sol";
import {WstETHUSDPriceAdapter} from "../price-adapters/WstETHUSDPriceAdapter.sol";
import {ConfigLib} from "./ConfigLib.sol";
import {Types} from "./Types.sol";
import {Vm} from "forge-std/Vm.sol";

/// @title PriceAdapterLib
/// @notice Price adapters are ownerless and immutable: their constructor arguments are
///         their whole configuration. That makes three copies of the same values that
///         must agree - declared (`config/operator/chains/<alias>.json`), recorded
///         (`config/deployments/<alias>.json`) and on-chain (the adapter's immutables) -
///         and nothing on-chain can bring a stale copy back into line.
/// @dev Shared by ValidateConfig (declared vs recorded), DriftCheck (recorded vs
///      on-chain) and SnapshotOperator (on-chain back into the declared schema).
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

  /// @notice Declared vs recorded, for every token either side names. Returns "" when
  ///         they agree, else one message naming each disagreement and the fix.
  /// @dev A declared token with no record is fine (not deployed yet). A recorded token
  ///      that is no longer declared, or declared with other values, means the operator
  ///      file stopped describing what is deployed: until a replacement adapter is
  ///      deployed (`ALLOW_ADAPTER_REPLACE=true`), the edit has no effect on chain.
  function declaredVsRecordedError(
    Types.PriceAdapterConfig[] memory declared,
    Types.Deployment memory deployment
  ) internal pure returns (string memory err) {
    string memory recordPath = ConfigLib.deploymentPath(deployment.aliasName);
    for (uint256 i = 0; i < deployment.priceAdapters.length; ++i) {
      Types.PriceAdapterDeployment memory recorded = deployment.priceAdapters[i];
      string memory subject = string.concat("priceAdapters entry for token ", vm.toString(recorded.args.token));
      (bool found, Types.PriceAdapterConfig memory entry) = _declaredFor(declared, recorded.args.token);
      if (!found) {
        err = _append(
          err,
          string.concat(
            subject,
            " is missing, but ",
            recordPath,
            " records adapter ",
            vm.toString(recorded.addr),
            " for it - to retire the adapter run make remove-price-adapter CHAIN=",
            deployment.aliasName,
            " TOKEN=",
            vm.toString(recorded.args.token),
            "; otherwise restore the entry (make snapshot rebuilds it from chain)"
          )
        );
        continue;
      }
      string[] memory fields = diff(entry, recorded.args);
      if (fields.length == 0) continue;
      err = _append(
        err,
        string.concat(
          subject,
          " differs from adapter ",
          vm.toString(recorded.addr),
          " recorded in ",
          recordPath,
          " (declared != recorded): ",
          _join(fields),
          " - adapters are immutable: restore the recorded values, or deploy a replacement with make deploy-price-adapter CHAIN=",
          deployment.aliasName,
          " TOKEN=",
          vm.toString(recorded.args.token),
          " ALLOW_ADAPTER_REPLACE=true"
        )
      );
    }
  }

  function _declaredFor(
    Types.PriceAdapterConfig[] memory declared,
    address token
  ) private pure returns (bool found, Types.PriceAdapterConfig memory entry) {
    for (uint256 i = 0; i < declared.length; ++i) {
      found = declared[i].token == token;
      if (found) return (found, declared[i]);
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

  function _join(
    string[] memory parts
  ) private pure returns (string memory out) {
    for (uint256 i = 0; i < parts.length; ++i) {
      out = string.concat(out, i == 0 ? "" : ", ", parts[i]);
    }
  }

  function _append(
    string memory err,
    string memory next
  ) private pure returns (string memory) {
    return bytes(err).length == 0 ? next : string.concat(err, "; ", next);
  }
}
