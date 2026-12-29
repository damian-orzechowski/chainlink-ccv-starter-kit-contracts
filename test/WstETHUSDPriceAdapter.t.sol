// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";

import {PriceFeedLib} from "../src/price-adapters/PriceFeedLib.sol";
import {WstETHUSDPriceAdapter} from "../src/price-adapters/WstETHUSDPriceAdapter.sol";

import {MockAggregatorV3} from "./mocks/MockAggregatorV3.sol";
import {MockWstETH} from "./mocks/MockWstETH.sol";

/// @notice Unit tests for the mainnet wstETH -> USD-cents adapter.
contract WstETHUSDPriceAdapterTest is Test {
  MockWstETH internal wstETH;
  MockAggregatorV3 internal feed; // wstETH/USD, 8 decimals
  WstETHUSDPriceAdapter internal adapter;

  int256 internal constant PRICE = 4800e8; // $4800 / wstETH, 8 decimals
  uint256 internal constant MAX_STALENESS = 1 hours;
  uint256 internal constant START_TS = 1_000_000; // feed's updatedAt (set at setUp)

  function setUp() public {
    vm.warp(START_TS);
    wstETH = new MockWstETH();
    feed = new MockAggregatorV3(8, PRICE, block.timestamp);
    adapter = new WstETHUSDPriceAdapter(address(wstETH), address(feed), MAX_STALENESS);
  }

  function test_value_oneToken() public view {
    // 1 wstETH -> $4800 = 480_000 cents.
    assertEq(adapter.getValueInUSDCents(1e18), 480_000);
  }

  function test_value_isLinear() public view {
    assertEq(adapter.getValueInUSDCents(0.5e18), 240_000);
    assertEq(adapter.getValueInUSDCents(0), 0);
  }

  function test_value_handles18DecimalFeed() public {
    MockAggregatorV3 feed18 = new MockAggregatorV3(18, 4800e18, block.timestamp);
    WstETHUSDPriceAdapter a = new WstETHUSDPriceAdapter(address(wstETH), address(feed18), MAX_STALENESS);
    assertEq(a.getValueInUSDCents(1e18), 480_000);
  }

  function test_value_largeAmountsDoNotOverflow() public view {
    // amount * usdPrice * 100 is above 2^256 for both amounts.
    assertEq(adapter.getValueInUSDCents(1e64), 480_000 * 1e46);
    uint256 max = type(uint256).max;
    // 48 cents per 1e14 wei: floor(max * 48 / 1e14), quotient first so the product stays within 256 bits
    // forge-lint: disable-next-line(divide-before-multiply)
    uint256 expected = (max / 1e14) * 48 + ((max % 1e14) * 48) / 1e14;
    assertEq(adapter.getValueInUSDCents(max), expected);
  }

  function test_reverts_whenStale() public {
    vm.warp(block.timestamp + MAX_STALENESS + 1);
    vm.expectRevert(abi.encodeWithSelector(PriceFeedLib.StalePrice.selector, address(feed), START_TS, MAX_STALENESS));
    // the expected revert is the assertion; the call returns no value
    // forge-lint: disable-next-line(unused-return)
    adapter.getValueInUSDCents(1e18);
  }

  function test_reverts_whenUpdatedPastFutureSkewLimit() public {
    uint256 aheadAt = block.timestamp + PriceFeedLib.MAX_FUTURE_SKEW + 1;
    feed.setUpdatedAt(aheadAt);
    vm.expectRevert(abi.encodeWithSelector(PriceFeedLib.StalePrice.selector, address(feed), aheadAt, MAX_STALENESS));
    // the expected revert is the assertion; the call returns no value
    // forge-lint: disable-next-line(unused-return)
    adapter.getValueInUSDCents(1e18);
  }

  function test_reverts_whenNonPositivePrice() public {
    feed.setAnswer(0);
    vm.expectRevert(abi.encodeWithSelector(PriceFeedLib.NonPositivePrice.selector, address(feed), int256(0)));
    // the expected revert is the assertion; the call returns no value
    // forge-lint: disable-next-line(unused-return)
    adapter.getValueInUSDCents(1e18);
  }

  function test_ctor_reverts_onZeroAddress() public {
    vm.expectRevert(WstETHUSDPriceAdapter.ZeroAddress.selector);
    new WstETHUSDPriceAdapter(address(0), address(feed), MAX_STALENESS);
    vm.expectRevert(WstETHUSDPriceAdapter.ZeroAddress.selector);
    new WstETHUSDPriceAdapter(address(wstETH), address(0), MAX_STALENESS);
  }

  function test_metadata() public view {
    assertEq(adapter.token(), address(wstETH), "token()");
    assertEq(adapter.tokenDecimals(), 18, "tokenDecimals()");
  }

  function test_ctor_reverts_onWrongTokenDecimals() public {
    wstETH.setDecimals(6);
    vm.expectRevert(abi.encodeWithSelector(WstETHUSDPriceAdapter.UnexpectedTokenDecimals.selector, uint8(18), uint8(6)));
    new WstETHUSDPriceAdapter(address(wstETH), address(feed), MAX_STALENESS);
  }

  function test_ctor_reverts_onFeedDecimalsAboveMax() public {
    MockAggregatorV3 feed19 = new MockAggregatorV3(19, 4800e19, block.timestamp);
    vm.expectRevert(
      abi.encodeWithSelector(
        PriceFeedLib.InvalidFeedDecimals.selector, address(feed19), uint8(19), PriceFeedLib.FEED_DECIMALS_MAX
      )
    );
    new WstETHUSDPriceAdapter(address(wstETH), address(feed19), MAX_STALENESS);
  }

  function test_ctor_reverts_onZeroStaleness() public {
    vm.expectRevert(
      abi.encodeWithSelector(
        PriceFeedLib.InvalidMaxStaleness.selector, uint256(0), PriceFeedLib.STALENESS_MIN, PriceFeedLib.STALENESS_MAX
      )
    );
    new WstETHUSDPriceAdapter(address(wstETH), address(feed), 0);
  }

  function test_ctor_reverts_onHugeStaleness() public {
    uint256 tooBig = PriceFeedLib.STALENESS_MAX + 1;
    vm.expectRevert(
      abi.encodeWithSelector(
        PriceFeedLib.InvalidMaxStaleness.selector, tooBig, PriceFeedLib.STALENESS_MIN, PriceFeedLib.STALENESS_MAX
      )
    );
    new WstETHUSDPriceAdapter(address(wstETH), address(feed), tooBig);
  }

  function test_ctor_acceptsBoundaryStaleness() public {
    // Both inclusive bounds are accepted (no revert).
    new WstETHUSDPriceAdapter(address(wstETH), address(feed), PriceFeedLib.STALENESS_MIN);
    new WstETHUSDPriceAdapter(address(wstETH), address(feed), PriceFeedLib.STALENESS_MAX);
  }
}
