// SPDX-License-Identifier: BUSL-1.1
// SPDX-FileCopyrightText: 2026 Chainlink Labs Inc. and its affiliates with contributions from Demerzel Solutions Limited
pragma solidity ^0.8.26;

import {CommitteeVerifier} from "@chainlink/contracts-ccip/contracts/ccvs/CommitteeVerifier.sol";
import {BaseVerifier} from "@chainlink/contracts-ccip/contracts/ccvs/components/BaseVerifier.sol";
import {ICrossChainVerifierV1} from "@chainlink/contracts-ccip/contracts/interfaces/ICrossChainVerifierV1.sol";
import {Client} from "@chainlink/contracts-ccip/contracts/libraries/Client.sol";
import {FinalityCodec} from "@chainlink/contracts-ccip/contracts/libraries/FinalityCodec.sol";

import {IPriceAdapter} from "./../price-adapters/IPriceAdapter.sol";
import {BpsFeeConfig} from "./BpsFeeConfig.sol";
import {IERC20Metadata} from "@openzeppelin/contracts@5.3.0/token/ERC20/extensions/IERC20Metadata.sol";

/// @title BpsFeeCommitteeVerifier
/// @notice A thin {CommitteeVerifier} subclass that charges the CCV operator a
///         value-based fee: `fee = transferValueUSD * feeBps`, clamped to a
///         `[minFeeUSDCents, capUSDCents]` range. Everything else — signature
///         verification (`verifyMessage`), forwarding (`forwardToVerifier`) and
///         fee withdrawal (`withdrawFeeTokens`) — is inherited unchanged so the
///         fee path stays cleanly isolated from the verification path
///         (scoping doc Section 2, "Recommended structure").
/// @dev    Token-agnostic by design. Transfer value is computed by pricing each
///         transferred token with a token-specific {IPriceAdapter} and summing
///         the USD-cent results, so a single deployment supports messages that
///         carry multiple, differently-denominated tokens. wstETH is just one
///         adapter you can register; nothing here is asset-specific.
///
///         Two independent config surfaces:
///           - fee policy   : per destination chain ({BpsFeeConfig})
///           - price adapter : per token, global (a token's USD value does not
///                             depend on the destination)
///
///         Deployment: register the deployed instance as the `implementation`
///         behind the `VersionedVerifierResolver` (outbound per dest chain,
///         inbound per version tag) using a distinct `versionTag` and a
///         non-overlapping signer set (scoping doc Section 3).
contract BpsFeeCommitteeVerifier is CommitteeVerifier {
  /// @notice Gas forwarded to a price adapter when {getFee} runs with
  ///         `requireAllTokensPriced == false`.
  uint256 public constant ADAPTER_GAS_LIMIT = 200_000;

  /// @notice Upper bound of the transfer value {getFee} sums to;
  ///         `MAX_VALUE_USD_CENTS * 10_000` fits in a uint256.
  uint256 public constant MAX_VALUE_USD_CENTS = type(uint256).max / 10_000;

  /// @notice Per-destination-chain bps fee policy.
  mapping(uint64 destChainSelector => BpsFeeConfig config) internal s_feeConfig;

  /// @notice Per-token price adapter registry (token address on this chain ->
  ///         adapter that prices it in USD cents). Unset (address(0)) means the
  ///         token is unpriced and contributes zero value (see {getFee}).
  mapping(address token => IPriceAdapter adapter) internal s_priceAdapter;

  /// @notice When true, {getFee} reverts {UnpricedToken} for any transferred
  ///         token that has no registered adapter, instead of silently pricing
  ///         it as zero.
  /// @dev    Applies only where the fee depends on the transfer's value: a
  ///         constant-fee policy (feeBps == 0, or minFeeUSDCents == capUSDCents)
  ///         prices no token, so it never reverts here (see {getFee}).
  bool internal s_requireAllTokensPriced;

  error CapBelowFloor(uint16 capUSDCents, uint16 minFeeUSDCents);
  error FeeBpsTooHigh(uint16 feeBps);
  error ZeroToken();
  error LengthMismatch();
  error MinFeeMustBeNonZero();
  error AdapterTokenMismatch(address token, address adapterToken);
  error AdapterDecimalsMismatch(address token, uint8 tokenDecimals, uint8 adapterDecimals);
  error UnpricedToken(address token);

  /// @notice Emitted when the bps fee policy for a destination chain is set.
  event BpsFeeConfigSet(uint64 indexed destChainSelector, BpsFeeConfig config);

  /// @notice Emitted when a token's price adapter is set (or cleared to address(0)).
  event PriceAdapterSet(address indexed token, address indexed adapter);

  /// @notice Emitted when the require-all-tokens-priced posture is updated
  event RequireAllTokensPricedSet(bool required);

  /// @param dynamicConfig     inherited CommitteeVerifier dynamic config (incl. feeAggregator)
  /// @param storageLocations  inherited BaseVerifier storage locations
  /// @param rmn               RMN address
  /// @param versionTag        distinct version tag for resolver registration (Section 3)
  constructor(
    DynamicConfig memory dynamicConfig,
    string[] memory storageLocations,
    address rmn,
    bytes4 versionTag
  ) CommitteeVerifier(dynamicConfig, storageLocations, rmn, versionTag) {}

  // ---------------------------------------------------------------------------
  // Fee override — THE single point of change (scoping doc Section 2)
  // ---------------------------------------------------------------------------

  /// @notice Overrides BaseVerifier.getFee (declared `virtual`, inherited via
  ///         CommitteeVerifier). Returns a value-based fee for token transfers,
  ///         clamped to `[minFeeUSDCents, capUSDCents]`; falls back to the
  ///         inherited flat fee when no bps policy is enabled for
  ///         `destChainSelector`.
  /// @dev    A constant-fee policy (feeBps == 0, or minFeeUSDCents ==
  ///         capUSDCents) returns minFeeUSDCents without querying any price
  ///         adapter: the clamp makes the fee independent of the transfer value.
  function getFee(
    uint64 destChainSelector,
    Client.EVM2AnyMessage memory message,
    bytes memory, // extraArgs
    bytes4 requestedFinality
  )
    external
    view
    override(BaseVerifier, ICrossChainVerifierV1)
    returns (uint16 feeUSDCents, uint32 gasForVerification, uint32 payloadSizeBytes)
  {
    // The inherited base config always supplies gasForVerification /
    // payloadSizeBytes, and the flat feeUSDCents used as the fallback.
    RemoteChainConfig storage baseCfg = _getRemoteChainConfig(destChainSelector);

    if (address(baseCfg.router) == address(0)) revert RemoteChainNotSupported(destChainSelector);

    FinalityCodec._ensureRequestedFinalityAllowed(requestedFinality, getAllowedFinalityConfig());

    BpsFeeConfig storage cfg = s_feeConfig[destChainSelector];

    // No bps config -> stock flat-fee behavior.
    if (!cfg.enabled) {
      return (baseCfg.feeUSDCents, baseCfg.gasForVerification, baseCfg.payloadSizeBytes);
    }

    // Data-only messages fall back to the inherited flat fee
    if (message.tokenAmounts.length == 0) {
      return (baseCfg.feeUSDCents, baseCfg.gasForVerification, baseCfg.payloadSizeBytes);
    }

    // Constant-fee policy: with feeBps == 0 the bps fee is 0 and clamps up to the floor;
    // with minFeeUSDCents == capUSDCents every fee clamps to that one value. Either way the
    // fee is minFeeUSDCents whatever the tokens are worth, so no adapter is queried and
    // s_requireAllTokensPriced does not apply: an unpriced token, a stale feed or an L2
    // sequencer grace period cannot block a send whose fee does not depend on them.
    if (cfg.feeBps == 0 || cfg.minFeeUSDCents == cfg.capUSDCents) {
      return (cfg.minFeeUSDCents, baseCfg.gasForVerification, baseCfg.payloadSizeBytes);
    }

    // Value the transfer by pricing each token with its own adapter and summing
    // the USD-cent results. This supports multi-token and mixed-token messages.
    // A message with no (priced) token transfer has zero value and falls to the
    // floor.
    uint256 valueUSDCents = 0;
    uint256 nTokens = message.tokenAmounts.length;
    bool requireAllPriced = s_requireAllTokensPriced;
    for (uint256 i = 0; i < nTokens; ++i) {
      address token = message.tokenAmounts[i].token;
      IPriceAdapter adapter = s_priceAdapter[token];

      // Unpriced token allowed -> contributes zero value
      // Unpriced token not allowed -> reverts
      if (address(adapter) == address(0)) {
        if (requireAllPriced) revert UnpricedToken(token);
        continue; // fail-open: contributes zero value
      }
      // Broken price feeds revert or get skipped depending on the configuration
      uint256 tokenValueUSDCents;
      if (requireAllPriced) {
        tokenValueUSDCents = adapter.getValueInUSDCents(message.tokenAmounts[i].amount);
      } else {
        tokenValueUSDCents = _tryGetValueInUSDCents(adapter, message.tokenAmounts[i].amount);
      }
      valueUSDCents = _addCapped(valueUSDCents, tokenValueUSDCents);
    }

    uint256 fee = (valueUSDCents * uint256(cfg.feeBps)) / 10_000; // feeBps 5 -> 0.05%
    if (fee < cfg.minFeeUSDCents) fee = cfg.minFeeUSDCents; // floor
    if (fee > cfg.capUSDCents) fee = cfg.capUSDCents; // cap (<= 65_535)

    // casting to 'uint16' is safe because `fee` is clamped to the uint16 `capUSDCents` above
    // forge-lint: disable-next-line(unsafe-typecast)
    return (uint16(fee), baseCfg.gasForVerification, baseCfg.payloadSizeBytes);
  }

  /// @notice USD-cent value of `amount` from `adapter`, called with
  ///         {ADAPTER_GAS_LIMIT} gas; 0 if the call reverts, runs out of gas or
  ///         returns fewer than 32 bytes.
  /// @dev    Copies at most the first 32 bytes of the return data.
  function _tryGetValueInUSDCents(
    IPriceAdapter adapter,
    uint256 amount
  ) internal view returns (uint256 valueUSDCents) {
    bytes4 selector = IPriceAdapter.getValueInUSDCents.selector;
    assembly ("memory-safe") {
      mstore(0x00, selector)
      mstore(0x04, amount)
      let success := staticcall(ADAPTER_GAS_LIMIT, adapter, 0x00, 0x24, 0x00, 0x20)
      if and(success, gt(returndatasize(), 0x1f)) { valueUSDCents := mload(0x00) }
    }
  }

  /// @notice `a + b`, capped at {MAX_VALUE_USD_CENTS}. `a` must not exceed it.
  function _addCapped(
    uint256 a,
    uint256 b
  ) internal pure returns (uint256) {
    if (b >= MAX_VALUE_USD_CENTS - a) return MAX_VALUE_USD_CENTS;
    return a + b;
  }

  // ---------------------------------------------------------------------------
  // Config administration
  // ---------------------------------------------------------------------------

  /// @notice Set (or update) the bps fee policy for a destination chain.
  /// @dev    Enabling requires a remote chain config for the destination
  ///         (gasForVerification != 0). A paused destination (router == address(0))
  ///         is accepted; {getFee} reverts for it until the router is set again.
  function setFeeConfig(
    uint64 destChainSelector,
    BpsFeeConfig calldata config
  ) external onlyOwner {
    if (config.enabled && config.minFeeUSDCents == 0) revert MinFeeMustBeNonZero();
    if (config.feeBps > 10_000) revert FeeBpsTooHigh(config.feeBps);
    if (config.capUSDCents < config.minFeeUSDCents) revert CapBelowFloor(config.capUSDCents, config.minFeeUSDCents);
    if (config.enabled && _getRemoteChainConfig(destChainSelector).gasForVerification == 0) {
      revert RemoteChainNotSupported(destChainSelector);
    }
    s_feeConfig[destChainSelector] = config;
    emit BpsFeeConfigSet(destChainSelector, config);
  }

  /// @notice Set the fail-open/fail-closed posture for unpriced tokens.
  /// @dev    Fail-open (false) prices a token whose adapter is missing or reverts as zero.
  ///         An adapter reverts on a stale feed or, on an L2, while the sequencer is down or
  ///         in its grace period. Both are public, so a sender can time a large transfer for
  ///         such a window and pay only minFeeUSDCents. Fail-closed (true) reverts getFee
  ///         instead, which blocks every send carrying the token for that window.
  function setRequireAllTokensPriced(
    bool required
  ) external onlyOwner {
    s_requireAllTokensPriced = required;
    emit RequireAllTokensPricedSet(required);
  }

  /// @notice Register (or clear) the price adapter for a token. Pass
  ///         `adapter == address(0)` to unregister.
  /// @dev    Registering requires `adapter.token() == token` and `adapter.tokenDecimals()`
  ///         equal to the token's `decimals()`; a token without `decimals()` cannot be
  ///         registered.
  function setPriceAdapter(
    address token,
    IPriceAdapter adapter
  ) external onlyOwner {
    _setPriceAdapter(token, adapter);
  }

  /// @notice Batch variant of setPriceAdapter.
  function setPriceAdapters(
    address[] calldata tokens,
    IPriceAdapter[] calldata adapters
  ) external onlyOwner {
    if (tokens.length != adapters.length) revert LengthMismatch();
    for (uint256 i = 0; i < tokens.length; ++i) {
      _setPriceAdapter(tokens[i], adapters[i]);
    }
  }

  function _setPriceAdapter(
    address token,
    IPriceAdapter adapter
  ) internal {
    if (token == address(0)) revert ZeroToken();
    // When registering (not clearing), the adapter must price exactly this token, with
    // the token's own decimals.
    if (address(adapter) != address(0)) {
      address adapterToken = adapter.token();
      if (adapterToken != token) revert AdapterTokenMismatch(token, adapterToken);
      uint8 tokenDecimals = IERC20Metadata(token).decimals();
      uint8 adapterDecimals = adapter.tokenDecimals();
      if (adapterDecimals != tokenDecimals) revert AdapterDecimalsMismatch(token, tokenDecimals, adapterDecimals);
    }
    s_priceAdapter[token] = adapter;
    emit PriceAdapterSet(token, address(adapter));
  }

  /// @notice Read the bps fee policy for a destination chain.
  function getFeeConfig(
    uint64 destChainSelector
  ) external view returns (BpsFeeConfig memory) {
    return s_feeConfig[destChainSelector];
  }

  /// @notice Read the price adapter registered for a token (address(0) if none).
  function getPriceAdapter(
    address token
  ) external view returns (IPriceAdapter) {
    return s_priceAdapter[token];
  }

  /// @notice Read the current require-all-tokens-priced posture.
  function requireAllTokensPriced() external view returns (bool) {
    return s_requireAllTokensPriced;
  }

  /// @notice Off-chain monitoring aid: return the transferred tokens in
  ///         `message` that have NO registered price adapter and would
  ///         therefore contribute zero value under the fail-open policy.
  function getUnpricedTokens(
    Client.EVM2AnyMessage memory message
  ) external view returns (address[] memory unpriced) {
    uint256 nTokens = message.tokenAmounts.length;
    uint256 count = 0;
    for (uint256 i = 0; i < nTokens; ++i) {
      if (address(s_priceAdapter[message.tokenAmounts[i].token]) == address(0)) ++count;
    }
    unpriced = new address[](count);
    uint256 j = 0;
    for (uint256 i = 0; i < nTokens; ++i) {
      address token = message.tokenAmounts[i].token;
      if (address(s_priceAdapter[token]) == address(0)) unpriced[j++] = token;
    }
  }
}
