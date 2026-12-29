// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ApplyBpsFeeConfig} from "../../script/configure/ApplyBpsFeeConfig.s.sol";
import {DriftCheck} from "../../script/governance/DriftCheck.s.sol";
import {BpsFeeCommitteeVerifier} from "../../src/bps/BpsFeeCommitteeVerifier.sol";
import {BpsFeeConfig} from "../../src/bps/BpsFeeConfig.sol";
import {BaseScript} from "../../src/lib/BaseScript.sol";
import {BpsConfigLib} from "../../src/lib/BpsConfigLib.sol";
import {Types} from "../../src/lib/Types.sol";
import {IPriceAdapter} from "../../src/price-adapters/IPriceAdapter.sol";
import {MockPriceAdapter} from "../mocks/MockPriceAdapter.sol";
import {CommitteeVerifier} from "@chainlink/contracts-ccip/contracts/ccvs/CommitteeVerifier.sol";
import {BaseVerifier} from "@chainlink/contracts-ccip/contracts/ccvs/components/BaseVerifier.sol";
import {IRouter} from "@chainlink/contracts-ccip/contracts/interfaces/IRouter.sol";
import {Test} from "forge-std/Test.sol";

/// @notice ApplyBpsFeeConfig's call builder and DriftCheck.checkBpsFees against a real
///         BpsFeeCommitteeVerifier owned by this test, with the remote chain config for
///         DEST already applied (the documented precondition).
contract ApplyBpsFeeConfigTest is Test {
  string internal constant ALIAS = "local_chain";
  bytes4 internal constant TAG = 0x00020001;
  bytes4 internal constant OTHER_TAG = 0x00010001;
  uint64 internal constant DEST = 2222;
  uint64 internal constant UNCONFIGURED_DEST = 3333;
  uint64 internal constant PAUSED_DEST = 4444;
  address internal constant ROUTER = address(0x9001);
  address internal constant TOKEN = address(0x7001);
  address internal constant OTHER_TOKEN = address(0x7002);

  ApplyBpsFeeConfig internal script;
  DriftCheck internal drift;
  BpsFeeCommitteeVerifier internal bps;
  CommitteeVerifier internal stock;
  MockPriceAdapter internal adapter;
  MockPriceAdapter internal otherAdapter;

  function setUp() public {
    string[] memory storageLocations = new string[](1);
    storageLocations[0] = "https://aggregator.example/ccv";
    bps = new BpsFeeCommitteeVerifier(
      CommitteeVerifier.DynamicConfig({feeAggregator: address(0xFEE), allowlistAdmin: address(this)}),
      storageLocations,
      address(0xdEaD),
      TAG
    );
    BaseVerifier.RemoteChainConfigArgs[] memory remote = new BaseVerifier.RemoteChainConfigArgs[](1);
    remote[0] = BaseVerifier.RemoteChainConfigArgs({
      router: IRouter(ROUTER),
      remoteChainSelector: DEST,
      allowlistEnabled: false,
      feeUSDCents: 50,
      gasForVerification: 200_000,
      payloadSizeBytes: 0
    });
    bps.applyRemoteChainConfigUpdates(remote);
    stock = new CommitteeVerifier(
      CommitteeVerifier.DynamicConfig({feeAggregator: address(0xFEE), allowlistAdmin: address(this)}),
      storageLocations,
      address(0xdEaD),
      TAG
    );

    adapter = new MockPriceAdapter(TOKEN, 400_000);
    otherAdapter = new MockPriceAdapter(OTHER_TOKEN, 100);
    script = new ApplyBpsFeeConfig();
    drift = new DriftCheck();
  }

  // ===========================================================================
  //  callsFor
  // ===========================================================================

  function test_callsFor_stagesAdaptersFeeAndStrictSwitchInOrder() public view {
    BaseScript.Call[] memory calls = _calls(_lanes(_fee(true, 5, 50, 5000)), true);

    assertEq(calls.length, 3, "adapters + one fee config + requireAllTokensPriced");
    // truncating to 'bytes4' is deliberate: a call's selector is its first four bytes
    // forge-lint: disable-start(unsafe-typecast)
    assertEq(bytes4(calls[0].data), BpsFeeCommitteeVerifier.setPriceAdapters.selector, "adapters first");
    assertEq(bytes4(calls[1].data), BpsFeeCommitteeVerifier.setFeeConfig.selector);
    assertEq(bytes4(calls[2].data), BpsFeeCommitteeVerifier.setRequireAllTokensPriced.selector, "strict switch last");
    // forge-lint: disable-end(unsafe-typecast)
    for (uint256 i = 0; i < calls.length; ++i) {
      assertEq(calls[i].to, address(bps));
    }
  }

  function test_callsFor_appliedCallsReachTheDeclaredState() public {
    BpsFeeConfig memory fee = _fee(true, 5, 50, 5000);
    _execute(_calls(_lanes(fee), true));

    assertEq(address(bps.getPriceAdapter(TOKEN)), address(adapter));
    assertEq(address(bps.getPriceAdapter(OTHER_TOKEN)), address(otherAdapter));
    assertTrue(BpsConfigLib.feeConfigEq(bps.getFeeConfig(DEST), fee));
    assertTrue(bps.requireAllTokensPriced());
  }

  function test_callsFor_rerunIsANoOp() public {
    BpsConfigLib.LaneBpsFee[] memory lanes = _lanes(_fee(true, 5, 50, 5000));
    _execute(_calls(lanes, true));
    assertEq(_calls(lanes, true).length, 0, "everything already current");
  }

  function test_callsFor_registersOnlyTheAdaptersNotYetCurrent() public {
    bps.setPriceAdapter(TOKEN, adapter);
    // the other return values are deliberately ignored
    // forge-lint: disable-next-line(unused-return)
    (address[] memory tokens,) = script.adaptersToRegister(_record("BpsFeeCommitteeVerifier"), address(bps), _priced());
    assertEq(tokens.length, 1);
    assertEq(tokens[0], OTHER_TOKEN);
  }

  /// @dev A newer adapter listed in pricedTokens re-points the verifier.
  function test_callsFor_repointsAReplacedAdapter() public {
    MockPriceAdapter old = new MockPriceAdapter(TOKEN, 1);
    bps.setPriceAdapter(TOKEN, old);
    // the other return values are deliberately ignored
    // forge-lint: disable-next-line(unused-return)
    (address[] memory tokens,) = script.adaptersToRegister(_record("BpsFeeCommitteeVerifier"), address(bps), _priced());
    assertEq(tokens.length, 2, "TOKEN points at the old adapter, so it is restaged");
  }

  /// @dev TOKEN's adapter is on the deployment record but the verifier entry does not
  ///      list TOKEN: the record never decides what is registered.
  function test_callsFor_doesNotRegisterARecordedAdapterTheEntryDoesNotList() public {
    bps.setPriceAdapter(OTHER_TOKEN, otherAdapter);
    assertEq(_record("BpsFeeCommitteeVerifier").priceAdapters.length, 2, "TOKEN is still recorded");

    BaseScript.Call[] memory calls = script.callsFor(
      _record("BpsFeeCommitteeVerifier"),
      address(bps),
      _priced(OTHER_TOKEN),
      new BpsConfigLib.LaneBpsFee[](0),
      ALIAS,
      TAG,
      false
    );
    assertEq(calls.length, 0, "nothing staged: the entry does not list TOKEN");
    assertEq(address(bps.getPriceAdapter(TOKEN)), address(0));
  }

  function test_callsFor_ignoresLanesFromAnotherChainOrTag() public view {
    BpsConfigLib.LaneBpsFee[] memory lanes = new BpsConfigLib.LaneBpsFee[](2);
    lanes[0] = _lane("other-chain", "zz-scratch-other", DEST, TAG, _fee(true, 5, 50, 5000));
    lanes[1] = _lane("other-tag", ALIAS, DEST, OTHER_TAG, _fee(true, 5, 50, 5000));
    BaseScript.Call[] memory calls = script.callsFor(
      _record("BpsFeeCommitteeVerifier"), address(bps), new BpsConfigLib.PricedToken[](0), lanes, ALIAS, TAG, false
    );
    assertEq(calls.length, 0);
  }

  /// @dev Absent bpsFeeConfig means disabled; a disabled policy needs no remote config.
  function test_callsFor_disablesAPolicyTheLaneNoLongerDeclares() public {
    _execute(_calls(_lanes(_fee(true, 5, 50, 5000)), false));
    BaseScript.Call[] memory calls = _calls(_lanes(_fee(false, 0, 0, 0)), false);
    assertEq(calls.length, 1);
    _execute(calls);
    assertFalse(bps.getFeeConfig(DEST).enabled);
  }

  function test_callsFor_rejectsAnEnabledPolicyBeforeApplyRemoteConfig() public {
    BpsConfigLib.LaneBpsFee[] memory lanes = new BpsConfigLib.LaneBpsFee[](1);
    lanes[0] = _lane("no-remote", ALIAS, UNCONFIGURED_DEST, TAG, _fee(true, 5, 50, 5000));
    vm.expectRevert(
      bytes(
        "ApplyBpsFeeConfig: lane no-remote enables a bps fee, but the verifier has no remote chain config for its destination - run make apply-remote-config CHAIN=local_chain TAG=0x00020001 first (and execute it)"
      )
    );
    // the expected revert is the assertion; the call returns no value
    // forge-lint: disable-next-item(unused-return)
    script.callsFor(
      _record("BpsFeeCommitteeVerifier"), address(bps), new BpsConfigLib.PricedToken[](0), lanes, ALIAS, TAG, false
    );
  }

  /// @dev One paused lane and one active lane on the same verifier: every call is staged
  ///      and accepted, and drift is clean afterwards.
  function test_callsFor_stagesAPausedLaneWithItsActiveSibling() public {
    _applyPausedRemote();
    BpsConfigLib.LaneBpsFee[] memory lanes = _pausedAndActiveLanes();
    BaseScript.Call[] memory calls = _calls(lanes, true);
    assertEq(calls.length, 4, "adapters + two fee configs + requireAllTokensPriced");

    _execute(calls);
    assertTrue(BpsConfigLib.feeConfigEq(bps.getFeeConfig(PAUSED_DEST), lanes[0].fee), "paused lane");
    assertTrue(BpsConfigLib.feeConfigEq(bps.getFeeConfig(DEST), lanes[1].fee), "active lane");
    assertEq(drift.checkBpsFees(_record("BpsFeeCommitteeVerifier"), lanes, _policies(true)), 0);
  }

  /// @dev A paused lane whose policy is already current stages nothing and does not stop
  ///      its sibling's update.
  function test_callsFor_unchangedPausedLaneDoesNotBlockItsSibling() public {
    _applyPausedRemote();
    BpsConfigLib.LaneBpsFee[] memory lanes = _pausedAndActiveLanes();
    _execute(_calls(lanes, true));

    lanes[1].fee.feeBps = 9;
    BaseScript.Call[] memory calls = _calls(lanes, true);
    assertEq(calls.length, 1, "only the active lane changed");
    assertEq(calls[0].data, abi.encodeCall(BpsFeeCommitteeVerifier.setFeeConfig, (DEST, lanes[1].fee)));
  }

  function test_callsFor_rejectsOutOfBoundsPolicy() public {
    vm.expectRevert(bytes("ApplyBpsFeeConfig: lane lane bpsFeeConfig: feeBps must be <= 10000 (100%)"));
    // the expected revert is the assertion; the call returns no value
    // forge-lint: disable-next-item(unused-return)
    script.callsFor(
      _record("BpsFeeCommitteeVerifier"),
      address(bps),
      new BpsConfigLib.PricedToken[](0),
      _lanes(_fee(true, 10_001, 1, 1)),
      ALIAS,
      TAG,
      false
    );
  }

  /// @dev The record lists the adapter for TOKEN, but the adapter itself prices OTHER_TOKEN.
  function test_callsFor_rejectsAnAdapterPricingAnotherToken() public {
    MockPriceAdapter mispriced = new MockPriceAdapter(OTHER_TOKEN, 1);
    vm.expectRevert(
      bytes(
        string.concat(
          "ApplyBpsFeeConfig: declared adapter ",
          vm.toString(address(mispriced)),
          " prices ",
          vm.toString(OTHER_TOKEN),
          ", not its declared token ",
          vm.toString(TOKEN)
        )
      )
    );
    // the expected revert is the assertion; the call returns no value
    // forge-lint: disable-next-item(unused-return)
    script.adaptersToRegister(
      _recordWith(TOKEN, address(mispriced)), address(bps), _pricedBy(TOKEN, address(mispriced))
    );
  }

  function test_callsFor_rejectsACodelessAdapter() public {
    address codeless = address(0xC0DE1E55);
    vm.expectRevert(
      bytes(
        string.concat(
          "BaseScript: no code at price adapter ", vm.toString(codeless), " - wrong --rpc-url, or none passed?"
        )
      )
    );
    // the expected revert is the assertion; the call returns no value
    // forge-lint: disable-next-line(unused-return)
    script.adaptersToRegister(_recordWith(TOKEN, codeless), address(bps), _pricedBy(TOKEN, codeless));
  }

  // ===========================================================================
  //  callsFor: each pricedTokens adapter address must be in the deployment record
  // ===========================================================================

  function test_callsFor_rejectsAnUnrecordedAdapter() public {
    MockPriceAdapter unrecorded = new MockPriceAdapter(TOKEN, 1);
    vm.expectRevert(bytes(_notRecorded(address(unrecorded), TOKEN)));
    // the expected revert is the assertion; the call returns no value
    // forge-lint: disable-next-item(unused-return)
    script.callsFor(
      _record("BpsFeeCommitteeVerifier"),
      address(bps),
      _pricedBy(TOKEN, address(unrecorded)),
      _lanes(_fee(true, 5, 50, 5000)),
      ALIAS,
      TAG,
      true
    );
  }

  /// @dev otherAdapter is on the record, for OTHER_TOKEN.
  function test_callsFor_rejectsAnAdapterRecordedForAnotherToken() public {
    vm.expectRevert(bytes(_notRecorded(address(otherAdapter), TOKEN)));
    // the expected revert is the assertion; the call returns no value
    // forge-lint: disable-next-item(unused-return)
    script.callsFor(
      _record("BpsFeeCommitteeVerifier"),
      address(bps),
      _pricedBy(TOKEN, address(otherAdapter)),
      _lanes(_fee(true, 5, 50, 5000)),
      ALIAS,
      TAG,
      true
    );
  }

  /// @dev The record lists `adapter` and then a later one for TOKEN; the entry names the
  ///      earlier one and that is the one staged.
  function test_callsFor_acceptsAnOlderRecordedAdapter() public {
    MockPriceAdapter newer = new MockPriceAdapter(TOKEN, 2);
    Types.Deployment memory record = _recordWith(TOKEN, address(newer));

    (address[] memory tokens, IPriceAdapter[] memory toRegister) =
      script.adaptersToRegister(record, address(bps), _priced(TOKEN));
    assertEq(tokens.length, 1);
    assertEq(tokens[0], TOKEN);
    assertEq(address(toRegister[0]), address(adapter), "the older adapter, as listed");

    _execute(script.callsFor(record, address(bps), _priced(TOKEN), new BpsConfigLib.LaneBpsFee[](0), ALIAS, TAG, false));
    assertEq(address(bps.getPriceAdapter(TOKEN)), address(adapter));
  }

  /// @dev The point of feeConfigError: it accepts exactly what setFeeConfig accepts, so
  ///      validate-config and the script reject a policy before a batch would revert.
  function testFuzz_feeConfigError_matchesTheContract(
    bool enabled,
    uint16 feeBps,
    uint16 minFee,
    uint16 cap
  ) public {
    BpsFeeConfig memory fee = _fee(enabled, feeBps, minFee, cap);
    bool acceptedOffChain = bytes(BpsConfigLib.feeConfigError(fee)).length == 0;
    (bool acceptedOnChain,) = address(bps).call(abi.encodeCall(BpsFeeCommitteeVerifier.setFeeConfig, (DEST, fee)));
    assertEq(acceptedOffChain, acceptedOnChain);
  }

  // ===========================================================================
  //  DriftCheck.checkBpsFees
  // ===========================================================================

  function test_drift_cleanAfterApplying() public {
    BpsConfigLib.LaneBpsFee[] memory lanes = _lanes(_fee(true, 5, 50, 5000));
    _execute(_calls(lanes, true));
    assertEq(drift.checkBpsFees(_record("BpsFeeCommitteeVerifier"), lanes, _policies(true)), 0);
  }

  function test_drift_beforeApplying_countsEachSetting() public view {
    // two unregistered adapters + one fee config + requireAllTokensPriced
    assertEq(
      drift.checkBpsFees(_record("BpsFeeCommitteeVerifier"), _lanes(_fee(true, 5, 50, 5000)), _policies(true)), 4
    );
  }

  function test_drift_feeConfigField() public {
    BpsConfigLib.LaneBpsFee[] memory lanes = _lanes(_fee(true, 5, 50, 5000));
    _execute(_calls(lanes, false));
    lanes[0].fee.capUSDCents = 6000;
    assertEq(drift.checkBpsFees(_record("BpsFeeCommitteeVerifier"), lanes, _policies(false)), 1);
  }

  function test_drift_adapterPointsElsewhere() public {
    BpsConfigLib.LaneBpsFee[] memory lanes = _lanes(_fee(false, 0, 0, 0));
    _execute(_calls(lanes, false));
    bps.setPriceAdapter(TOKEN, new MockPriceAdapter(TOKEN, 1));
    assertEq(drift.checkBpsFees(_record("BpsFeeCommitteeVerifier"), lanes, _policies(false)), 1);
  }

  /// @dev TOKEN is deleted from pricedTokens but its adapter is still registered: the
  ///      unregister has not landed yet.
  function test_drift_unlistedTokenStillRegistered() public {
    BpsConfigLib.LaneBpsFee[] memory lanes = _lanes(_fee(true, 5, 50, 5000));
    _execute(_calls(lanes, true));
    assertEq(drift.checkBpsFees(_record("BpsFeeCommitteeVerifier"), lanes, _policies(true, _priced(OTHER_TOKEN))), 1);
  }

  /// @dev The record still lists TOKEN's adapter after it is unregistered; that is not drift.
  function test_drift_unlistedTokenUnregisteredIsClean() public {
    BpsConfigLib.LaneBpsFee[] memory lanes = _lanes(_fee(true, 5, 50, 5000));
    _execute(_calls(lanes, false));
    bps.setPriceAdapter(TOKEN, IPriceAdapter(address(0)));
    assertEq(drift.checkBpsFees(_record("BpsFeeCommitteeVerifier"), lanes, _policies(false, _priced(OTHER_TOKEN))), 0);
  }

  /// @dev The record lists two adapters for TOKEN; the unlisted token is compared once.
  function test_drift_tokenRecordedTwiceIsComparedOnce() public {
    BpsConfigLib.LaneBpsFee[] memory lanes = _lanes(_fee(false, 0, 0, 0));
    _execute(_calls(lanes, false));
    Types.Deployment memory record = _record("BpsFeeCommitteeVerifier");
    Types.PriceAdapterDeployment memory second;
    second.addr = address(0xB1);
    second.args.token = TOKEN;
    record.priceAdapters[1] = second;
    assertEq(drift.checkBpsFees(record, lanes, _policies(false, _priced(OTHER_TOKEN))), 1);
  }

  /// @dev The record lists two adapters for TOKEN and the entry names the earlier one: the
  ///      address compared is the entry's.
  function test_drift_listedOlderRecordedAdapterIsCompared() public {
    Types.Deployment memory record = _recordWith(TOKEN, address(new MockPriceAdapter(TOKEN, 2)));
    BpsConfigLib.LaneBpsFee[] memory lanes = _lanes(_fee(false, 0, 0, 0));
    assertEq(drift.checkBpsFees(record, lanes, _policies(false)), 2, "neither adapter registered yet");
    _execute(script.callsFor(record, address(bps), _priced(), lanes, ALIAS, TAG, false));
    assertEq(drift.checkBpsFees(record, lanes, _policies(false)), 0);
    assertEq(address(bps.getPriceAdapter(TOKEN)), address(adapter));
  }

  function test_drift_requireAllTokensPriced() public {
    BpsConfigLib.LaneBpsFee[] memory lanes = _lanes(_fee(false, 0, 0, 0));
    _execute(_calls(lanes, false));
    assertEq(drift.checkBpsFees(_record("BpsFeeCommitteeVerifier"), lanes, _policies(true)), 1);
  }

  /// @dev A policy enabled on-chain that the lane no longer declares is drift.
  function test_drift_onChainPolicyNoLaneDeclares() public {
    _execute(_calls(_lanes(_fee(true, 5, 50, 5000)), false));
    assertEq(drift.checkBpsFees(_record("BpsFeeCommitteeVerifier"), _lanes(_fee(false, 0, 0, 0)), _policies(false)), 1);
  }

  /// @dev The standard path: a stock verifier with no bps declarations is never read.
  function test_drift_stockVerifierWithoutBpsSettingsIsSkipped() public view {
    assertEq(
      drift.checkBpsFees(
        _record("CommitteeVerifier"), _lanes(_fee(false, 0, 0, 0)), _policies(false, new BpsConfigLib.PricedToken[](0))
      ),
      0
    );
  }

  function test_drift_bpsSettingsDeclaredForAStockVerifier() public view {
    // requireAllTokensPriced + pricedTokens + one lane's bpsFeeConfig
    assertEq(drift.checkBpsFees(_record("CommitteeVerifier"), _lanes(_fee(true, 5, 50, 5000)), _policies(true)), 3);
  }

  /// @dev A bps verifier recorded as stock: the label is one drift, and its live settings
  ///      are still compared, so a fee policy no lane declares is reported.
  function test_drift_bpsVerifierRecordedAsStock_comparesItsLiveSettings() public {
    _execute(_calls(_lanes(_fee(true, 5, 50, 5000)), false));
    Types.Deployment memory deployment = _recordAt("CommitteeVerifier", address(bps));

    assertEq(
      drift.checkBpsFees(deployment, _lanes(_fee(false, 0, 0, 0)), _policies(false)),
      2,
      "the label plus the undeclared live fee policy"
    );
  }

  function test_drift_bpsVerifierRecordedAsStock_labelIsOneDrift() public {
    BpsConfigLib.LaneBpsFee[] memory lanes = _lanes(_fee(true, 5, 50, 5000));
    _execute(_calls(lanes, true));

    assertEq(drift.checkBpsFees(_recordAt("CommitteeVerifier", address(bps)), lanes, _policies(true)), 1);
  }

  function test_drift_stockVerifierRecordedAsBps_labelIsOneDrift() public view {
    Types.Deployment memory deployment = _recordAt("BpsFeeCommitteeVerifier", address(stock));
    assertEq(
      drift.checkBpsFees(deployment, _lanes(_fee(false, 0, 0, 0)), _policies(false, new BpsConfigLib.PricedToken[](0))),
      1
    );
  }

  /// @dev A codeless verifier is reported by checkReachability; the verifiers after it are
  ///      still checked.
  function test_drift_codelessVerifierIsSkippedAndTheRestAreChecked() public view {
    Types.Deployment memory deployment = _record("BpsFeeCommitteeVerifier");
    Types.VerifierDeployment memory live = deployment.verifiers[0];
    deployment.verifiers = new Types.VerifierDeployment[](2);
    deployment.verifiers[0].versionTag = OTHER_TAG;
    deployment.verifiers[0].addr = address(0xC0DE1E55);
    deployment.verifiers[0].contractName = "BpsFeeCommitteeVerifier";
    deployment.verifiers[1] = live;

    // two unregistered adapters + one fee config + requireAllTokensPriced, on the live one
    assertEq(drift.checkBpsFees(deployment, _lanes(_fee(true, 5, 50, 5000)), _policies(true)), 4);
  }

  /// @dev A name other than the stock or bps one is classified by the chain, not reported.
  function test_drift_otherNameOnABpsVerifierIsNotDrift() public {
    BpsConfigLib.LaneBpsFee[] memory lanes = _lanes(_fee(true, 5, 50, 5000));
    _execute(_calls(lanes, true));

    assertEq(drift.checkBpsFees(_recordAt("CustomBpsVerifier", address(bps)), lanes, _policies(true)), 0);
  }

  // ===========================================================================
  //  helpers
  // ===========================================================================

  function _fee(
    bool enabled,
    uint16 feeBps,
    uint16 minFee,
    uint16 cap
  ) internal pure returns (BpsFeeConfig memory) {
    return BpsFeeConfig({enabled: enabled, feeBps: feeBps, minFeeUSDCents: minFee, capUSDCents: cap});
  }

  function _lane(
    string memory name,
    string memory sourceAlias,
    uint64 dest,
    bytes4 tag,
    BpsFeeConfig memory fee
  ) internal pure returns (BpsConfigLib.LaneBpsFee memory) {
    return
      BpsConfigLib.LaneBpsFee({laneName: name, sourceAlias: sourceAlias, destSelector: dest, versionTag: tag, fee: fee});
  }

  function _lanes(
    BpsFeeConfig memory fee
  ) internal pure returns (BpsConfigLib.LaneBpsFee[] memory lanes) {
    lanes = new BpsConfigLib.LaneBpsFee[](1);
    lanes[0] = _lane("lane", ALIAS, DEST, TAG, fee);
  }

  /// @dev A remote chain config for PAUSED_DEST with a zero router.
  function _applyPausedRemote() internal {
    BaseVerifier.RemoteChainConfigArgs[] memory remote = new BaseVerifier.RemoteChainConfigArgs[](1);
    remote[0] = BaseVerifier.RemoteChainConfigArgs({
      router: IRouter(address(0)),
      remoteChainSelector: PAUSED_DEST,
      allowlistEnabled: false,
      feeUSDCents: 50,
      gasForVerification: 200_000,
      payloadSizeBytes: 0
    });
    bps.applyRemoteChainConfigUpdates(remote);
  }

  function _pausedAndActiveLanes() internal pure returns (BpsConfigLib.LaneBpsFee[] memory lanes) {
    lanes = new BpsConfigLib.LaneBpsFee[](2);
    lanes[0] = _lane("paused", ALIAS, PAUSED_DEST, TAG, _fee(true, 8, 50, 5000));
    lanes[1] = _lane("active", ALIAS, DEST, TAG, _fee(true, 5, 50, 5000));
  }

  function _adapters() internal view returns (Types.PriceAdapterDeployment[] memory adapters) {
    adapters = new Types.PriceAdapterDeployment[](2);
    adapters[0].addr = address(adapter);
    adapters[0].args.token = TOKEN;
    adapters[1].addr = address(otherAdapter);
    adapters[1].args.token = OTHER_TOKEN;
  }

  function _priced() internal view returns (BpsConfigLib.PricedToken[] memory priced) {
    priced = new BpsConfigLib.PricedToken[](2);
    priced[0] = BpsConfigLib.PricedToken({token: TOKEN, adapter: address(adapter)});
    priced[1] = BpsConfigLib.PricedToken({token: OTHER_TOKEN, adapter: address(otherAdapter)});
  }

  function _priced(
    address token
  ) internal view returns (BpsConfigLib.PricedToken[] memory priced) {
    priced = new BpsConfigLib.PricedToken[](1);
    priced[0] =
      BpsConfigLib.PricedToken({token: token, adapter: token == TOKEN ? address(adapter) : address(otherAdapter)});
  }

  function _pricedBy(
    address token,
    address pricedBy
  ) internal pure returns (BpsConfigLib.PricedToken[] memory priced) {
    priced = new BpsConfigLib.PricedToken[](1);
    priced[0] = BpsConfigLib.PricedToken({token: token, adapter: pricedBy});
  }

  /// @dev The revert both validate-config and apply-bps-config give for `pricedBy`.
  function _notRecorded(
    address pricedBy,
    address token
  ) internal pure returns (string memory) {
    return string.concat(
      "BpsConfigLib: pricedTokens adapter ",
      vm.toString(pricedBy),
      " is not recorded for token ",
      vm.toString(token),
      " in config/deployments/local_chain.json priceAdapters[] - list an adapter make deploy-price-adapter recorded for that token"
    );
  }

  function _policies(
    bool requireAll
  ) internal view returns (BpsConfigLib.VerifierBpsPolicy[] memory) {
    return _policies(requireAll, _priced());
  }

  function _policies(
    bool requireAll,
    BpsConfigLib.PricedToken[] memory priced
  ) internal pure returns (BpsConfigLib.VerifierBpsPolicy[] memory policies) {
    policies = new BpsConfigLib.VerifierBpsPolicy[](1);
    policies[0] =
      BpsConfigLib.VerifierBpsPolicy({versionTag: TAG, requireAllTokensPriced: requireAll, pricedTokens: priced});
  }

  /// @dev The record points at the deployed verifier of the kind it names.
  function _record(
    string memory contractName
  ) internal view returns (Types.Deployment memory) {
    bool isBps = keccak256(bytes(contractName)) == keccak256("BpsFeeCommitteeVerifier");
    return _recordAt(contractName, isBps ? address(bps) : address(stock));
  }

  function _recordAt(
    string memory contractName,
    address addr
  ) internal view returns (Types.Deployment memory deployment) {
    deployment.aliasName = ALIAS;
    deployment.verifiers = new Types.VerifierDeployment[](1);
    deployment.verifiers[0].versionTag = TAG;
    deployment.verifiers[0].addr = addr;
    deployment.verifiers[0].contractName = contractName;
    deployment.priceAdapters = _adapters();
  }

  /// @dev The bps record with one more adapter appended, recorded for `token`.
  function _recordWith(
    address token,
    address appended
  ) internal view returns (Types.Deployment memory deployment) {
    deployment = _record("BpsFeeCommitteeVerifier");
    Types.PriceAdapterDeployment[] memory adapters = new Types.PriceAdapterDeployment[](3);
    adapters[0] = deployment.priceAdapters[0];
    adapters[1] = deployment.priceAdapters[1];
    adapters[2].addr = appended;
    adapters[2].args.token = token;
    deployment.priceAdapters = adapters;
  }

  function _calls(
    BpsConfigLib.LaneBpsFee[] memory lanes,
    bool requireAll
  ) internal view returns (BaseScript.Call[] memory) {
    return script.callsFor(_record("BpsFeeCommitteeVerifier"), address(bps), _priced(), lanes, ALIAS, TAG, requireAll);
  }

  /// @dev msg.sender is this test, the verifier's owner.
  function _execute(
    BaseScript.Call[] memory calls
  ) internal {
    for (uint256 i = 0; i < calls.length; ++i) {
      (bool ok, bytes memory ret) = calls[i].to.call(calls[i].data);
      assertTrue(ok, string(ret));
    }
  }
}
