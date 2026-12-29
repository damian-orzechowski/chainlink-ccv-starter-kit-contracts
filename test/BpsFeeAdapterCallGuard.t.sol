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

import {MisbehavingPriceAdapter} from "./mocks/MisbehavingPriceAdapter.sol";
import {MockERC20} from "./mocks/MockERC20.sol";

/// @notice getFee against adapters that return a huge value, return fewer than
///         32 bytes, have no code, return extra bytes, or burn all their gas.
contract BpsFeeAdapterCallGuardTest is Test {
  BpsFeeCommitteeVerifier internal verifier;

  MisbehavingPriceAdapter internal adapterA;
  MisbehavingPriceAdapter internal adapterB;

  address internal tokenA;
  address internal tokenB;

  uint64 internal constant DEST = 1;

  uint16 internal constant FEE_BPS = 5;
  uint16 internal constant MIN_CENTS = 10;
  uint16 internal constant CAP_CENTS = 1000;

  /// @notice 100_000 cents at 5 bps -> 50 cents, between the floor and the cap.
  uint256 internal constant HEALTHY_VALUE = 100_000;
  uint16 internal constant HEALTHY_FEE = 50;

  function setUp() public {
    tokenA = address(new MockERC20("Token A", "TKA"));
    tokenB = address(new MockERC20("Token B", "TKB"));
    CommitteeVerifier.DynamicConfig memory dc =
      CommitteeVerifier.DynamicConfig({feeAggregator: makeAddr("agg"), allowlistAdmin: makeAddr("allowlistAdmin")});
    verifier = new BpsFeeCommitteeVerifier(dc, new string[](0), makeAddr("rmn"), bytes4(uint32(1)));

    BaseVerifier.RemoteChainConfigArgs[] memory args = new BaseVerifier.RemoteChainConfigArgs[](1);
    args[0] = BaseVerifier.RemoteChainConfigArgs({
      router: IRouter(makeAddr("router")),
      remoteChainSelector: DEST,
      allowlistEnabled: false,
      feeUSDCents: 25,
      gasForVerification: 90_000,
      payloadSizeBytes: 256
    });
    verifier.applyRemoteChainConfigUpdates(args);
    verifier.setFeeConfig(
      DEST, BpsFeeConfig({feeBps: FEE_BPS, minFeeUSDCents: MIN_CENTS, capUSDCents: CAP_CENTS, enabled: true})
    );

    adapterA = new MisbehavingPriceAdapter(tokenA);
    adapterB = new MisbehavingPriceAdapter(tokenB);
    adapterA.setValue(HEALTHY_VALUE);
    adapterB.setValue(HEALTHY_VALUE);
    verifier.setPriceAdapter(tokenA, IPriceAdapter(address(adapterA)));
    verifier.setPriceAdapter(tokenB, IPriceAdapter(address(adapterB)));
  }

  // --- helpers ---------------------------------------------------------------

  function _msg(
    address token
  ) internal pure returns (Client.EVM2AnyMessage memory m) {
    m.tokenAmounts = new Client.EVMTokenAmount[](1);
    m.tokenAmounts[0] = Client.EVMTokenAmount({token: token, amount: 1e18});
  }

  function _msg2() internal view returns (Client.EVM2AnyMessage memory m) {
    m.tokenAmounts = new Client.EVMTokenAmount[](2);
    m.tokenAmounts[0] = Client.EVMTokenAmount({token: tokenA, amount: 1e18});
    m.tokenAmounts[1] = Client.EVMTokenAmount({token: tokenB, amount: 1e18});
  }

  function _fee(
    Client.EVM2AnyMessage memory m
  ) internal view returns (uint16 feeUSDCents) {
    // the other return values are deliberately ignored
    // forge-lint: disable-next-line(unused-return)
    (feeUSDCents,,) = verifier.getFee(DEST, m, "", bytes4(0));
  }

  // --- huge values -----------------------------------------------------------

  function test_hugeValue_failOpen_chargesCap() public {
    adapterA.setValue(type(uint256).max);
    assertEq(_fee(_msg(tokenA)), CAP_CENTS);
  }

  function test_hugeValue_failClosed_chargesCap() public {
    verifier.setRequireAllTokensPriced(true);
    adapterA.setValue(type(uint256).max);
    assertEq(_fee(_msg(tokenA)), CAP_CENTS);
  }

  function test_sumAboveMaxValue_failOpen_chargesCap() public {
    adapterA.setValue(type(uint256).max);
    adapterB.setValue(type(uint256).max);
    assertEq(_fee(_msg2()), CAP_CENTS);
  }

  function test_sumAboveMaxValue_failClosed_chargesCap() public {
    verifier.setRequireAllTokensPriced(true);
    adapterA.setValue(type(uint256).max);
    adapterB.setValue(type(uint256).max);
    assertEq(_fee(_msg2()), CAP_CENTS);
  }

  function testFuzz_anyValue_matchesClampedBpsFee(
    uint256 value
  ) public {
    adapterA.setValue(value);
    uint256 expected = value >= verifier.MAX_VALUE_USD_CENTS() ? CAP_CENTS : (value * FEE_BPS) / 10_000;
    if (expected < MIN_CENTS) expected = MIN_CENTS;
    if (expected > CAP_CENTS) expected = CAP_CENTS;
    assertEq(_fee(_msg(tokenA)), expected);
  }

  // --- return data -----------------------------------------------------------

  function test_shortReturn_failOpen_valuesZero() public {
    adapterA.setShortReturn(31);
    assertEq(_fee(_msg(tokenA)), MIN_CENTS);
  }

  function test_emptyReturn_failOpen_valuesZero() public {
    adapterA.setShortReturn(0);
    assertEq(_fee(_msg(tokenA)), MIN_CENTS);
  }

  function test_noCode_failOpen_valuesZero() public {
    vm.etch(address(adapterA), "");
    assertEq(_fee(_msg(tokenA)), MIN_CENTS);
  }

  function test_shortReturn_failOpen_stillPricesOtherToken() public {
    adapterA.setShortReturn(31);
    assertEq(_fee(_msg2()), HEALTHY_FEE);
  }

  function test_longReturn_failOpen_readsFirstWord() public {
    adapterA.setLongReturn(HEALTHY_VALUE, 64);
    assertEq(_fee(_msg(tokenA)), HEALTHY_FEE);
    adapterA.setLongReturn(HEALTHY_VALUE, 100_000);
    assertEq(_fee(_msg(tokenA)), HEALTHY_FEE);
  }

  function test_shortReturn_failClosed_reverts() public {
    verifier.setRequireAllTokensPriced(true);
    adapterA.setShortReturn(31);
    vm.expectRevert();
    _fee(_msg(tokenA));
  }

  // --- gas -------------------------------------------------------------------

  function test_burnGas_failOpen_valuesZeroWithinGasLimit() public {
    adapterA.setBurnGas();
    Client.EVM2AnyMessage memory m = _msg(tokenA);
    uint256 gasBefore = gasleft();
    // the other return values are deliberately ignored
    // forge-lint: disable-next-line(unused-return)
    (uint16 fee,,) = verifier.getFee{gas: 10_000_000}(DEST, m, "", bytes4(0));
    uint256 gasUsed = gasBefore - gasleft();
    assertEq(fee, MIN_CENTS);
    assertGt(gasUsed, verifier.ADAPTER_GAS_LIMIT(), "adapter used its gas");
    assertLt(gasUsed, verifier.ADAPTER_GAS_LIMIT() + 100_000, "getFee kept the rest");
  }

  function test_burnGas_failOpen_stillPricesOtherToken() public {
    adapterA.setBurnGas();
    assertEq(_fee(_msg2()), HEALTHY_FEE);
  }

  function test_burnGas_failClosed_reverts() public {
    verifier.setRequireAllTokensPriced(true);
    adapterA.setBurnGas();
    Client.EVM2AnyMessage memory m = _msg(tokenA);
    vm.expectRevert();
    // the expected revert is the assertion; the call returns no value
    // forge-lint: disable-next-line(unused-return)
    verifier.getFee{gas: 1_000_000}(DEST, m, "", bytes4(0));
  }
}
