// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {LaneParityCheck} from "../../script/governance/LaneParityCheck.s.sol";
import {BpsFeeCommitteeVerifier} from "../../src/bps/BpsFeeCommitteeVerifier.sol";
import {BpsFeeConfig} from "../../src/bps/BpsFeeConfig.sol";
import {BpsConfigLib} from "../../src/lib/BpsConfigLib.sol";
import {Types} from "../../src/lib/Types.sol";
import {MockPriceAdapter} from "../mocks/MockPriceAdapter.sol";
import {CommitteeVerifierSetup} from "./CommitteeVerifierSetup.t.sol";
import {CommitteeVerifier} from "@chainlink/contracts-ccip/contracts/ccvs/CommitteeVerifier.sol";
import {VersionedVerifierResolver} from "@chainlink/contracts-ccip/contracts/ccvs/VersionedVerifierResolver.sol";
import {BaseVerifier} from "@chainlink/contracts-ccip/contracts/ccvs/components/BaseVerifier.sol";
import {
  SignatureQuorumValidator
} from "@chainlink/contracts-ccip/contracts/ccvs/components/SignatureQuorumValidator.sol";
import {IRouter} from "@chainlink/contracts-ccip/contracts/interfaces/IRouter.sol";

/// @title LaneParityCheckTest
/// @notice Cross-chain lane invariants. Tier 1 (`checkConfigParity`) is pure and fully
///         covered here. Tier 2 uses ONE local chain playing both roles: the fixture is
///         wired as source-of-itself and dest-of-itself, which exercises the same reads
///         `run()` performs after each `createSelectFork` without needing two RPCs.
/// @dev What this suite is really protecting: every failure below passes `DriftCheck` on
///      BOTH chains, because each side matches its own config. Only the pairwise
///      comparison catches them.
contract LaneParityCheckTest is CommitteeVerifierSetup {
  LaneParityCheck internal script;

  string internal constant SOURCE_ALIAS = "src_chain";
  string internal constant DEST_ALIAS = "dst_chain";
  uint64 internal constant SOURCE_SELECTOR = 1111;
  uint64 internal constant DEST_SELECTOR = 2222;

  address internal constant ROUTER = address(0x9001);
  address internal constant SENDER = address(0x5E1);
  address internal constant TOKEN = address(0x7001);
  uint16 internal constant FEE_USD_CENTS = 25;
  uint32 internal constant GAS_FOR_VERIFICATION = 200_000;
  uint16 internal constant PAYLOAD_SIZE_BYTES = 96;
  uint8 internal constant THRESHOLD = 2;

  address[] internal signers;

  function setUp() public virtual override {
    super.setUp();
    script = new LaneParityCheck();

    signers.push(address(0xA1));
    signers.push(address(0xA2));
    signers.push(address(0xA3));

    // Source side of the lane: outbound impl keyed by DEST selector + remote chain config.
    VersionedVerifierResolver.OutboundImplementationArgs[] memory outbound =
      new VersionedVerifierResolver.OutboundImplementationArgs[](1);
    outbound[0] = VersionedVerifierResolver.OutboundImplementationArgs({
      destChainSelector: DEST_SELECTOR, verifier: address(verifier)
    });
    resolver.applyOutboundImplementationUpdates(outbound);

    BaseVerifier.RemoteChainConfigArgs[] memory remotes = new BaseVerifier.RemoteChainConfigArgs[](1);
    remotes[0] = BaseVerifier.RemoteChainConfigArgs({
      router: IRouter(ROUTER),
      remoteChainSelector: DEST_SELECTOR,
      allowlistEnabled: false,
      feeUSDCents: FEE_USD_CENTS,
      gasForVerification: GAS_FOR_VERIFICATION,
      payloadSizeBytes: PAYLOAD_SIZE_BYTES
    });
    verifier.applyRemoteChainConfigUpdates(remotes);

    // Dest side: inbound impl keyed by the lane's versionTag + signer set
    // keyed by SOURCE selector.
    VersionedVerifierResolver.InboundImplementationArgs[] memory inbound =
      new VersionedVerifierResolver.InboundImplementationArgs[](1);
    inbound[0] =
      VersionedVerifierResolver.InboundImplementationArgs({version: VERSION_TAG, verifier: address(verifier)});
    resolver.applyInboundImplementationUpdates(inbound);

    SignatureQuorumValidator.SignatureConfig[] memory sigConfigs = new SignatureQuorumValidator.SignatureConfig[](1);
    sigConfigs[0] = SignatureQuorumValidator.SignatureConfig({
      sourceChainSelector: SOURCE_SELECTOR, threshold: THRESHOLD, signers: signers
    });
    verifier.applySignatureConfigs(new uint64[](0), sigConfigs);
  }

  // ===========================================================================
  //  TIER 1 — config parity (pure, no chain)
  // ===========================================================================

  function test_configParity_cleanLane() public view {
    assertEq(script.checkConfigParity(_lane(), _srcChain(), _dstChain(), _dep(), _dep()), 0, "clean lane");
  }

  /// @dev The headline invariant, re-keyed to lanes: the lane's verifier must be
  ///      deployed on BOTH endpoints, or every message reverts `InvalidCCVVersion` on
  ///      arrival while `DriftCheck` passes on both sides.
  function test_configParity_laneTagMissingOnDest() public view {
    Types.Deployment memory destDeployment = _dep();
    destDeployment.verifiers[0].versionTag = VERSION_TAG_V2; // dest only has another versionTag
    assertEq(
      script.checkConfigParity(_lane(), _srcChain(), _dstChain(), _dep(), destDeployment),
      1,
      "dest lacks the lane's verifier"
    );
  }

  /// @dev Tags are per lane: with per-lane tags,
  ///      a lane may pin a DIFFERENT versionTag than other lanes on the same pair, as
  ///      long as both endpoints record it.
  function test_configParity_lanePinnedToSecondVerifierPasses() public {
    _deploySecondVerifier();
    Types.Deployment memory deployment = _dep();
    deployment.verifiers = new Types.VerifierDeployment[](2);
    deployment.verifiers[0].versionTag = VERSION_TAG;
    deployment.verifiers[0].addr = address(verifier);
    deployment.verifiers[1].versionTag = VERSION_TAG_V2;
    deployment.verifiers[1].addr = address(verifierV2);
    Types.LaneConfig memory lane = _lane();
    lane.versionTag = VERSION_TAG_V2;
    assertEq(
      script.checkConfigParity(lane, _srcChain(), _dstChain(), deployment, deployment),
      0,
      "a lane on the second verifier is valid parity"
    );
  }

  /// @dev Apps hardcode one resolver address in `requiredCCVs`; divergence forces
  ///      per-chain integrator config.
  function test_configParity_resolverAddressDivergence() public view {
    Types.Deployment memory destDeployment = _dep();
    destDeployment.resolver = address(0xDEAD);
    assertEq(
      script.checkConfigParity(_lane(), _srcChain(), _dstChain(), _dep(), destDeployment), 1, "resolver divergence"
    );
  }

  /// @dev Same address on both chains means the same salt went in; a differing record
  ///      says one deploy used another salt.
  function test_configParity_recordedResolverSaltDivergence() public view {
    Types.Deployment memory destDeployment = _dep();
    destDeployment.resolverParams.salt = bytes32(uint256(999));
    assertEq(script.checkConfigParity(_lane(), _srcChain(), _dstChain(), _dep(), destDeployment), 1, "salt divergence");
  }

  /// @dev A stale lane selector registers the outbound impl under a key no message ever
  ///      arrives with. Invisible to any single-chain check.
  function test_configParity_laneSelectorDisagreesWithChainConfig() public view {
    Types.LaneConfig memory lane = _lane();
    lane.dest.chainSelector = 9999;
    assertEq(script.checkConfigParity(lane, _srcChain(), _dstChain(), _dep(), _dep()), 1, "dest selector mismatch");
  }

  function test_configParity_sourceSelectorDisagreesWithChainConfig() public view {
    Types.LaneConfig memory lane = _lane();
    lane.source.chainSelector = 8888;
    assertEq(script.checkConfigParity(lane, _srcChain(), _dstChain(), _dep(), _dep()), 1, "source selector mismatch");
  }

  function test_configParity_zeroGasForVerification() public view {
    Types.LaneConfig memory lane = _lane();
    lane.remote.gasForVerification = 0;
    assertEq(script.checkConfigParity(lane, _srcChain(), _dstChain(), _dep(), _dep()), 1, "zero gas is unconfigurable");
  }

  /// @dev router == 0 is the deliberate outbound kill switch — a valid state, reported
  ///      as a NOTE. It must not fail CI for a lane an operator intentionally paused.
  function test_configParity_zeroRouterIsPausedNotMismatch() public view {
    Types.LaneConfig memory lane = _lane();
    lane.remote.router = address(0);
    assertEq(script.checkConfigParity(lane, _srcChain(), _dstChain(), _dep(), _dep()), 0, "paused lane is not drift");
  }

  /// @dev An explicit router other than the source chain's: drift and the source leg
  ///      both compare it with itself, and every send reverts CallerIsNotARampOnRouter.
  function test_configParity_explicitRouterIsNotTheSourceChainRouter() public view {
    Types.LaneConfig memory lane = _lane();
    lane.remote.router = address(0xBAD);
    assertEq(script.checkConfigParity(lane, _srcChain(), _dstChain(), _dep(), _dep()), 1, "stale or foreign router");
  }

  /// @dev The dest chain's router is the likeliest wrong value: the lane file names that chain.
  function test_configParity_destChainRouterOnTheLane() public view {
    Types.ChainConfig memory destChain = _dstChain();
    destChain.router = address(0xD0D);
    Types.LaneConfig memory lane = _lane();
    lane.remote.router = destChain.router;
    assertEq(script.checkConfigParity(lane, _srcChain(), destChain, _dep(), _dep()), 1, "dest router on the lane");
  }

  function test_configParity_missingDeploymentRecords() public view {
    Types.Deployment memory empty;
    // dest verifier + dest resolver unrecorded, plus the resolver-address comparison.
    assertEq(script.checkConfigParity(_lane(), _srcChain(), _dstChain(), _dep(), empty), 3, "each gap counted");
  }

  function test_deploymentRecords_noRecordOnEitherChainIsPreDeploy() public view {
    Types.Deployment memory empty;
    assertEq(script.checkDeploymentRecords(_lane(), empty, empty, false, false), 0, "pre-deploy is not drift");
  }

  function test_deploymentRecords_bothRecordedComparesBoth() public view {
    Types.Deployment memory destDeployment = _dep();
    destDeployment.resolverParams.salt = bytes32(uint256(999));
    assertEq(script.checkDeploymentRecords(_lane(), _dep(), destDeployment, true, true), 1, "salt divergence");
  }

  /// @dev The source is deployed and its record covers the lane; the dest record does not
  ///      exist (never deployed, or saved under another name).
  function test_deploymentRecords_destRecordMissing() public view {
    Types.Deployment memory empty;
    assertEq(script.checkDeploymentRecords(_lane(), _dep(), empty, true, false), 1, "missing dest record");
  }

  /// @dev The recorded side is still checked for the lane: here it records another tag.
  function test_deploymentRecords_sourceRecordMissingAndDestLacksTheLaneTag() public view {
    Types.Deployment memory empty;
    Types.Deployment memory destDeployment = _dep();
    destDeployment.verifiers[0].versionTag = VERSION_TAG_V2;
    assertEq(
      script.checkDeploymentRecords(_lane(), empty, destDeployment, false, true),
      2,
      "missing source record + dest lacks the lane's verifier"
    );
  }

  function test_configParity_countsEveryMismatchInOnePass() public view {
    Types.Deployment memory destDeployment = _dep();
    destDeployment.verifiers[0].versionTag = VERSION_TAG_V2; // lane's verifier missing on dest
    destDeployment.resolverParams.salt = bytes32(uint256(999));

    Types.LaneConfig memory lane = _lane();
    lane.remote.gasForVerification = 0;

    assertEq(script.checkConfigParity(lane, _srcChain(), _dstChain(), _dep(), destDeployment), 3, "no short-circuit");
  }

  // ===========================================================================
  //  TIER 2 — on-chain, source side
  // ===========================================================================

  function test_sourceSide_clean() public view {
    assertEq(_checkSource(_lane(), _dep()), 0, "source side wired");
  }

  function test_sourceSide_missingOutboundImplementation() public view {
    Types.LaneConfig memory lane = _lane();
    lane.dest.chainSelector = 7777; // never registered
    // Missing outbound impl, plus the unconfigured remote chain config reads back zeroed.
    assertGt(_checkSource(lane, _dep()), 1, "unregistered dest is multiple mismatches");
  }

  function test_sourceSide_routerMismatch() public view {
    Types.LaneConfig memory lane = _lane();
    lane.remote.router = address(0xBAD);
    assertEq(_checkSource(lane, _dep()), 1, "router mismatch");
  }

  /// @dev A record that files the v2 verifier under the lane's v1 tag, with the outbound map
  ///      agreeing with the record: only the verifier's own tag shows the mismatch.
  function test_sourceSide_recordedVerifierReportsAnotherTag() public {
    _deploySecondVerifier();
    BaseVerifier.RemoteChainConfigArgs[] memory remotes = new BaseVerifier.RemoteChainConfigArgs[](1);
    remotes[0] = BaseVerifier.RemoteChainConfigArgs({
      router: IRouter(ROUTER),
      remoteChainSelector: DEST_SELECTOR,
      allowlistEnabled: false,
      feeUSDCents: FEE_USD_CENTS,
      gasForVerification: GAS_FOR_VERIFICATION,
      payloadSizeBytes: PAYLOAD_SIZE_BYTES
    });
    verifierV2.applyRemoteChainConfigUpdates(remotes);
    VersionedVerifierResolver.OutboundImplementationArgs[] memory outbound =
      new VersionedVerifierResolver.OutboundImplementationArgs[](1);
    outbound[0] = VersionedVerifierResolver.OutboundImplementationArgs({
      destChainSelector: DEST_SELECTOR, verifier: address(verifierV2)
    });
    resolver.applyOutboundImplementationUpdates(outbound);

    Types.Deployment memory deployment = _dep();
    deployment.verifiers[0].addr = address(verifierV2);
    assertEq(_checkSource(_lane(), deployment), 1, "verifier tag differs from the lane tag");
  }

  /// @dev Direction check: the signer set is NOT a source-side concern. It is not a lane
  ///      field either, so this side is handed no committee to be wrong about.
  function test_sourceSide_ignoresSignatureConfig() public view {
    Types.LaneCommittee memory entry = _entry();
    entry.committee.threshold = 99;
    entry.committee.signers = new address[](0);
    assertEq(_checkSource(entry.lane, _dep()), 0, "signatures are a dest-side concern");
  }

  function test_sourceSide_allowlistDeclaredButNotApplied() public view {
    Types.LaneConfig memory lane = _lane();
    lane.allowlist.allowlistEnabled = true;
    lane.allowlist.allowedSenders = new address[](1);
    lane.allowlist.allowedSenders[0] = SENDER;
    assertEq(_checkSource(lane, _dep()), 2, "allowlistEnabled + allowedSenders");
  }

  function test_sourceSide_allowlistApplied() public {
    Types.LaneConfig memory lane = _lane();
    lane.allowlist.allowlistEnabled = true;
    lane.allowlist.allowedSenders = new address[](1);
    lane.allowlist.allowedSenders[0] = SENDER;
    _applyAllowlist(true, lane.allowlist.allowedSenders, new address[](0));
    assertEq(_checkSource(lane, _dep()), 0, "allowlist matches");
  }

  /// @dev A sender the lane file removed but the chain still allows.
  function test_sourceSide_removedSenderStillAllowed() public {
    address[] memory onChain = new address[](2);
    onChain[0] = SENDER;
    onChain[1] = address(0x5E2);
    _applyAllowlist(true, onChain, new address[](0));
    Types.LaneConfig memory lane = _lane();
    lane.allowlist.allowlistEnabled = true;
    lane.allowlist.allowedSenders = new address[](1);
    lane.allowlist.allowedSenders[0] = SENDER;
    assertEq(_checkSource(lane, _dep()), 1, "sender set");
  }

  /// @dev The lane declares a bps policy on a stock verifier: it can never be applied.
  function test_sourceSide_bpsFeeDeclaredOnAStockVerifier() public view {
    assertEq(
      script.checkSourceSide(_lane(), _dep(), _fee(true, 5, 50, 5000), _policies(false)),
      1,
      "bps settings on a stock verifier"
    );
  }

  /// @dev apply-remote-config ran, apply-bps-config did not: the fee policy, the strict
  ///      switch and the declared adapter are each reported.
  function test_sourceSide_bpsSettingsNotApplied() public {
    Types.Deployment memory deployment = _useBpsVerifier();
    assertEq(
      script.checkSourceSide(_lane(), deployment, _fee(true, 5, 50, 5000), _policies(true, deployment)),
      3,
      "fee config + requireAllTokensPriced + price adapter"
    );
  }

  function test_sourceSide_bpsSettingsApplied() public {
    Types.Deployment memory deployment = _useBpsVerifier();
    BpsFeeCommitteeVerifier bps = BpsFeeCommitteeVerifier(deployment.verifiers[0].addr);
    bps.setFeeConfig(DEST_SELECTOR, _fee(true, 5, 50, 5000));
    bps.setRequireAllTokensPriced(true);
    bps.setPriceAdapter(TOKEN, MockPriceAdapter(deployment.priceAdapters[0].addr));
    assertEq(
      script.checkSourceSide(_lane(), deployment, _fee(true, 5, 50, 5000), _policies(true, deployment)),
      0,
      "bps settings match"
    );
  }

  /// @dev Only the lane's own fee config is read: another destination's policy on the same
  ///      verifier is not this lane's concern.
  function test_sourceSide_bpsIgnoresOtherDestinations() public {
    Types.Deployment memory deployment = _useBpsVerifier();
    BpsFeeCommitteeVerifier bps = BpsFeeCommitteeVerifier(deployment.verifiers[0].addr);
    bps.setPriceAdapter(TOKEN, MockPriceAdapter(deployment.priceAdapters[0].addr));
    BaseVerifier.RemoteChainConfigArgs[] memory remotes = new BaseVerifier.RemoteChainConfigArgs[](1);
    remotes[0] = _remote(4444);
    bps.applyRemoteChainConfigUpdates(remotes);
    bps.setFeeConfig(4444, _fee(true, 5, 50, 5000));
    assertEq(
      script.checkSourceSide(_lane(), deployment, _noFee(), _policies(false, deployment)), 0, "other lane's fee ignored"
    );
  }

  // ===========================================================================
  //  TIER 2 — on-chain, dest side
  // ===========================================================================

  function test_destSide_clean() public view {
    assertEq(script.checkDestSide(_entry(), VERSION_TAG, _dep()), 0, "dest side wired");
  }

  /// @dev A verifier recorded on the dest but never registered on its resolver's
  ///      inbound map: one miss for the inbound lookup, one for the unset signer set on
  ///      that verifier. In-flight messages tagged with it would not verify.
  function test_destSide_recordedTagNotRegisteredInbound() public {
    _deploySecondVerifier();
    Types.Deployment memory deployment = _dep();
    deployment.verifiers = new Types.VerifierDeployment[](2);
    deployment.verifiers[0].versionTag = VERSION_TAG;
    deployment.verifiers[0].addr = address(verifier);
    deployment.verifiers[1].versionTag = VERSION_TAG_V2;
    deployment.verifiers[1].addr = address(verifierV2);
    assertEq(script.checkDestSide(_entry(), VERSION_TAG_V2, deployment), 2, "unregistered verifier");
  }

  /// @dev A tag the dest deployment does not record at all cannot be checked on-chain;
  ///      it reverts with the deploy-first message (tier 1 flags it as a mismatch).
  function test_destSide_unrecordedTagReverts() public {
    vm.expectRevert("ConfigLib: no verifier with versionTag 0x00010002 recorded for  - deploy that verifier first");
    // called for its expected revert; the return is irrelevant
    // forge-lint: disable-next-line(unused-return)
    script.checkDestSide(_entry(), VERSION_TAG_V2, _dep());
  }

  function test_destSide_unsetSignatureConfig() public view {
    Types.LaneCommittee memory entry = _entry();
    entry.lane.source.chainSelector = 4444; // no signer set for this source
    assertEq(script.checkDestSide(entry, VERSION_TAG, _dep()), 1, "unset signer set is one clear mismatch");
  }

  function test_destSide_thresholdMismatch() public view {
    Types.LaneCommittee memory entry = _entry();
    entry.committee.threshold = THRESHOLD + 1;
    assertEq(script.checkDestSide(entry, VERSION_TAG, _dep()), 1, "threshold mismatch");
  }

  function test_destSide_signerSetMismatch() public view {
    Types.LaneCommittee memory entry = _entry();
    entry.committee.signers[0] = address(0xBAD);
    assertEq(script.checkDestSide(entry, VERSION_TAG, _dep()), 1, "signer set mismatch");
  }

  function test_destSide_signerOrderIsIrrelevant() public view {
    Types.LaneCommittee memory entry = _entry();
    address[] memory reversed = new address[](3);
    reversed[0] = signers[2];
    reversed[1] = signers[1];
    reversed[2] = signers[0];
    entry.committee.signers = reversed;
    assertEq(script.checkDestSide(entry, VERSION_TAG, _dep()), 0, "EnumerableSet order carries no meaning");
  }

  /// @dev Direction check, mirror of the source-side one: the remote chain config is not
  ///      a dest-side concern.
  function test_destSide_ignoresRemoteChainConfig() public view {
    Types.LaneCommittee memory entry = _entry();
    entry.lane.remote.router = address(0xBAD);
    entry.lane.remote.gasForVerification = 1;
    assertEq(script.checkDestSide(entry, VERSION_TAG, _dep()), 0, "remote config is a source-side concern");
  }

  // ===========================================================================
  //  reachability is a setup error, never a mismatch
  // ===========================================================================

  function test_sourceSide_unreachableReverts() public {
    Types.Deployment memory deployment = _dep();
    deployment.verifiers[0].addr = address(0xC0DE1E55);
    vm.expectRevert("LaneParityCheck: no code at source verifier (wrong RPC?)");
    // called for its expected revert; the return is irrelevant
    // forge-lint: disable-next-line(unused-return)
    _checkSource(_lane(), deployment);
  }

  function test_destSide_unreachableReverts() public {
    Types.Deployment memory deployment = _dep();
    deployment.resolver = address(0xC0DE1E55);
    vm.expectRevert("LaneParityCheck: no code at dest resolver (wrong RPC?)");
    // called for its expected revert; the return is irrelevant
    // forge-lint: disable-next-line(unused-return)
    script.checkDestSide(_entry(), VERSION_TAG, deployment);
  }

  // ===========================================================================
  //  lane selector vs chain file, from disk
  //  (committed fixture config/operator/lanes/zz-scratch-lane-selector-mismatch.json:
  //   its dest selector is not the one in config/chains/zz-scratch-lane-dest.json)
  // ===========================================================================

  string internal constant MISMATCHED_LANE = "zz-scratch-lane-selector-mismatch";

  function test_runConfig_selectorMismatchIsAMismatch() public {
    vm.expectRevert(abi.encodeWithSelector(LaneParityCheck.ParityMismatch.selector, 1));
    script.runConfig(MISMATCHED_LANE);
  }

  function test_runSource_selectorMismatchIsAMismatch() public {
    vm.expectRevert(abi.encodeWithSelector(LaneParityCheck.ParityMismatch.selector, 1));
    script.runSource(MISMATCHED_LANE);
  }

  function test_runDest_selectorMismatchIsAMismatch() public {
    vm.expectRevert(abi.encodeWithSelector(LaneParityCheck.ParityMismatch.selector, 1));
    script.runDest(MISMATCHED_LANE);
  }

  // ===========================================================================
  //  fixtures
  // ===========================================================================

  /// @dev The source leg with no bps settings declared, as for a stock verifier.
  function _checkSource(
    Types.LaneConfig memory lane,
    Types.Deployment memory deployment
  ) internal view returns (uint256) {
    return script.checkSourceSide(lane, deployment, _noFee(), _policies(false));
  }

  function _noFee() internal pure returns (BpsFeeConfig memory) {
    return _fee(false, 0, 0, 0);
  }

  function _fee(
    bool enabled,
    uint16 feeBps,
    uint16 minFee,
    uint16 cap
  ) internal pure returns (BpsFeeConfig memory) {
    return BpsFeeConfig({enabled: enabled, feeBps: feeBps, minFeeUSDCents: minFee, capUSDCents: cap});
  }

  function _policies(
    bool requireAll
  ) internal pure returns (BpsConfigLib.VerifierBpsPolicy[] memory policies) {
    policies = new BpsConfigLib.VerifierBpsPolicy[](1);
    policies[0].versionTag = VERSION_TAG;
    policies[0].requireAllTokensPriced = requireAll;
  }

  /// @dev `_policies` that also declares `deployment`'s first price adapter in `pricedTokens`.
  function _policies(
    bool requireAll,
    Types.Deployment memory deployment
  ) internal pure returns (BpsConfigLib.VerifierBpsPolicy[] memory policies) {
    policies = _policies(requireAll);
    policies[0].pricedTokens = new BpsConfigLib.PricedToken[](1);
    policies[0].pricedTokens[0] = BpsConfigLib.PricedToken({token: TOKEN, adapter: deployment.priceAdapters[0].addr});
  }

  function _remote(
    uint64 destSelector
  ) internal pure returns (BaseVerifier.RemoteChainConfigArgs memory) {
    return BaseVerifier.RemoteChainConfigArgs({
      router: IRouter(ROUTER),
      remoteChainSelector: destSelector,
      allowlistEnabled: false,
      feeUSDCents: FEE_USD_CENTS,
      gasForVerification: GAS_FOR_VERIFICATION,
      payloadSizeBytes: PAYLOAD_SIZE_BYTES
    });
  }

  function _applyAllowlist(
    bool enabled,
    address[] memory added,
    address[] memory removed
  ) internal {
    BaseVerifier.AllowlistConfigArgs[] memory args = new BaseVerifier.AllowlistConfigArgs[](1);
    args[0] = BaseVerifier.AllowlistConfigArgs({
      destChainSelector: DEST_SELECTOR,
      allowlistEnabled: enabled,
      addedAllowlistedSenders: added,
      removedAllowlistedSenders: removed
    });
    verifier.applyAllowlistUpdates(args);
  }

  /// @dev A BpsFeeCommitteeVerifier for the lane's tag, with the remote chain config applied
  ///      and registered as the outbound implementation, and one recorded price adapter.
  function _useBpsVerifier() internal returns (Types.Deployment memory deployment) {
    string[] memory storageLocations = new string[](1);
    storageLocations[0] = "https://aggregator.example/ccv";
    BpsFeeCommitteeVerifier bps = new BpsFeeCommitteeVerifier(
      CommitteeVerifier.DynamicConfig({feeAggregator: FEE_AGGREGATOR, allowlistAdmin: address(this)}),
      storageLocations,
      RMN,
      VERSION_TAG
    );
    BaseVerifier.RemoteChainConfigArgs[] memory remotes = new BaseVerifier.RemoteChainConfigArgs[](1);
    remotes[0] = _remote(DEST_SELECTOR);
    bps.applyRemoteChainConfigUpdates(remotes);
    VersionedVerifierResolver.OutboundImplementationArgs[] memory outbound =
      new VersionedVerifierResolver.OutboundImplementationArgs[](1);
    outbound[0] =
      VersionedVerifierResolver.OutboundImplementationArgs({destChainSelector: DEST_SELECTOR, verifier: address(bps)});
    resolver.applyOutboundImplementationUpdates(outbound);

    deployment = _dep();
    deployment.verifiers[0].addr = address(bps);
    deployment.verifiers[0].contractName = BpsConfigLib.BPS_VERIFIER_CONTRACT;
    deployment.priceAdapters = new Types.PriceAdapterDeployment[](1);
    deployment.priceAdapters[0].addr = address(new MockPriceAdapter(TOKEN, 400_000));
    deployment.priceAdapters[0].args.token = TOKEN;
  }

  /// @dev The committee is declared on the SOURCE chain, not in the lane file, so the
  ///      dest-side check takes the pair.
  function _entry() internal view returns (Types.LaneCommittee memory entry) {
    entry.lane = _lane();
    entry.committee.threshold = THRESHOLD;
    entry.committee.signers = signers;
  }

  function _lane() internal pure returns (Types.LaneConfig memory lane) {
    lane.name = "src_to_dst";
    lane.source = Types.LaneEndpoint({aliasName: SOURCE_ALIAS, chainSelector: SOURCE_SELECTOR});
    lane.dest = Types.LaneEndpoint({aliasName: DEST_ALIAS, chainSelector: DEST_SELECTOR});
    lane.versionTag = VERSION_TAG;
    lane.remote = Types.RemoteChainConfig({
      router: ROUTER,
      feeUSDCents: FEE_USD_CENTS,
      gasForVerification: GAS_FOR_VERIFICATION,
      payloadSizeBytes: PAYLOAD_SIZE_BYTES
    });
  }

  function _srcChain() internal pure returns (Types.ChainConfig memory chainConfig) {
    chainConfig.aliasName = SOURCE_ALIAS;
    chainConfig.chainSelector = SOURCE_SELECTOR;
    chainConfig.router = ROUTER;
  }

  function _dstChain() internal pure returns (Types.ChainConfig memory chainConfig) {
    chainConfig.aliasName = DEST_ALIAS;
    chainConfig.chainSelector = DEST_SELECTOR;
  }

  /// @dev One local deployment stands in for both sides — which is also the correct
  ///      expectation for the resolver-address parity check.
  function _dep() internal view returns (Types.Deployment memory deployment) {
    deployment.factory = address(factory);
    deployment.resolver = address(resolver);
    deployment.resolverParams.salt = RESOLVER_SALT;
    deployment.verifiers = _verifiersOf(address(verifier));
  }
}
