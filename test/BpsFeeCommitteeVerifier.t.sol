// SPDX-License-Identifier: BUSL-1.1
// SPDX-FileCopyrightText: 2026 SmartContract Chainlink Limited SEZC with contributions from Demerzel Solutions Limited
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";

import {BpsFeeCommitteeVerifier} from "../src/bps/BpsFeeCommitteeVerifier.sol";
import {BpsFeeConfig} from "../src/bps/BpsFeeConfig.sol";
import {IPriceAdapter} from "../src/price-adapters/IPriceAdapter.sol";

import {CommitteeVerifier} from "@chainlink/contracts-ccip/contracts/ccvs/CommitteeVerifier.sol";
import {BaseVerifier} from "@chainlink/contracts-ccip/contracts/ccvs/components/BaseVerifier.sol";
import {IRouter} from "@chainlink/contracts-ccip/contracts/interfaces/IRouter.sol";
import {Client} from "@chainlink/contracts-ccip/contracts/libraries/Client.sol";
import {FinalityCodec} from "@chainlink/contracts-ccip/contracts/libraries/FinalityCodec.sol";

import {MockPriceAdapter} from "./mocks/MockPriceAdapter.sol";
import {MockWstETH} from "./mocks/MockWstETH.sol";

/// @notice A contract with no `decimals()`.
contract NoDecimalsToken {}

