// SPDX-License-Identifier: BUSL-1.1
// SPDX-FileCopyrightText: 2026 SmartContract Chainlink Limited SEZC with contributions from Demerzel Solutions Limited
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";

import {BpsFeeCommitteeVerifier} from "../../src/bps/BpsFeeCommitteeVerifier.sol";
import {BpsFeeConfig} from "../../src/bps/BpsFeeConfig.sol";
import {IPriceAdapter} from "../../src/price-adapters/IPriceAdapter.sol";
import {WstETHUSDPriceAdapter} from "../../src/price-adapters/WstETHUSDPriceAdapter.sol";

import {CommitteeVerifier} from "@chainlink/contracts-ccip/contracts/ccvs/CommitteeVerifier.sol";
import {BaseVerifier} from "@chainlink/contracts-ccip/contracts/ccvs/components/BaseVerifier.sol";
import {IRouter} from "@chainlink/contracts-ccip/contracts/interfaces/IRouter.sol";
import {Client} from "@chainlink/contracts-ccip/contracts/libraries/Client.sol";

import {MockAggregatorV3} from "../mocks/MockAggregatorV3.sol";
import {MockPriceAdapter} from "../mocks/MockPriceAdapter.sol";
import {MockWstETH} from "../mocks/MockWstETH.sol";

/// @notice Proves the off-chain fee-accounting recipe (docs/ACCOUNTING.md) is
///         sound on-chain:
///           (1) Formula parity — the fee can be reconstructed using ONLY public
///               view getters (getFeeConfig / getPriceAdapter / adapter value /
///               getRemoteChainConfig for the flat fallback) and the documented
///               math, and it matches getFee exactly. If getFee's math ever
///               diverges from the doc, these go red.
///           (2) Reproducibility — getFee is a deterministic pure function of
///               (message, config, oracle state), so replaying an archival
///               eth_call at the send block reproduces the historical charge.
/// @dev    Limits of the recipe:
///           - It reconstructs the USD-cent quote. The OnRamp converts that quote
///             into a fee-token charge, which this does not model.
///           - A replay reads the state at the END of the block. A config or
///             oracle update earlier in the same block, after the send, makes the
///             replay differ from the charge.

