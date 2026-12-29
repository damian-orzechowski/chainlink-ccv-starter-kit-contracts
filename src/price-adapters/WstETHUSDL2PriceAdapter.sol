// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPriceAdapter} from "./IPriceAdapter.sol";
import {PriceFeedLib} from "./PriceFeedLib.sol";
import {AggregatorV3Interface} from "@chainlink/contracts/src/v0.8/shared/interfaces/AggregatorV3Interface.sol";
import {Math} from "@openzeppelin/contracts@5.3.0/utils/math/Math.sol";

interface IERC20Decimals {
  function decimals() external view returns (uint8);
}

/// @title WstETHUSDL2PriceAdapter
/// @notice Prices wstETH in USD cents on an L2, where the bridged wstETH does
///         not expose Lido's mainnet rate. Composes two Chainlink feeds:
///           value_USD = amount_wstETH * (RATE_FEED: ETH per wstETH)
///                                     * (USD_FEED: USD per ETH)
///         i.e. wstETH/USD = (wstETH/ETH) × (ETH/USD). When deployed with a
///         sequencer uptime feed, prices are refused while the L2 sequencer is
///         down or in its post-recovery grace period.
/// @dev    Each feed has its own heartbeat, so staleness is configured per feed.
///         Assumes wstETH has 18 decimals; ETH is 18 decimals. Rounds down.
/// @dev    Assumes 1 stETH = 1 ETH. On many L2s the "wstETH/ETH" rate feed reports Lido's
///         wstETH-to-stETH exchange rate, so the price composed here is wstETH/stETH ×
///         ETH/USD. If stETH depegs from ETH, this overstates wstETH by the depeg.
/// @dev    The sequencer check is optional, for chains with no Chainlink sequencer
///         uptime feed (e.g. chains that have no sequencer). Disabling it must be
///         explicit: `sequencerUptimeFeed == address(0)` AND `gracePeriod == 0`.
///         A zero feed with a non-zero grace period reverts, so a forgotten feed
///         address cannot silently switch the check off; a set feed still requires a
///         grace period within bounds.
contract WstETHUSDL2PriceAdapter is IPriceAdapter {
  using PriceFeedLib for AggregatorV3Interface;

  error ZeroAddress();
  /// @notice The bound token's decimals don't match the adapter's assumption.
  error UnexpectedTokenDecimals(uint8 expected, uint8 actual);
  /// @notice No sequencer uptime feed was given, but a grace period was: disabling
  ///         the sequencer check requires a zero grace period too.
  error GracePeriodWithoutSequencerFeed(uint256 gracePeriod);

  uint256 private constant WAD = 1e18; // wstETH & ETH decimals
  uint8 private constant TOKEN_DECIMALS = 18; // wstETH decimals (the WAD assumption)
  uint256 private constant CENTS_PER_USD = 100;

  address public immutable TOKEN; // the wstETH token this adapter prices

  AggregatorV3Interface public immutable RATE_FEED; // wstETH/ETH
  uint8 public immutable RATE_FEED_DECIMALS;
  uint256 public immutable RATE_MAX_STALENESS; // seconds

  AggregatorV3Interface public immutable USD_FEED; // ETH/USD
  uint8 public immutable USD_FEED_DECIMALS;
  uint256 public immutable USD_MAX_STALENESS; // seconds

  AggregatorV3Interface public immutable SEQUENCER_UPTIME_FEED; // Chainlink L2 sequencer uptime feed; 0 = no check
  uint256 public immutable GRACE_PERIOD; // seconds to wait after sequencer recovery; 0 when there is no feed

  /// @param wstETH            the wstETH token this adapter prices (must be 18-decimal).
  /// @param rateFeed          Chainlink wstETH/ETH feed (ETH per wstETH), at most 18 decimals.
  /// @param usdFeed           Chainlink ETH/USD feed, at most 18 decimals.
  /// @param rateMaxStaleness  max age (seconds) for the wstETH/ETH feed's round.
  /// @param usdMaxStaleness   max age (seconds) for the ETH/USD feed's round.
  /// @param sequencerUptimeFeed  Chainlink L2 Sequencer Uptime Feed for this L2 (0 decimals,
  ///                          answer 0 or 1), or address(0) to price without a sequencer check.
  /// @param gracePeriod       seconds to wait after sequencer recovery before trusting
  ///                          prices; must be 0 when `sequencerUptimeFeed` is address(0).
  constructor(
    address wstETH,
    address rateFeed,
    address usdFeed,
    uint256 rateMaxStaleness,
    uint256 usdMaxStaleness,
    address sequencerUptimeFeed,
    uint256 gracePeriod
  ) {
    if (wstETH == address(0) || rateFeed == address(0) || usdFeed == address(0)) revert ZeroAddress();

    PriceFeedLib.requireValidStaleness(rateMaxStaleness);
    PriceFeedLib.requireValidStaleness(usdMaxStaleness);
    // No feed: the check is off, and only an explicit zero grace period says so.
    if (sequencerUptimeFeed == address(0)) {
      if (gracePeriod != 0) revert GracePeriodWithoutSequencerFeed(gracePeriod);
    } else {
      PriceFeedLib.requireValidGracePeriod(gracePeriod);
      PriceFeedLib.requireValidSequencerFeed(AggregatorV3Interface(sequencerUptimeFeed));
    }
    TOKEN = wstETH;
    // The math assumes an 18-decimal token
    uint8 dec = IERC20Decimals(wstETH).decimals();
    if (dec != TOKEN_DECIMALS) revert UnexpectedTokenDecimals(TOKEN_DECIMALS, dec);
    RATE_FEED = AggregatorV3Interface(rateFeed);
    RATE_FEED_DECIMALS = AggregatorV3Interface(rateFeed).readDecimals();
    RATE_MAX_STALENESS = rateMaxStaleness;
    USD_FEED = AggregatorV3Interface(usdFeed);
    USD_FEED_DECIMALS = AggregatorV3Interface(usdFeed).readDecimals();
    USD_MAX_STALENESS = usdMaxStaleness;
    SEQUENCER_UPTIME_FEED = AggregatorV3Interface(sequencerUptimeFeed);
    GRACE_PERIOD = gracePeriod;
  }

  /// @inheritdoc IPriceAdapter
  function getValueInUSDCents(
    uint256 amount
  ) external view virtual returns (uint256) {
    // Reject reads while the L2 sequencer is down or in its post-recovery grace period
    // (skipped when deployed without a sequencer uptime feed)
    if (address(SEQUENCER_UPTIME_FEED) != address(0)) {
      PriceFeedLib.requireSequencerUp(SEQUENCER_UPTIME_FEED, GRACE_PERIOD);
    }
    // wstETH -> ETH: amount * rate / 10^rateDecimals; ETH -> USD cents: eth/1e18 * usdPrice/10^usdDec * 100.
    // One full-precision division at the end, so no intermediate rounding.
    uint256 rate = RATE_FEED.readFresh(RATE_MAX_STALENESS);
    uint256 usdPrice = USD_FEED.readFresh(USD_MAX_STALENESS);
    uint256 scale = (10 ** RATE_FEED_DECIMALS) * WAD * (10 ** USD_FEED_DECIMALS);
    return Math.mulDiv(amount, rate * usdPrice * CENTS_PER_USD, scale);
  }

  /// @inheritdoc IPriceAdapter
  function token() external view virtual returns (address) {
    return TOKEN;
  }

  /// @inheritdoc IPriceAdapter
  function tokenDecimals() external pure virtual returns (uint8) {
    return TOKEN_DECIMALS;
  }
}