/// @notice Unit tests for the bps + floor + cap fee override and its config
///         administration. Deploys the real verifier (dummy constructor args)
///         and configures the inherited RemoteChainConfig through the real
///         `applyRemoteChainConfigUpdates` admin path.
contract BpsFeeCommitteeVerifierTest is Test {
  BpsFeeCommitteeVerifier internal verifier;

  MockPriceAdapter internal adapterA; // 1 token == $1000 == 100_000 cents
  MockPriceAdapter internal adapterB; // 1 token == $500  ==  50_000 cents

  address internal tokenA = makeAddr("tokenA");
  address internal tokenB = makeAddr("tokenB");
  address internal tokenUnpriced = makeAddr("tokenUnpriced");
  address internal stranger = makeAddr("stranger");

  // Destination selectors
  uint64 internal constant DEST = 1; // bps fee enabled
  uint64 internal constant DEST_FLAT = 2; // only base config, bps disabled
  uint64 internal constant UNCONFIGURED = 999; // never given a base config (no router)

  // Base (inherited) RemoteChainConfig values
  uint16 internal constant FLAT_FEE = 25; // cents
  uint32 internal constant GAS = 90_000;
  uint16 internal constant PAYLOAD = 256;

  // bps policy for DEST
  uint16 internal constant FEE_BPS = 5; // 0.05%
  uint16 internal constant MIN_CENTS = 10; // $0.10 floor
  uint16 internal constant CAP_CENTS = 1000; // $10 cap

  function setUp() public {
    CommitteeVerifier.DynamicConfig memory dc =
      CommitteeVerifier.DynamicConfig({feeAggregator: makeAddr("agg"), allowlistAdmin: makeAddr("allowlistAdmin")});

    verifier = new BpsFeeCommitteeVerifier(
      dc,
      new string[](0), // storageLocations (may be empty)
      makeAddr("rmn"), // rmn must be nonzero
      bytes4(uint32(1)) // versionTag must be nonzero
    );

    // Configure inherited base config for both destinations (gasForVerification must be != 0).
    BaseVerifier.RemoteChainConfigArgs[] memory args = new BaseVerifier.RemoteChainConfigArgs[](2);
    args[0] = BaseVerifier.RemoteChainConfigArgs({
      router: IRouter(makeAddr("router")),
      remoteChainSelector: DEST,
      allowlistEnabled: false,
      feeUSDCents: FLAT_FEE,
      gasForVerification: GAS,
      payloadSizeBytes: PAYLOAD
    });
    args[1] = BaseVerifier.RemoteChainConfigArgs({
      router: IRouter(makeAddr("router")),
      remoteChainSelector: DEST_FLAT,
      allowlistEnabled: false,
      feeUSDCents: FLAT_FEE,
      gasForVerification: GAS,
      payloadSizeBytes: PAYLOAD
    });
    verifier.applyRemoteChainConfigUpdates(args);

    // bps policy on DEST only.
    verifier.setFeeConfig(
      DEST, BpsFeeConfig({feeBps: FEE_BPS, minFeeUSDCents: MIN_CENTS, capUSDCents: CAP_CENTS, enabled: true})
    );

    // Per-token adapters.
    adapterA = new MockPriceAdapter(tokenA, 100_000); // $1000 / token
    adapterB = new MockPriceAdapter(tokenB, 50_000); // $500 / token
    verifier.setPriceAdapter(tokenA, IPriceAdapter(address(adapterA)));
    verifier.setPriceAdapter(tokenB, IPriceAdapter(address(adapterB)));
  }

  // --- helpers ---------------------------------------------------------------

  function _emptyMsg() internal pure returns (Client.EVM2AnyMessage memory m) {
    m.receiver = "";
    m.data = "";
    m.tokenAmounts = new Client.EVMTokenAmount[](0);
    m.feeToken = address(0);
    m.extraArgs = "";
  }

  /// @dev Rewrites `dest`'s base config with only the router changed.
  function _setRouter(
    uint64 dest,
    address router
  ) internal {
    BaseVerifier.RemoteChainConfigArgs[] memory args = new BaseVerifier.RemoteChainConfigArgs[](1);
    args[0] = BaseVerifier.RemoteChainConfigArgs({
      router: IRouter(router),
      remoteChainSelector: dest,
      allowlistEnabled: false,
      feeUSDCents: FLAT_FEE,
      gasForVerification: GAS,
      payloadSizeBytes: PAYLOAD
    });
    verifier.applyRemoteChainConfigUpdates(args);
  }

  function _msg(
    address token,
    uint256 amount
  ) internal pure returns (Client.EVM2AnyMessage memory m) {
    m = _emptyMsg();
    m.tokenAmounts = new Client.EVMTokenAmount[](1);
    m.tokenAmounts[0] = Client.EVMTokenAmount({token: token, amount: amount});
  }

  function _msg2(
    address t0,
    uint256 a0,
    address t1,
    uint256 a1
  ) internal pure returns (Client.EVM2AnyMessage memory m) {
    m = _emptyMsg();
    m.tokenAmounts = new Client.EVMTokenAmount[](2);
    m.tokenAmounts[0] = Client.EVMTokenAmount({token: t0, amount: a0});
    m.tokenAmounts[1] = Client.EVMTokenAmount({token: t1, amount: a1});
  }

  function _fee(
    uint64 dest,
    Client.EVM2AnyMessage memory m
  ) internal view returns (uint16 feeUSDCents) {
    // the other return values are deliberately ignored
    // forge-lint: disable-next-line(unused-return)
    (feeUSDCents,,) = verifier.getFee(dest, m, "", bytes4(0));
  }

  // --- fee math --------------------------------------------------------------

  function test_getFee_disabled_returnsFlatFee() public view {
    // DEST_FLAT has base config but no enabled bps policy.
    (uint16 fee, uint32 gas, uint32 payload) = verifier.getFee(DEST_FLAT, _msg(tokenA, 1e18), "", bytes4(0));
    assertEq(fee, FLAT_FEE, "flat fee");
    assertEq(gas, GAS, "gas passthrough");
    assertEq(payload, PAYLOAD, "payload passthrough");
  }

  function test_getFee_inRange_returnsBpsFee() public view {
    // 1 tokenA == $1000 == 100_000 cents; 100_000 * 5 / 10_000 = 50 cents.
    assertEq(_fee(DEST, _msg(tokenA, 1e18)), 50);
  }

  function test_getFee_belowFloor_returnsFloor() public view {
    // 0.01 tokenA == $10 == 1000 cents; 1000 * 5 / 10_000 = 0 -> floor 10.
    assertEq(_fee(DEST, _msg(tokenA, 1e16)), MIN_CENTS);
  }

  function test_getFee_aboveCap_returnsCap() public view {
    // 100 tokenA == $100k == 10_000_000 cents; *5/10_000 = 5000 -> cap 1000.
    assertEq(_fee(DEST, _msg(tokenA, 100e18)), CAP_CENTS);
  }

  function test_getFee_dataOnly_returnsFlatFee() public view {
    (uint16 fee, uint32 gas, uint32 payload) = verifier.getFee(DEST, _emptyMsg(), "", bytes4(0));
    assertEq(fee, FLAT_FEE, "data-only -> flat fee");
    assertEq(gas, GAS, "gas passthrough");
    assertEq(payload, PAYLOAD, "payload passthrough");
  }

  function test_getFee_zeroValuedToken_stillFloor() public view {
    // A message that DOES carry a token which prices to zero
    // still clamps to the floor
    assertEq(_fee(DEST, _msg(tokenUnpriced, 5e18)), MIN_CENTS);
  }

  function test_getFee_multipleTokens_sumsValues() public view {
    // tokenA 1e18 -> 100_000, tokenB 1e18 -> 50_000; sum 150_000; *5/10_000 = 75.
    assertEq(_fee(DEST, _msg2(tokenA, 1e18, tokenB, 1e18)), 75);
  }

  function test_getFee_unregisteredToken_contributesZero() public view {
    // tokenA priced (100_000) + unpriced token (ignored) -> value 100_000 -> 50.
    assertEq(_fee(DEST, _msg2(tokenA, 1e18, tokenUnpriced, 5e18)), 50);
  }

  function test_getFee_hugeTransfer_capsWithoutRevert() public view {
    // Enormous amount must clamp to cap and never overflow the uint16 cast.
    // the other return values are deliberately ignored
    // forge-lint: disable-next-line(unused-return)
    (uint16 fee,,) = verifier.getFee(DEST, _msg(tokenA, 1e30), "", bytes4(0));
    assertEq(fee, CAP_CENTS);
  }

  function testFuzz_getFee_withinBounds(
    uint256 amount
  ) public view {
    amount = bound(amount, 0, 1e33);
    uint16 fee = _fee(DEST, _msg(tokenA, amount));
    assertLe(fee, CAP_CENTS, "never above cap");
    assertGe(fee, MIN_CENTS, "never below floor (enabled)");
  }

  // --- access control --------------------------------------------------------

  function test_setFeeConfig_onlyOwner() public {
    vm.prank(stranger);
    vm.expectRevert();
    verifier.setFeeConfig(DEST, BpsFeeConfig({feeBps: 1, minFeeUSDCents: 1, capUSDCents: 2, enabled: true}));
  }

  function test_setPriceAdapter_onlyOwner() public {
    vm.prank(stranger);
    vm.expectRevert();
    verifier.setPriceAdapter(tokenA, IPriceAdapter(address(adapterA)));
  }

  function test_setPriceAdapters_onlyOwner() public {
    address[] memory tokens = new address[](1);
    IPriceAdapter[] memory adapters = new IPriceAdapter[](1);
    tokens[0] = tokenA;
    adapters[0] = IPriceAdapter(address(adapterA));
    vm.prank(stranger);
    vm.expectRevert();
    verifier.setPriceAdapters(tokens, adapters);
  }

  // --- validation ------------------------------------------------------------

  function test_setFeeConfig_revertsWhenCapBelowFloor() public {
    vm.expectRevert(abi.encodeWithSelector(BpsFeeCommitteeVerifier.CapBelowFloor.selector, uint16(50), uint16(100)));
    verifier.setFeeConfig(DEST, BpsFeeConfig({feeBps: 5, minFeeUSDCents: 100, capUSDCents: 50, enabled: true}));
  }

  function test_setFeeConfig_revertsWhenFeeBpsTooHigh() public {
    vm.expectRevert(abi.encodeWithSelector(BpsFeeCommitteeVerifier.FeeBpsTooHigh.selector, uint16(10_001)));
    verifier.setFeeConfig(DEST, BpsFeeConfig({feeBps: 10_001, minFeeUSDCents: 1, capUSDCents: 2, enabled: true}));
  }

  function test_getFee_revertsForUnconfiguredChain() public {
    vm.expectRevert(abi.encodeWithSelector(BaseVerifier.RemoteChainNotSupported.selector, UNCONFIGURED));
    // the expected revert is the assertion; the call returns no value
    // forge-lint: disable-next-line(unused-return)
    verifier.getFee(UNCONFIGURED, _msg(tokenA, 1e18), "", bytes4(0));
  }

  function test_setFeeConfig_revertsWhenEnablingUnconfiguredLane() public {
    vm.expectRevert(abi.encodeWithSelector(BaseVerifier.RemoteChainNotSupported.selector, UNCONFIGURED));
    verifier.setFeeConfig(UNCONFIGURED, BpsFeeConfig({feeBps: 5, minFeeUSDCents: 10, capUSDCents: 1000, enabled: true}));
  }

  /// @dev The policy is stored while DEST is paused, getFee still reverts, and the new
  ///      policy is the one charged once the router is set again.
  function test_setFeeConfig_updatesAPausedLane() public {
    _setRouter(DEST, address(0));
    verifier.setFeeConfig(DEST, BpsFeeConfig({feeBps: 8, minFeeUSDCents: 10, capUSDCents: 1000, enabled: true}));
    assertEq(verifier.getFeeConfig(DEST).feeBps, 8);

    vm.expectRevert(abi.encodeWithSelector(BaseVerifier.RemoteChainNotSupported.selector, DEST));
    // the expected revert is the assertion; the call returns no value
    // forge-lint: disable-next-line(unused-return)
    verifier.getFee(DEST, _msg(tokenA, 1e18), "", bytes4(0));

    _setRouter(DEST, makeAddr("router"));
    // the other return values are deliberately ignored
    // forge-lint: disable-next-line(unused-return)
    (uint16 fee,,) = verifier.getFee(DEST, _msg(tokenA, 1e18), "", bytes4(0));
    assertEq(fee, 80, "$1000 at 8 bps");
  }

  function test_setFeeConfig_allowsDisablingUnconfiguredLane() public {
    // Disabling a lane never needs a base config (the check is enabled-only).
    verifier.setFeeConfig(
      UNCONFIGURED, BpsFeeConfig({feeBps: 5, minFeeUSDCents: 10, capUSDCents: 1000, enabled: false})
    );
    assertFalse(verifier.getFeeConfig(UNCONFIGURED).enabled);
  }

  function test_getFee_revertsForDisallowedFinality() public {
    verifier.setAllowedFinalityConfig(bytes4(uint32(100))); // allow block depth >= 100
    vm.expectRevert(
      abi.encodeWithSelector(FinalityCodec.InvalidRequestedFinality.selector, bytes4(uint32(50)), bytes4(uint32(100)))
    );
    // the expected revert is the assertion; the call returns no value
    // forge-lint: disable-next-line(unused-return)
    verifier.getFee(DEST, _msg(tokenA, 1e18), "", bytes4(uint32(50))); // depth 50 < 100 -> disallowed
  }

  function test_getFee_allowsPermittedFinality() public {
    verifier.setAllowedFinalityConfig(bytes4(uint32(100)));
    // depth 150 >= 100 is allowed; getFee proceeds and returns the in-range bps fee.
    // the other return values are deliberately ignored
    // forge-lint: disable-next-line(unused-return)
    (uint16 fee,,) = verifier.getFee(DEST, _msg(tokenA, 1e18), "", bytes4(uint32(150)));
    assertEq(fee, 50);
  }

  function test_setFeeConfig_revertsWhenEnabledWithZeroFloor() public {
    vm.expectRevert(BpsFeeCommitteeVerifier.MinFeeMustBeNonZero.selector);
    verifier.setFeeConfig(DEST, BpsFeeConfig({feeBps: 5, minFeeUSDCents: 0, capUSDCents: 1000, enabled: true}));
  }

  function test_setFeeConfig_allowsZeroFloorWhenDisabled() public {
    // Disabled lanes fall back to the inherited flat fee, so a zero floor is fine.
    verifier.setFeeConfig(DEST_FLAT, BpsFeeConfig({feeBps: 5, minFeeUSDCents: 0, capUSDCents: 1000, enabled: false}));
    assertFalse(verifier.getFeeConfig(DEST_FLAT).enabled);
    assertEq(verifier.getFeeConfig(DEST_FLAT).minFeeUSDCents, 0);
  }

  function test_setFeeConfig_allowsZeroBpsWithNonZeroFloor() public {
    // feeBps == 0 with a non-zero floor is a legitimate flat-fee-via-floor lane.
    verifier.setFeeConfig(DEST, BpsFeeConfig({feeBps: 0, minFeeUSDCents: 10, capUSDCents: 1000, enabled: true}));
    assertEq(verifier.getFeeConfig(DEST).feeBps, 0);
    assertTrue(verifier.getFeeConfig(DEST).enabled);
  }

  function test_setPriceAdapter_revertsOnZeroToken() public {
    vm.expectRevert(BpsFeeCommitteeVerifier.ZeroToken.selector);
    verifier.setPriceAdapter(address(0), IPriceAdapter(address(adapterA)));
  }

  function test_setPriceAdapters_revertsOnLengthMismatch() public {
    address[] memory tokens = new address[](2);
    IPriceAdapter[] memory adapters = new IPriceAdapter[](1);
    vm.expectRevert(BpsFeeCommitteeVerifier.LengthMismatch.selector);
    verifier.setPriceAdapters(tokens, adapters);
  }

  function test_setPriceAdapter_revertsOnTokenMismatch() public {
    // adapterA prices tokenA; registering it under tokenB must revert.
    vm.expectRevert(abi.encodeWithSelector(BpsFeeCommitteeVerifier.AdapterTokenMismatch.selector, tokenB, tokenA));
    verifier.setPriceAdapter(tokenB, IPriceAdapter(address(adapterA)));
  }

  function test_setPriceAdapter_revertsOnDecimalsMismatch() public {
    // The adapter's math assumes 18 decimals; a 6-decimal token would be priced 1e12x too low.
    MockWstETH token = new MockWstETH();
    token.setDecimals(6);
    MockPriceAdapter adapter = new MockPriceAdapter(address(token), 100_000);
    vm.expectRevert(
      abi.encodeWithSelector(
        BpsFeeCommitteeVerifier.AdapterDecimalsMismatch.selector, address(token), uint8(6), uint8(18)
      )
    );
    verifier.setPriceAdapter(address(token), IPriceAdapter(address(adapter)));
  }

  function test_setPriceAdapter_acceptsMatchingDecimals() public {
    MockWstETH token = new MockWstETH();
    MockPriceAdapter adapter = new MockPriceAdapter(address(token), 100_000);
    verifier.setPriceAdapter(address(token), IPriceAdapter(address(adapter)));
    assertEq(address(verifier.getPriceAdapter(address(token))), address(adapter));
  }

  function test_setPriceAdapter_revertsOnTokenWithoutDecimals() public {
    address token = address(new NoDecimalsToken());
    MockPriceAdapter adapter = new MockPriceAdapter(token, 100_000);
    vm.expectRevert();
    verifier.setPriceAdapter(token, IPriceAdapter(address(adapter)));
  }

  function test_setPriceAdapters_revertsOnDecimalsMismatch() public {
    MockWstETH token = new MockWstETH();
    token.setDecimals(8);
    address[] memory tokens = new address[](2);
    tokens[0] = tokenA;
    tokens[1] = address(token);
    IPriceAdapter[] memory adapters = new IPriceAdapter[](2);
    adapters[0] = IPriceAdapter(address(adapterA));
    adapters[1] = IPriceAdapter(address(new MockPriceAdapter(address(token), 1)));
    vm.expectRevert(
      abi.encodeWithSelector(
        BpsFeeCommitteeVerifier.AdapterDecimalsMismatch.selector, address(token), uint8(8), uint8(18)
      )
    );
    verifier.setPriceAdapters(tokens, adapters);
  }

  function test_setPriceAdapter_revertsOnNonContractAdapter() public {
    // An EOA "adapter" has no code, so adapter.token() reverts and registration fails.
    vm.expectRevert();
    verifier.setPriceAdapter(tokenA, IPriceAdapter(makeAddr("notAnAdapter")));
  }

  function test_setPriceAdapter_allowsClearing() public {
    // Clearing (adapter == 0) skips the token() check.
    verifier.setPriceAdapter(tokenA, IPriceAdapter(address(0)));
    assertEq(address(verifier.getPriceAdapter(tokenA)), address(0));
  }

  // --- getters ---------------------------------------------------------------

  function test_getters_roundtrip() public view {
    BpsFeeConfig memory cfg = verifier.getFeeConfig(DEST);
    assertEq(cfg.feeBps, FEE_BPS);
    assertTrue(cfg.enabled);
    assertEq(address(verifier.getPriceAdapter(tokenA)), address(adapterA));
    assertEq(address(verifier.getPriceAdapter(tokenUnpriced)), address(0));
  }

  function test_getUnpricedTokens_flagsOnlyUnregistered() public view {
    // tokenA priced, tokenUnpriced not -> only tokenUnpriced returned.
    address[] memory unpriced = verifier.getUnpricedTokens(_msg2(tokenA, 1e18, tokenUnpriced, 5e18));
    assertEq(unpriced.length, 1, "one unpriced");
    assertEq(unpriced[0], tokenUnpriced, "the unregistered token");
  }

  function test_getUnpricedTokens_emptyWhenAllPriced() public view {
    address[] memory unpriced = verifier.getUnpricedTokens(_msg2(tokenA, 1e18, tokenB, 1e18));
    assertEq(unpriced.length, 0, "all priced -> none flagged");
  }

  function test_getUnpricedTokens_reportsAll() public {
    address[] memory unpriced = verifier.getUnpricedTokens(_msg2(tokenUnpriced, 1e18, makeAddr("tok2"), 1e18));
    assertEq(unpriced.length, 2, "both unpriced");
  }

  function test_requireAllTokensPriced_defaultsFalse_failsOpen() public view {
    // Default posture: an unregistered token still contributes zero (no revert),
    // so tokenA(100_000) + unpriced -> 50 cents, matching legacy behavior.
    assertFalse(verifier.requireAllTokensPriced(), "default fail-open");
    assertEq(_fee(DEST, _msg2(tokenA, 1e18, tokenUnpriced, 5e18)), 50);
  }

  function test_requireAllTokensPriced_strict_revertsOnUnpriced() public {
    verifier.setRequireAllTokensPriced(true);
    assertTrue(verifier.requireAllTokensPriced(), "strict posture set");
    // Now an unregistered token blocks the quote instead of pricing to zero.
    vm.expectRevert(abi.encodeWithSelector(BpsFeeCommitteeVerifier.UnpricedToken.selector, tokenUnpriced));
    // the expected revert is the assertion; the call returns no value
    // forge-lint: disable-next-line(unused-return)
    verifier.getFee(DEST, _msg2(tokenA, 1e18, tokenUnpriced, 5e18), "", bytes4(0));
  }

  function test_requireAllTokensPriced_strict_passesWhenAllPriced() public {
    verifier.setRequireAllTokensPriced(true);
    // Every token priced -> strict mode is a no-op; normal bps fee returned.
    assertEq(_fee(DEST, _msg2(tokenA, 1e18, tokenB, 1e18)), 75);
  }

  function test_setRequireAllTokensPriced_onlyOwner() public {
    vm.prank(stranger);
    vm.expectRevert();
    verifier.setRequireAllTokensPriced(true);
  }

  function test_getFee_brokenFeed_degradesToFloor() public {
    // adapterA is the only token; make its feed "stale" so the adapter reverts.
    adapterA.setShouldRevert(true);
    // Fail-open default: token degrades to zero value -> fee clamps to the floor,
    // and crucially getFee does NOT revert.
    assertEq(_fee(DEST, _msg(tokenA, 1e18)), MIN_CENTS);
  }

  function test_getFee_brokenFeed_stillPricesHealthyTokens() public {
    // tokenA healthy ($1000 -> 100_000), tokenB's feed broken (-> 0).
    adapterB.setShouldRevert(true);
    // Value = 100_000 (tokenA only); 100_000 * 5 / 10_000 = 50. No revert.
    assertEq(_fee(DEST, _msg2(tokenA, 1e18, tokenB, 1e18)), 50);
  }

  function test_getFee_allFeedsBroken_returnsFloor() public {
    adapterA.setShouldRevert(true);
    adapterB.setShouldRevert(true);
    // Both degrade to zero -> value 0 -> floor. Still no revert.
    assertEq(_fee(DEST, _msg2(tokenA, 1e18, tokenB, 1e18)), MIN_CENTS);
  }

  function test_getFee_brokenFeed_strictReverts_bubblesAdapterError() public {
    verifier.setRequireAllTokensPriced(true);
    adapterA.setShouldRevert(true);
    // Fail-closed: the adapter's own revert bubbles unwrapped,
    // rather than degrading to the floor.
    vm.expectRevert(MockPriceAdapter.MockAdapterReverted.selector);
    // the expected revert is the assertion; the call returns no value
    // forge-lint: disable-next-line(unused-return)
    verifier.getFee(DEST, _msg(tokenA, 1e18), "", bytes4(0));
  }

  function test_getFee_healthyFeed_unaffectedByPolicy() public {
    // Sanity: with healthy feeds, flipping the posture doesn't change the fee.
    uint16 openFee = _fee(DEST, _msg(tokenA, 1e18));
    verifier.setRequireAllTokensPriced(true);
    assertEq(_fee(DEST, _msg(tokenA, 1e18)), openFee, "healthy feed: policy-agnostic");
  }

  // --- constant-fee policies (L-20) --------------------------------------------

  function _setConstantFeeBps0() internal {
    verifier.setFeeConfig(
      DEST, BpsFeeConfig({feeBps: 0, minFeeUSDCents: MIN_CENTS, capUSDCents: CAP_CENTS, enabled: true})
    );
  }

  function _setConstantFloorEqualsCap() internal {
    verifier.setFeeConfig(
      DEST, BpsFeeConfig({feeBps: FEE_BPS, minFeeUSDCents: MIN_CENTS, capUSDCents: MIN_CENTS, enabled: true})
    );
  }

  /// @dev No adapter may be asked for a value: the fee cannot depend on it.
  function _expectNoAdapterQueries() internal {
    vm.expectCall(address(adapterA), abi.encodeWithSelector(IPriceAdapter.getValueInUSDCents.selector), 0);
    vm.expectCall(address(adapterB), abi.encodeWithSelector(IPriceAdapter.getValueInUSDCents.selector), 0);
  }

  function test_getFee_zeroBps_returnsFloorWithoutQueryingAdapters() public {
    _setConstantFeeBps0();
    _expectNoAdapterQueries();
    assertEq(_fee(DEST, _msg2(tokenA, 1_000_000e18, tokenB, 1e18)), MIN_CENTS);
  }

  function test_getFee_floorEqualsCap_returnsItWithoutQueryingAdapters() public {
    _setConstantFloorEqualsCap();
    _expectNoAdapterQueries();
    assertEq(_fee(DEST, _msg2(tokenA, 1_000_000e18, tokenB, 1e18)), MIN_CENTS);
  }

  function test_getFee_zeroBps_strict_unpricedTokenDoesNotRevert() public {
    _setConstantFeeBps0();
    verifier.setRequireAllTokensPriced(true);
    assertEq(_fee(DEST, _msg2(tokenA, 1e18, tokenUnpriced, 5e18)), MIN_CENTS);
  }

  function test_getFee_floorEqualsCap_strict_brokenFeedDoesNotRevert() public {
    _setConstantFloorEqualsCap();
    verifier.setRequireAllTokensPriced(true);
    adapterA.setShouldRevert(true);
    assertEq(_fee(DEST, _msg(tokenA, 1e18)), MIN_CENTS);
  }

  function test_getFee_constantPolicy_dataOnlyStillReturnsFlatFee() public {
    // The data-only fallback comes first: a constant bps policy does not replace it.
    _setConstantFeeBps0();
    (uint16 fee, uint32 gas, uint32 payload) = verifier.getFee(DEST, _emptyMsg(), "", bytes4(0));
    assertEq(fee, FLAT_FEE);
    assertEq(gas, GAS);
    assertEq(payload, PAYLOAD);
  }

  function test_getFee_constantPolicy_keepsBaseGasAndPayload() public {
    _setConstantFeeBps0();
    // only gas and payload are under test here
    // forge-lint: disable-next-line(unused-return)
    (, uint32 gas, uint32 payload) = verifier.getFee(DEST, _msg(tokenA, 1e18), "", bytes4(0));
    assertEq(gas, GAS);
    assertEq(payload, PAYLOAD);
  }

  function test_getFee_valueBasedPolicy_strict_stillRevertsOnUnpriced() public {
    // Only constant policies skip pricing: a floor one cent below the cap still prices.
    verifier.setFeeConfig(
      DEST, BpsFeeConfig({feeBps: FEE_BPS, minFeeUSDCents: MIN_CENTS, capUSDCents: MIN_CENTS + 1, enabled: true})
    );
    verifier.setRequireAllTokensPriced(true);
    vm.expectRevert(abi.encodeWithSelector(BpsFeeCommitteeVerifier.UnpricedToken.selector, tokenUnpriced));
    // the expected revert is the assertion; the call returns no value
    // forge-lint: disable-next-line(unused-return)
    verifier.getFee(DEST, _msg(tokenUnpriced, 1e18), "", bytes4(0));
  }

  /// @dev The short-circuit returns exactly what the full computation would: the bps fee
  ///      of any value, clamped to [min, min], or 0 bps clamped up to the floor.
  function testFuzz_getFee_constantPolicy_matchesClampedFormula(
    uint16 feeBps,
    uint16 minFee,
    uint16 cap,
    uint128 amount,
    bool floorEqualsCap
  ) public {
    // casting to 'uint16' is safe because bound keeps each value within uint16
    // forge-lint: disable-next-line(unsafe-typecast)
    minFee = uint16(bound(minFee, 1, type(uint16).max));
    if (floorEqualsCap) {
      // forge-lint: disable-next-line(unsafe-typecast)
      feeBps = uint16(bound(feeBps, 0, 10_000));
      cap = minFee;
    } else {
      feeBps = 0;
      // forge-lint: disable-next-line(unsafe-typecast)
      cap = uint16(bound(cap, minFee, type(uint16).max));
    }
    verifier.setFeeConfig(DEST, BpsFeeConfig({feeBps: feeBps, minFeeUSDCents: minFee, capUSDCents: cap, enabled: true}));

    uint256 value = (uint256(amount) * 100_000) / 1e18; // adapterA: 100_000 cents per token
    // divides first on purpose: mirrors the contract, which applies bps to the adapter's cents
    // forge-lint: disable-next-line(divide-before-multiply)
    uint256 expected = (value * feeBps) / 10_000;
    if (expected < minFee) expected = minFee;
    if (expected > cap) expected = cap;

    assertEq(_fee(DEST, _msg(tokenA, amount)), expected);
  }
}