contract AccountingReconstructionTest is Test {
  BpsFeeCommitteeVerifier internal verifier;

  MockWstETH internal wstETH;
  MockAggregatorV3 internal feed; // wstETH/USD, 8 decimals
  WstETHUSDPriceAdapter internal adapter1; // real adapter (mutable oracle)
  MockPriceAdapter internal adapter2; // linear, $500 / token

  address internal token1; // == address(wstETH)
  address internal token2 = makeAddr("token2");
  address internal tokenUnpriced = makeAddr("tokenUnpriced");

  uint64 internal constant DEST = 1; // bps enabled
  uint64 internal constant DEST_FLAT = 2; // disabled -> flat fallback

  uint16 internal constant FLAT_FEE = 25;
  uint16 internal constant FEE_BPS = 5;
  uint16 internal constant MIN_CENTS = 10;
  uint16 internal constant CAP_CENTS = 1000;

  uint256 internal constant MAX_STALENESS = 1 hours;
  uint256 internal constant START_TS = 1_000_000;

  function setUp() public {
    vm.warp(START_TS);
    verifier = new BpsFeeCommitteeVerifier(
      CommitteeVerifier.DynamicConfig({feeAggregator: makeAddr("agg"), allowlistAdmin: makeAddr("admin")}),
      new string[](0),
      makeAddr("rmn"),
      bytes4(uint32(1))
    );
    _setBase(DEST, FLAT_FEE);
    _setBase(DEST_FLAT, FLAT_FEE);
    verifier.setFeeConfig(
      DEST, BpsFeeConfig({feeBps: FEE_BPS, minFeeUSDCents: MIN_CENTS, capUSDCents: CAP_CENTS, enabled: true})
    );

    wstETH = new MockWstETH();
    feed = new MockAggregatorV3(8, 4800e8, block.timestamp);
    adapter1 = new WstETHUSDPriceAdapter(address(wstETH), address(feed), MAX_STALENESS);
    adapter2 = new MockPriceAdapter(token2, 50_000);
    token1 = address(wstETH);

    verifier.setPriceAdapter(token1, IPriceAdapter(address(adapter1)));
    verifier.setPriceAdapter(token2, IPriceAdapter(address(adapter2)));
  }

  function _setBase(
    uint64 dest,
    uint16 flatFee
  ) internal {
    BaseVerifier.RemoteChainConfigArgs[] memory a = new BaseVerifier.RemoteChainConfigArgs[](1);
    a[0] = BaseVerifier.RemoteChainConfigArgs({
      router: IRouter(makeAddr("router")),
      remoteChainSelector: dest,
      allowlistEnabled: false,
      feeUSDCents: flatFee,
      gasForVerification: 90_000,
      payloadSizeBytes: 256
    });
    verifier.applyRemoteChainConfigUpdates(a);
  }

  // --- message helpers -------------------------------------------------------

  function _empty() internal pure returns (Client.EVM2AnyMessage memory m) {
    m.tokenAmounts = new Client.EVMTokenAmount[](0);
  }

  function _msg1(
    address t,
    uint256 a
  ) internal pure returns (Client.EVM2AnyMessage memory m) {
    m = _empty();
    m.tokenAmounts = new Client.EVMTokenAmount[](1);
    m.tokenAmounts[0] = Client.EVMTokenAmount({token: t, amount: a});
  }

  function _msg2(
    address t0,
    uint256 a0,
    address t1,
    uint256 a1
  ) internal pure returns (Client.EVM2AnyMessage memory m) {
    m = _empty();
    m.tokenAmounts = new Client.EVMTokenAmount[](2);
    m.tokenAmounts[0] = Client.EVMTokenAmount({token: t0, amount: a0});
    m.tokenAmounts[1] = Client.EVMTokenAmount({token: t1, amount: a1});
  }

  // --- on-chain vs off-chain-reconstruction ----------------------------------

  function _onchain(
    uint64 dest,
    Client.EVM2AnyMessage memory m
  ) internal view returns (uint16 fee) {
    // the other return values are deliberately ignored
    // forge-lint: disable-next-line(unused-return)
    (fee,,) = verifier.getFee(dest, m, "", bytes4(0));
  }

  /// @dev The documented off-chain reconstruction, using ONLY public getters.
  ///      An indexer implementing ACCOUNTING.md runs exactly this.
  function _reconstruct(
    uint64 dest,
    Client.EVM2AnyMessage memory m
  ) internal view returns (uint16) {
    BpsFeeConfig memory c = verifier.getFeeConfig(dest);
    if (!c.enabled) {
      // the other return values are deliberately ignored
      // forge-lint: disable-next-line(unused-return)
      (BaseVerifier.RemoteChainConfigArgs memory rc,) = verifier.getRemoteChainConfig(dest);
      return rc.feeUSDCents; // flat fallback (bps policy disabled)
    }
    if (m.tokenAmounts.length == 0) {
      // the other return values are deliberately ignored
      // forge-lint: disable-next-line(unused-return)
      (BaseVerifier.RemoteChainConfigArgs memory rc,) = verifier.getRemoteChainConfig(dest);
      return rc.feeUSDCents; // data-only message -> flat fallback
    }
    // Pricing follows requireAllTokensPriced: strict, an unpriced token or a reverting
    // adapter means no quote (getFee reverts); permissive, either counts as zero.
    bool strict = verifier.requireAllTokensPriced();
    uint256 value = 0;
    for (uint256 i = 0; i < m.tokenAmounts.length; ++i) {
      IPriceAdapter a = verifier.getPriceAdapter(m.tokenAmounts[i].token);
      if (address(a) == address(0)) {
        if (strict) revert BpsFeeCommitteeVerifier.UnpricedToken(m.tokenAmounts[i].token);
        continue; // unpriced -> zero
      }
      if (strict) {
        value += a.getValueInUSDCents(m.tokenAmounts[i].amount);
      } else {
        try a.getValueInUSDCents(m.tokenAmounts[i].amount) returns (uint256 v) {
          value += v;
        } catch {
          // a reverting adapter -> zero
        }
      }
    }
    uint256 fee = (value * uint256(c.feeBps)) / 10_000;
    if (fee < c.minFeeUSDCents) fee = c.minFeeUSDCents;
    if (fee > c.capUSDCents) fee = c.capUSDCents;
    // casting to 'uint16' is safe because `fee` is clamped to the uint16 `capUSDCents` above
    // forge-lint: disable-next-line(unsafe-typecast)
    return uint16(fee);
  }

  function _assertParity(
    uint64 dest,
    Client.EVM2AnyMessage memory m
  ) internal view {
    assertEq(_reconstruct(dest, m), _onchain(dest, m), "reconstruction == getFee");
  }

  // --- (1) formula parity across the case matrix -----------------------------

  function test_parity_single() public view {
    _assertParity(DEST, _msg1(token1, 1e18));
  }

  function test_parity_multiToken() public view {
    _assertParity(DEST, _msg2(token1, 1e18, token2, 3e18));
  }

  function test_parity_unpricedToken() public view {
    _assertParity(DEST, _msg2(token1, 1e18, tokenUnpriced, 5e18));
  }

  function test_parity_cap() public view {
    _assertParity(DEST, _msg1(token1, 100e18));
  }

  function test_parity_floor() public view {
    _assertParity(DEST, _msg1(token1, 1e15));
  }

  function test_parity_noTokens() public view {
    _assertParity(DEST, _empty());
  }

  function test_parity_disabledFlatFallback() public view {
    _assertParity(DEST_FLAT, _msg1(token1, 1e18));
  }

  function test_parity_revertingAdapter_permissive() public {
    // getFee skips a reverting adapter in permissive mode; the recipe must too (A-09).
    adapter2.setShouldRevert(true);
    _assertParity(DEST, _msg2(token1, 1e18, token2, 3e18));
  }

  function test_parity_staleFeed_permissive() public {
    vm.warp(block.timestamp + MAX_STALENESS + 1);
    _assertParity(DEST, _msg2(token1, 1e18, token2, 3e18));
  }

  function test_parity_revertingAdapter_strict_bothRevert() public {
    verifier.setRequireAllTokensPriced(true);
    adapter2.setShouldRevert(true);
    Client.EVM2AnyMessage memory m = _msg2(token1, 1e18, token2, 3e18);
    vm.expectRevert(MockPriceAdapter.MockAdapterReverted.selector);
    this.onchainExternal(DEST, m);
    vm.expectRevert(MockPriceAdapter.MockAdapterReverted.selector);
    this.reconstructExternal(DEST, m);
  }

  function test_parity_unpricedToken_strict_bothRevert() public {
    verifier.setRequireAllTokensPriced(true);
    Client.EVM2AnyMessage memory m = _msg2(token1, 1e18, tokenUnpriced, 5e18);
    bytes memory err = abi.encodeWithSelector(BpsFeeCommitteeVerifier.UnpricedToken.selector, tokenUnpriced);
    vm.expectRevert(err);
    this.onchainExternal(DEST, m);
    vm.expectRevert(err);
    this.reconstructExternal(DEST, m);
  }

  function test_parity_strict_allPriced() public {
    verifier.setRequireAllTokensPriced(true);
    _assertParity(DEST, _msg2(token1, 1e18, token2, 3e18));
  }

  /// @dev External wrappers so vm.expectRevert can catch a revert from either side.
  function onchainExternal(
    uint64 dest,
    Client.EVM2AnyMessage memory m
  ) external view returns (uint16) {
    return _onchain(dest, m);
  }

  function reconstructExternal(
    uint64 dest,
    Client.EVM2AnyMessage memory m
  ) external view returns (uint16) {
    return _reconstruct(dest, m);
  }

  function testFuzz_parity(
    uint256 amount
  ) public view {
    amount = bound(amount, 0, 1e33);
    _assertParity(DEST, _msg1(token1, amount));
  }

  // --- (2) reproducibility / determinism -------------------------------------

  function test_repeatedCalls_areEqual() public view {
    assertEq(_onchain(DEST, _msg1(token1, 1e18)), _onchain(DEST, _msg1(token1, 1e18)));
  }

  function test_reproducible_acrossOracleRoundTrip() public {
    uint16 a = _onchain(DEST, _msg1(token1, 1e18));
    feed.setAnswer(9600e8); // price doubles
    uint16 b = _onchain(DEST, _msg1(token1, 1e18));
    feed.setAnswer(4800e8); // restore original round
    uint16 a2 = _onchain(DEST, _msg1(token1, 1e18));

    assertTrue(b != a, "fee tracks oracle state");
    assertEq(a2, a, "restoring the round reproduces the fee");
  }

  function test_callerInvariant() public {
    uint16 a = _onchain(DEST, _msg1(token1, 1e18));
    vm.prank(makeAddr("randomIndexer"));
    // the other return values are deliberately ignored
    // forge-lint: disable-next-line(unused-return)
    (uint16 b,,) = verifier.getFee(DEST, _msg1(token1, 1e18), "", bytes4(0));
    assertEq(a, b, "fee independent of caller");
  }

  function test_timeInvariant_whileFeedFresh() public {
    uint16 a = _onchain(DEST, _msg1(token1, 1e18));
    vm.warp(block.timestamp + 30 minutes); // still within MAX_STALENESS
    uint16 b = _onchain(DEST, _msg1(token1, 1e18));
    assertEq(a, b, "fee independent of time while feed is fresh");
  }
}
