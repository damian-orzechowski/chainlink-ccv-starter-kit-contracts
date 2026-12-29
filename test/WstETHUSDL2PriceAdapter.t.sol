// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";

import {PriceFeedLib} from "../src/price-adapters/PriceFeedLib.sol";
import {WstETHUSDL2PriceAdapter} from "../src/price-adapters/WstETHUSDL2PriceAdapter.sol";

import {MockAggregatorV3} from "./mocks/MockAggregatorV3.sol";
import {MockWstETH} from "./mocks/MockWstETH.sol";

/// @notice Unit tests for the L2 wstETH -> USD-cents adapter (two-feed composition).
contract WstETHUSDL2PriceAdapterTest is Test {
  MockWstETH internal wstETH; // 18-decimal token
  MockAggregatorV3 internal rateFeed; // wstETH/ETH, 18 decimals
  MockAggregatorV3 internal usdFeed; // ETH/USD, 8 decimals
  MockAggregatorV3 internal sequencer; // L2 sequencer uptime feed (answer 0=up)
  WstETHUSDL2PriceAdapter internal adapter;

  int256 internal constant RATE = 1.2e18; // 1.2 ETH per wstETH, 18 decimals
  int256 internal constant PRICE = 4000e8; // $4000 / ETH, 8 decimals
  uint256 internal constant RATE_MAX = 1 days;
  uint256 internal constant USD_MAX = 1 hours;
  uint256 internal constant GRACE = 1 hours;

  function setUp() public {
    vm.warp(1_000_000);
    wstETH = new MockWstETH();
    rateFeed = new MockAggregatorV3(18, RATE, block.timestamp);
    usdFeed = new MockAggregatorV3(8, PRICE, block.timestamp);
    sequencer = new MockAggregatorV3(0, 0, block.timestamp - (GRACE + 1));
    adapter = _deploy(RATE_MAX, USD_MAX, address(sequencer), GRACE);
  }

  /// @dev Deploy helper
  function _deploy(
    uint256 rateMax,
    uint256 usdMax,
    address seq,
    uint256 grace
  ) internal returns (WstETHUSDL2PriceAdapter) {
    return
      new WstETHUSDL2PriceAdapter(address(wstETH), address(rateFeed), address(usdFeed), rateMax, usdMax, seq, grace);
  }

  function test_metadata() public view {
    assertEq(adapter.token(), address(wstETH), "token()");
    assertEq(adapter.tokenDecimals(), 18, "tokenDecimals()");
  }

  function test_ctor_reverts_onWrongTokenDecimals() public {
    wstETH.setDecimals(6);
    vm.expectRevert(
      abi.encodeWithSelector(WstETHUSDL2PriceAdapter.UnexpectedTokenDecimals.selector, uint8(18), uint8(6))
    );
    _deploy(RATE_MAX, USD_MAX, address(sequencer), GRACE);
  }

  function test_ctor_reverts_onRateFeedDecimalsAboveMax() public {
    rateFeed = new MockAggregatorV3(19, RATE, block.timestamp);
    vm.expectRevert(
      abi.encodeWithSelector(
        PriceFeedLib.InvalidFeedDecimals.selector, address(rateFeed), uint8(19), PriceFeedLib.FEED_DECIMALS_MAX
      )
    );
    _deploy(RATE_MAX, USD_MAX, address(sequencer), GRACE);
  }

  function test_ctor_reverts_onUsdFeedDecimalsAboveMax() public {
    usdFeed = new MockAggregatorV3(19, PRICE, block.timestamp);
    vm.expectRevert(
      abi.encodeWithSelector(
        PriceFeedLib.InvalidFeedDecimals.selector, address(usdFeed), uint8(19), PriceFeedLib.FEED_DECIMALS_MAX
      )
    );
    _deploy(RATE_MAX, USD_MAX, address(sequencer), GRACE);
  }

  function test_value_oneToken() public view {
    // 1 wstETH -> 1.2 ETH -> 1.2 * $4000 = 480_000 cents.
    assertEq(adapter.getValueInUSDCents(1e18), 480_000);
  }

  function test_value_isLinear() public view {
    assertEq(adapter.getValueInUSDCents(2e18), 960_000);
    assertEq(adapter.getValueInUSDCents(0), 0);
  }

  function test_value_handlesMaxDecimalFeeds() public {
    // both feeds at FEED_DECIMALS_MAX: 1 wstETH -> 1.2 ETH -> 1.2 * $4000 = 480_000 cents.
    usdFeed = new MockAggregatorV3(18, 4000e18, block.timestamp);
    WstETHUSDL2PriceAdapter a = _deploy(RATE_MAX, USD_MAX, address(sequencer), GRACE);
    assertEq(a.getValueInUSDCents(1e18), 480_000);
  }

  function test_value_largeAmountsDoNotOverflow() public view {
    // amount * rate * usdPrice * 100 is above 2^256 for both amounts.
    assertEq(adapter.getValueInUSDCents(1e46), 480_000 * 1e28);
    uint256 max = type(uint256).max;
    // 48 cents per 1e14 wei: floor(max * 48 / 1e14), quotient first so the product stays within 256 bits
    // forge-lint: disable-next-line(divide-before-multiply)
    uint256 expected = (max / 1e14) * 48 + ((max % 1e14) * 48) / 1e14;
    assertEq(adapter.getValueInUSDCents(max), expected);
  }

  function test_reverts_whenRateFeedStale() public {
    uint256 staleAt = block.timestamp - (RATE_MAX + 1);
    rateFeed.setUpdatedAt(staleAt);
    vm.expectRevert(abi.encodeWithSelector(PriceFeedLib.StalePrice.selector, address(rateFeed), staleAt, RATE_MAX));
    // the expected revert is the assertion; the call returns no value
    // forge-lint: disable-next-line(unused-return)
    adapter.getValueInUSDCents(1e18);
  }

  function test_reverts_whenUsdFeedStale() public {
    // rate feed stays fresh; only the USD feed is stale.
    uint256 staleAt = block.timestamp - (USD_MAX + 1);
    usdFeed.setUpdatedAt(staleAt);
    vm.expectRevert(abi.encodeWithSelector(PriceFeedLib.StalePrice.selector, address(usdFeed), staleAt, USD_MAX));
    // the expected revert is the assertion; the call returns no value
    // forge-lint: disable-next-line(unused-return)
    adapter.getValueInUSDCents(1e18);
  }

  function test_pricesNormally_whenFeedsUpdatedAheadOfBlockTime() public {
    // L2 block time can lag a relayed or DON-observed updatedAt; one within MAX_FUTURE_SKEW counts as fresh.
    rateFeed.setUpdatedAt(block.timestamp + 1);
    usdFeed.setUpdatedAt(block.timestamp + 1);
    assertEq(adapter.getValueInUSDCents(1e18), 480_000);
  }

  function test_pricesNormally_whenFeedsUpdatedAtFutureSkewLimit() public {
    rateFeed.setUpdatedAt(block.timestamp + PriceFeedLib.MAX_FUTURE_SKEW);
    usdFeed.setUpdatedAt(block.timestamp + PriceFeedLib.MAX_FUTURE_SKEW);
    assertEq(adapter.getValueInUSDCents(1e18), 480_000);
  }

  function test_reverts_whenRateFeedUpdatedPastFutureSkewLimit() public {
    uint256 aheadAt = block.timestamp + PriceFeedLib.MAX_FUTURE_SKEW + 1;
    rateFeed.setUpdatedAt(aheadAt);
    vm.expectRevert(abi.encodeWithSelector(PriceFeedLib.StalePrice.selector, address(rateFeed), aheadAt, RATE_MAX));
    // the expected revert is the assertion; the call returns no value
    // forge-lint: disable-next-line(unused-return)
    adapter.getValueInUSDCents(1e18);
  }

  function test_reverts_whenUsdFeedUpdatedPastFutureSkewLimit() public {
    // rate feed stays fresh; only the USD feed is past the limit.
    uint256 aheadAt = block.timestamp + PriceFeedLib.MAX_FUTURE_SKEW + 1;
    usdFeed.setUpdatedAt(aheadAt);
    vm.expectRevert(abi.encodeWithSelector(PriceFeedLib.StalePrice.selector, address(usdFeed), aheadAt, USD_MAX));
    // the expected revert is the assertion; the call returns no value
    // forge-lint: disable-next-line(unused-return)
    adapter.getValueInUSDCents(1e18);
  }

  function test_reverts_whenRateNonPositive() public {
    rateFeed.setAnswer(0);
    vm.expectRevert(abi.encodeWithSelector(PriceFeedLib.NonPositivePrice.selector, address(rateFeed), int256(0)));
    // the expected revert is the assertion; the call returns no value
    // forge-lint: disable-next-line(unused-return)
    adapter.getValueInUSDCents(1e18);
  }

  function test_ctor_reverts_onZeroAddress() public {
    vm.expectRevert(WstETHUSDL2PriceAdapter.ZeroAddress.selector);
    new WstETHUSDL2PriceAdapter(
      address(0), address(rateFeed), address(usdFeed), RATE_MAX, USD_MAX, address(sequencer), GRACE
    );
  }

  function test_ctor_reverts_onZeroSequencerFeedWithGracePeriod() public {
    // [Medium] audit finding #10 required the sequencer uptime feed. It is now optional,
    // but only explicitly: a zero feed with a grace period is a forgotten address, not
    // an opt-out, and still reverts.
    vm.expectRevert(abi.encodeWithSelector(WstETHUSDL2PriceAdapter.GracePeriodWithoutSequencerFeed.selector, GRACE));
    _deploy(RATE_MAX, USD_MAX, address(0), GRACE);
  }

  function test_ctor_reverts_onZeroSequencerFeedWithMinGracePeriod() public {
    uint256 grace = PriceFeedLib.GRACE_PERIOD_MIN;
    vm.expectRevert(abi.encodeWithSelector(WstETHUSDL2PriceAdapter.GracePeriodWithoutSequencerFeed.selector, grace));
    _deploy(RATE_MAX, USD_MAX, address(0), grace);
  }

  // ---------------------------------------------------------------------------
  // without a sequencer uptime feed (explicit opt-out: feed 0, grace 0)
  // ---------------------------------------------------------------------------

  function test_noSequencer_ctor_acceptsZeroFeedAndZeroGrace() public {
    WstETHUSDL2PriceAdapter noSeq = _deploy(RATE_MAX, USD_MAX, address(0), 0);
    assertEq(address(noSeq.SEQUENCER_UPTIME_FEED()), address(0), "no feed");
    assertEq(noSeq.GRACE_PERIOD(), 0, "no grace period");
  }

  function test_noSequencer_pricesLikeTheSequencerAdapter() public {
    WstETHUSDL2PriceAdapter noSeq = _deploy(RATE_MAX, USD_MAX, address(0), 0);
    assertEq(noSeq.getValueInUSDCents(1e18), 480_000);
    assertEq(noSeq.getValueInUSDCents(2e18), adapter.getValueInUSDCents(2e18), "same math");
  }

  function test_noSequencer_stillEnforcesFeedStaleness() public {
    WstETHUSDL2PriceAdapter noSeq = _deploy(RATE_MAX, USD_MAX, address(0), 0);
    uint256 staleAt = block.timestamp - (USD_MAX + 1);
    usdFeed.setUpdatedAt(staleAt);
    vm.expectRevert(abi.encodeWithSelector(PriceFeedLib.StalePrice.selector, address(usdFeed), staleAt, USD_MAX));
    // the expected revert is the assertion; the call returns no value
    // forge-lint: disable-next-line(unused-return)
    noSeq.getValueInUSDCents(1e18);
  }

  function test_noSequencer_stillValidatesStaleness() public {
    vm.expectRevert(
      abi.encodeWithSelector(
        PriceFeedLib.InvalidMaxStaleness.selector, uint256(0), PriceFeedLib.STALENESS_MIN, PriceFeedLib.STALENESS_MAX
      )
    );
    _deploy(0, USD_MAX, address(0), 0);
  }

  /// @dev The sequencer feed is never read: a down sequencer elsewhere cannot block it.
  function test_noSequencer_ignoresAnySequencerState() public {
    WstETHUSDL2PriceAdapter noSeq = _deploy(RATE_MAX, USD_MAX, address(0), 0);
    sequencer.setAnswer(1); // the (unrelated) feed reports down
    assertEq(noSeq.getValueInUSDCents(1e18), 480_000);
  }

  function test_ctor_reverts_onZeroRateStaleness() public {
    // rate staleness is validated first, so a zero rate reverts even with a valid usd.
    vm.expectRevert(
      abi.encodeWithSelector(
        PriceFeedLib.InvalidMaxStaleness.selector, uint256(0), PriceFeedLib.STALENESS_MIN, PriceFeedLib.STALENESS_MAX
      )
    );
    _deploy(0, USD_MAX, address(sequencer), GRACE);
  }

  function test_ctor_reverts_onHugeUsdStaleness() public {
    // rate valid, usd out of band -> reverts for the usd value.
    uint256 tooBig = PriceFeedLib.STALENESS_MAX + 1;
    vm.expectRevert(
      abi.encodeWithSelector(
        PriceFeedLib.InvalidMaxStaleness.selector, tooBig, PriceFeedLib.STALENESS_MIN, PriceFeedLib.STALENESS_MAX
      )
    );
    _deploy(RATE_MAX, tooBig, address(sequencer), GRACE);
  }

  function test_ctor_acceptsBoundaryStaleness() public {
    // Inclusive bounds on both feeds are accepted.
    _deploy(PriceFeedLib.STALENESS_MIN, PriceFeedLib.STALENESS_MAX, address(sequencer), GRACE);
  }

  function test_ctor_reverts_onZeroGracePeriod() public {
    vm.expectRevert(
      abi.encodeWithSelector(
        PriceFeedLib.InvalidGracePeriod.selector,
        uint256(0),
        PriceFeedLib.GRACE_PERIOD_MIN,
        PriceFeedLib.GRACE_PERIOD_MAX
      )
    );
    _deploy(RATE_MAX, USD_MAX, address(sequencer), 0);
  }

  function test_ctor_reverts_onHugeGracePeriod() public {
    uint256 tooBig = PriceFeedLib.GRACE_PERIOD_MAX + 1;
    vm.expectRevert(
      abi.encodeWithSelector(
        PriceFeedLib.InvalidGracePeriod.selector, tooBig, PriceFeedLib.GRACE_PERIOD_MIN, PriceFeedLib.GRACE_PERIOD_MAX
      )
    );
    _deploy(RATE_MAX, USD_MAX, address(sequencer), tooBig);
  }

  function test_ctor_acceptsBoundaryGracePeriod() public {
    _deploy(RATE_MAX, USD_MAX, address(sequencer), PriceFeedLib.GRACE_PERIOD_MIN);
    _deploy(RATE_MAX, USD_MAX, address(sequencer), PriceFeedLib.GRACE_PERIOD_MAX);
  }

  function test_ctor_reverts_onSequencerFeedWithDecimals() public {
    // a price feed in the sequencer slot: 8 decimals, answer is a price.
    vm.expectRevert(
      abi.encodeWithSelector(PriceFeedLib.InvalidSequencerUptimeFeed.selector, address(usdFeed), uint8(8), PRICE)
    );
    _deploy(RATE_MAX, USD_MAX, address(usdFeed), GRACE);
  }

  function test_ctor_reverts_onSequencerFeedAnswerNotZeroOrOne() public {
    MockAggregatorV3 notStatus = new MockAggregatorV3(0, 2, block.timestamp);
    vm.expectRevert(
      abi.encodeWithSelector(PriceFeedLib.InvalidSequencerUptimeFeed.selector, address(notStatus), uint8(0), int256(2))
    );
    _deploy(RATE_MAX, USD_MAX, address(notStatus), GRACE);
  }

  function test_ctor_reverts_onSequencerFeedWithoutCode() public {
    vm.expectRevert();
    _deploy(RATE_MAX, USD_MAX, makeAddr("notAFeed"), GRACE);
  }

  function test_ctor_acceptsSequencerFeedReportingDown() public {
    sequencer.setAnswer(1); // 1 == down
    WstETHUSDL2PriceAdapter a = _deploy(RATE_MAX, USD_MAX, address(sequencer), GRACE);
    assertEq(address(a.SEQUENCER_UPTIME_FEED()), address(sequencer));
  }

  function test_reverts_whenSequencerDown() public {
    sequencer.setAnswer(1); // 1 == down
    vm.expectRevert(PriceFeedLib.SequencerDown.selector);
    // the expected revert is the assertion; the call returns no value
    // forge-lint: disable-next-line(unused-return)
    adapter.getValueInUSDCents(1e18);
  }

  function test_reverts_whenSequencerRoundInvalid() public {
    // startedAt == 0 is an uninitialized/invalid round -> treated as down.
    sequencer.setUpdatedAt(0);
    vm.expectRevert(PriceFeedLib.SequencerDown.selector);
    // the expected revert is the assertion; the call returns no value
    // forge-lint: disable-next-line(unused-return)
    adapter.getValueInUSDCents(1e18);
  }

  function test_reverts_whenGracePeriodNotOver() public {
    // Sequencer just came up this block: timeSinceUp == 0 <= GRACE.
    sequencer.setUpdatedAt(block.timestamp);
    vm.expectRevert(abi.encodeWithSelector(PriceFeedLib.SequencerGracePeriodNotOver.selector, uint256(0), GRACE));
    // the expected revert is the assertion; the call returns no value
    // forge-lint: disable-next-line(unused-return)
    adapter.getValueInUSDCents(1e18);
  }

  function test_reverts_whenSequencerStartedAheadOfBlockTime() public {
    // L2 block time can lag the L1 startedAt relayed on recovery: timeSinceUp == 0 <= GRACE.
    sequencer.setUpdatedAt(block.timestamp + 1);
    vm.expectRevert(abi.encodeWithSelector(PriceFeedLib.SequencerGracePeriodNotOver.selector, uint256(0), GRACE));
    // the expected revert is the assertion; the call returns no value
    // forge-lint: disable-next-line(unused-return)
    adapter.getValueInUSDCents(1e18);
  }

  function test_reverts_atExactGraceBoundary() public {
    // timeSinceUp == GRACE is still within grace (the check is <=).
    sequencer.setUpdatedAt(block.timestamp - GRACE);
    vm.expectRevert(abi.encodeWithSelector(PriceFeedLib.SequencerGracePeriodNotOver.selector, GRACE, GRACE));
    // the expected revert is the assertion; the call returns no value
    // forge-lint: disable-next-line(unused-return)
    adapter.getValueInUSDCents(1e18);
  }

  function test_pricesNormally_justPastGraceBoundary() public {
    // One second past the grace period, pricing proceeds as normal.
    sequencer.setUpdatedAt(block.timestamp - (GRACE + 1));
    assertEq(adapter.getValueInUSDCents(1e18), 480_000);
  }
}
