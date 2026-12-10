// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {RemovePriceAdapter} from "../../script/configure/RemovePriceAdapter.s.sol";
import {BpsFeeCommitteeVerifier} from "../../src/bps/BpsFeeCommitteeVerifier.sol";
import {BaseScript} from "../../src/lib/BaseScript.sol";
import {BpsConfigLib} from "../../src/lib/BpsConfigLib.sol";
import {IPriceAdapter} from "../../src/price-adapters/IPriceAdapter.sol";
import {MockPriceAdapter} from "../mocks/MockPriceAdapter.sol";
import {CommitteeVerifier} from "@chainlink/contracts-ccip/contracts/ccvs/CommitteeVerifier.sol";
import {Test} from "forge-std/Test.sol";

/// @notice RemovePriceAdapter's call builder and config-first rule against two real
///         BpsFeeCommitteeVerifiers (owned by this test).
contract RemovePriceAdapterTest is Test {
  string internal constant ALIAS = "local_chain";
  bytes4 internal constant TAG = 0x00020001;
  bytes4 internal constant TAG_2 = 0x00020002;
  address internal constant TOKEN = address(0x7001);
  address internal constant OTHER_TOKEN = address(0x7002);

  RemovePriceAdapter internal script;
  BpsFeeCommitteeVerifier internal bps;
  BpsFeeCommitteeVerifier internal bps2;
  MockPriceAdapter internal adapter;
  MockPriceAdapter internal otherAdapter;

  function setUp() public {
    script = new RemovePriceAdapter();
    bps = new BpsFeeCommitteeVerifier(_dynamicConfig(), _locations(), address(0xdEaD), TAG);
    bps2 = new BpsFeeCommitteeVerifier(_dynamicConfig(), _locations(), address(0xdEaD), TAG_2);
    adapter = new MockPriceAdapter(TOKEN, 400_000);
    otherAdapter = new MockPriceAdapter(OTHER_TOKEN, 100);

    // As apply-bps-config leaves two verifiers that both price both tokens.
    bps.setPriceAdapter(TOKEN, adapter);
    bps.setPriceAdapter(OTHER_TOKEN, otherAdapter);
    bps2.setPriceAdapter(TOKEN, adapter);
    bps2.setPriceAdapter(OTHER_TOKEN, otherAdapter);
  }

  // ===========================================================================
  //  callsFor
  // ===========================================================================

  function test_callsFor_unregistersOnThatVerifier() public view {
    BaseScript.Call[] memory calls = script.callsFor(address(bps), TOKEN, false);

    assertEq(calls.length, 1);
    assertEq(calls[0].to, address(bps));
    assertEq(calls[0].data, abi.encodeCall(BpsFeeCommitteeVerifier.setPriceAdapter, (TOKEN, IPriceAdapter(address(0)))));
  }

  function test_callsFor_appliedCallUnregistersOnlyThatTokenOnThatVerifier() public {
    _execute(script.callsFor(address(bps), TOKEN, false));

    assertEq(address(bps.getPriceAdapter(TOKEN)), address(0));
    assertEq(address(bps.getPriceAdapter(OTHER_TOKEN)), address(otherAdapter), "other tokens untouched");
    assertEq(address(bps2.getPriceAdapter(TOKEN)), address(adapter), "other verifiers untouched");
    assertEq(script.callsFor(address(bps), TOKEN, false).length, 0, "re-run stages nothing");
  }

  function test_callsFor_refusesUnderRequireAllTokensPriced() public {
    bps.setRequireAllTokensPriced(true);
    vm.expectRevert(
      bytes(
        string.concat(
          "RemovePriceAdapter: the verifier has requireAllTokensPriced on - unregistering ",
          vm.toString(TOKEN),
          " makes getFee revert for every message carrying it; set ALLOW_UNPRICED=true to proceed anyway"
        )
      )
    );
    // the expected revert is the assertion; the call returns no value
    // forge-lint: disable-next-line(unused-return)
    script.callsFor(address(bps), TOKEN, false);
  }

  function test_callsFor_allowUnpricedOverridesTheRefusal() public {
    bps.setRequireAllTokensPriced(true);
    assertEq(script.callsFor(address(bps), TOKEN, true).length, 1);
  }

  /// @dev Nothing to unregister means nothing to refuse, even under strict pricing.
  function test_callsFor_strictVerifierWithoutTheTokenIsFine() public {
    bps.setPriceAdapter(TOKEN, IPriceAdapter(address(0)));
    bps.setRequireAllTokensPriced(true);
    assertEq(script.callsFor(address(bps), TOKEN, false).length, 0);
  }

  // ===========================================================================
  //  config first
  // ===========================================================================

  function test_requireUndeclared_refusesWhileListed() public {
    vm.expectRevert(
      bytes(
        string.concat(
          "RemovePriceAdapter: config/operator/chains/local_chain.json still lists token ",
          vm.toString(TOKEN),
          " in pricedTokens of verifier 0x00020001 - delete it first (config is the intent this script applies)"
        )
      )
    );
    script.requireUndeclared(_policies(TOKEN, OTHER_TOKEN), ALIAS, TAG, TOKEN);
  }

  function test_requireUndeclared_passesOnceDeleted() public view {
    script.requireUndeclared(_policies(OTHER_TOKEN, OTHER_TOKEN), ALIAS, TAG, TOKEN);
  }

  /// @dev Another verifier still pricing the token does not block this one.
  function test_requireUndeclared_ignoresOtherVerifiers() public view {
    script.requireUndeclared(_policies(OTHER_TOKEN, TOKEN), ALIAS, TAG, TOKEN);
  }

  // ===========================================================================
  //  helpers
  // ===========================================================================

  /// @dev One priced token per verifier entry: `first` under TAG, `second` under TAG_2.
  function _policies(
    address first,
    address second
  ) internal pure returns (BpsConfigLib.VerifierBpsPolicy[] memory policies) {
    policies = new BpsConfigLib.VerifierBpsPolicy[](2);
    policies[0].versionTag = TAG;
    policies[0].pricedTokens = new BpsConfigLib.PricedToken[](1);
    policies[0].pricedTokens[0] = BpsConfigLib.PricedToken({token: first, adapter: address(0xA1)});
    policies[1].versionTag = TAG_2;
    policies[1].pricedTokens = new BpsConfigLib.PricedToken[](1);
    policies[1].pricedTokens[0] = BpsConfigLib.PricedToken({token: second, adapter: address(0xA2)});
  }

  function _execute(
    BaseScript.Call[] memory calls
  ) internal {
    for (uint256 i = 0; i < calls.length; ++i) {
      (bool ok,) = calls[i].to.call(calls[i].data);
      assertTrue(ok, "staged call reverted");
    }
  }

  function _dynamicConfig() internal view returns (CommitteeVerifier.DynamicConfig memory) {
    return CommitteeVerifier.DynamicConfig({feeAggregator: address(0xFEE), allowlistAdmin: address(this)});
  }

  function _locations() internal pure returns (string[] memory locations) {
    locations = new string[](1);
    locations[0] = "https://aggregator.example/ccv";
  }
}
