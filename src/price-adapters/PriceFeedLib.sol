// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {AggregatorV3Interface} from "@chainlink/contracts/src/v0.8/shared/interfaces/AggregatorV3Interface.sol";

/// @title PriceFeedLib
/// @notice Single, audited place for reading a Chainlink feed safely. Every
///         adapter routes its oracle reads through here so the staleness and
///         positivity guards have one implementation, not one per adapter.
library PriceFeedLib {
  error StalePrice(address feed, uint256 updatedAt, uint256 maxStaleness);
  error NonPositivePrice(address feed, int256 answer);
  error InvalidMaxStaleness(uint256 provided, uint256 min, uint256 max);

  uint256 internal constant STALENESS_MIN = 1 minutes;
  uint256 internal constant STALENESS_MAX = 7 days;
  /// @notice How far ahead of block time `updatedAt` may be before `readFresh` treats the price as stale.
  uint256 internal constant MAX_FUTURE_SKEW = 15 minutes;

  /// @notice Revert unless `maxStaleness` is within [STALENESS_MIN, STALENESS_MAX].
  function requireValidStaleness(
    uint256 maxStaleness
  ) internal pure {
    if (maxStaleness < STALENESS_MIN || maxStaleness > STALENESS_MAX) {
      revert InvalidMaxStaleness(maxStaleness, STALENESS_MIN, STALENESS_MAX);
    }
  }

  // ---------------------------------------------------------------------------
  // Feed decimals
  // ---------------------------------------------------------------------------

  error InvalidFeedDecimals(address feed, uint8 provided, uint8 max);

  /// @notice Highest `decimals()` a price feed may report.
  uint8 internal constant FEED_DECIMALS_MAX = 18;

  /// @notice Read `decimals()`, reverting if it is above FEED_DECIMALS_MAX.
  function readDecimals(
    AggregatorV3Interface feed
  ) internal view returns (uint8 feedDecimals) {
    feedDecimals = feed.decimals();
    if (feedDecimals > FEED_DECIMALS_MAX) revert InvalidFeedDecimals(address(feed), feedDecimals, FEED_DECIMALS_MAX);
  }

  // ---------------------------------------------------------------------------
  // L2 sequencer uptime
  // ---------------------------------------------------------------------------

  error SequencerDown();
  error SequencerGracePeriodNotOver(uint256 timeSinceUp, uint256 gracePeriod);
  error InvalidGracePeriod(uint256 provided, uint256 min, uint256 max);
  error InvalidSequencerUptimeFeed(address feed, uint8 feedDecimals, int256 answer);

  /// @notice Sanity bounds for the post-recovery grace period.
  uint256 internal constant GRACE_PERIOD_MIN = 1 minutes;
  uint256 internal constant GRACE_PERIOD_MAX = 6 hours;

  /// @notice Revert unless `gracePeriod` is within [GRACE_PERIOD_MIN, GRACE_PERIOD_MAX].
  function requireValidGracePeriod(
    uint256 gracePeriod
  ) internal pure {
    if (gracePeriod < GRACE_PERIOD_MIN || gracePeriod > GRACE_PERIOD_MAX) {
      revert InvalidGracePeriod(gracePeriod, GRACE_PERIOD_MIN, GRACE_PERIOD_MAX);
    }
  }

  /// @notice Revert unless `sequencerUptimeFeed` reports 0 decimals and a latest answer of 0 (up) or 1 (down).
  function requireValidSequencerFeed(
    AggregatorV3Interface sequencerUptimeFeed
  ) internal view {
    uint8 feedDecimals = sequencerUptimeFeed.decimals();
    // the other return values are deliberately ignored
    // forge-lint: disable-next-line(unused-return)
    (, int256 answer,,,) = sequencerUptimeFeed.latestRoundData();
    if (feedDecimals != 0 || (answer != 0 && answer != 1)) {
      revert InvalidSequencerUptimeFeed(address(sequencerUptimeFeed), feedDecimals, answer);
    }
  }

  /// @notice Revert unless the L2 sequencer is up  for longer than `gracePeriod`.
  function requireSequencerUp(
    AggregatorV3Interface sequencerUptimeFeed,
    uint256 gracePeriod
  ) internal view {
    // the other return values are deliberately ignored
    // forge-lint: disable-next-line(unused-return)
    (, int256 answer, uint256 startedAt,,) = sequencerUptimeFeed.latestRoundData();
    if (answer != 0 || startedAt == 0) revert SequencerDown();
    // the grace period is measured against block time by design; a startedAt ahead of it counts as just up
    // forge-lint: disable-next-line(block-timestamp)
    uint256 timeSinceUp = block.timestamp > startedAt ? block.timestamp - startedAt : 0;
    // forge-lint: disable-next-line(block-timestamp)
    if (timeSinceUp <= gracePeriod) revert SequencerGracePeriodNotOver(timeSinceUp, gracePeriod);
  }

  /// @notice Read `latestRoundData`, reverting if the answer is non-positive,
  ///         older than `maxStaleness` seconds, or more than `MAX_FUTURE_SKEW`
  ///         ahead of block time.
  /// @return answer the feed answer as a uint256 (guaranteed > 0).
  function readFresh(
    AggregatorV3Interface feed,
    uint256 maxStaleness
  ) internal view returns (uint256 answer) {
    // the other return values are deliberately ignored
    // forge-lint: disable-next-line(unused-return)
    (, int256 rawAnswer,, uint256 updatedAt,) = feed.latestRoundData();
    if (rawAnswer <= 0) revert NonPositivePrice(address(feed), rawAnswer);
    // updatedAt == 0 means "no data yet" and is treated as stale.
    // staleness is measured against block time by design; an updatedAt up to MAX_FUTURE_SKEW ahead of it counts
    // as age 0, and one further ahead is treated as stale
    // forge-lint: disable-next-line(block-timestamp)
    uint256 age = block.timestamp > updatedAt ? block.timestamp - updatedAt : 0;
    // forge-lint: disable-next-line(block-timestamp)
    if (updatedAt == 0 || updatedAt > block.timestamp + MAX_FUTURE_SKEW || age > maxStaleness) {
      revert StalePrice(address(feed), updatedAt, maxStaleness);
    }
    // casting to 'uint256' is safe because a non-positive answer reverts above
    // forge-lint: disable-next-line(unsafe-typecast)
    return uint256(rawAnswer);
  }
}
