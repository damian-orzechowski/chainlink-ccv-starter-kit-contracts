// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {DriftCheck} from "../../script/governance/DriftCheck.s.sol";
import {BpsConfigLib} from "../../src/lib/BpsConfigLib.sol";
import {Types} from "../../src/lib/Types.sol";
import {CommitteeVerifierSetup} from "./CommitteeVerifierSetup.t.sol";
import {VersionedVerifierResolver} from "@chainlink/contracts-ccip/contracts/ccvs/VersionedVerifierResolver.sol";
import {BaseVerifier} from "@chainlink/contracts-ccip/contracts/ccvs/components/BaseVerifier.sol";
import {
  SignatureQuorumValidator
} from "@chainlink/contracts-ccip/contracts/ccvs/components/SignatureQuorumValidator.sol";
import {IRouter} from "@chainlink/contracts-ccip/contracts/interfaces/IRouter.sol";

/// @title DriftCheckTest
/// @notice Exercises the full-config comparison against the real
///         audited contracts, wired to a known-good state in `setUp`, then perturbs
///         ONE dimension per test.
/// @dev Everything goes through `checkAll` / the per-area seams rather than `run()`,
///      which reads `config/` from disk. That keeps the assertions on the comparison
///      logic instead of on fixture files, and matches the seam pattern the configure
///      scripts already use.
contract DriftCheckTest is CommitteeVerifierSetup {
  DriftCheck internal script;

  string internal constant ALIAS = "local_chain";
  string internal constant REMOTE_ALIAS = "remote_chain";
  uint64 internal constant LOCAL_SELECTOR = 1111;
  uint64 internal constant REMOTE_SELECTOR = 2222;
  /// @dev A selector the fixture verifier holds no config for.
  uint64 internal constant UNCONFIGURED_SELECTOR = 9999;

  address internal constant ROUTER = address(0x9001);
  /// @dev An ARMProxy other than the one every fixture verifier was constructed with.
  address internal constant ROTATED_RMN = address(0xB0B);
  address internal constant RESOLVER_FEE_AGGREGATOR = address(0xFEE2);
  uint16 internal constant FEE_USD_CENTS = 25;
  uint32 internal constant GAS_FOR_VERIFICATION = 200_000;
  uint16 internal constant PAYLOAD_SIZE_BYTES = 96;
  uint8 internal constant THRESHOLD = 2;
  string internal constant STORAGE_LOCATION = "https://aggregator.example/ccv";

  address[] internal signers;

  function setUp() public virtual override {
    super.setUp();
    script = new DriftCheck();

    signers.push(address(0xA1));
    signers.push(address(0xA2));
    signers.push(address(0xA3));

    // ---- wire the live contracts to match the config the helpers below build ----

    // Inbound leg (this chain is the DEST of remote_chain -> local_chain).
    SignatureQuorumValidator.SignatureConfig[] memory sigConfigs = new SignatureQuorumValidator.SignatureConfig[](1);
    sigConfigs[0] = SignatureQuorumValidator.SignatureConfig({
      sourceChainSelector: REMOTE_SELECTOR, threshold: THRESHOLD, signers: signers
    });
    verifier.applySignatureConfigs(new uint64[](0), sigConfigs);

    // Outbound leg (this chain is the SOURCE of local_chain -> remote_chain).
    BaseVerifier.RemoteChainConfigArgs[] memory remotes = new BaseVerifier.RemoteChainConfigArgs[](1);
    remotes[0] = BaseVerifier.RemoteChainConfigArgs({
      router: IRouter(ROUTER),
      remoteChainSelector: REMOTE_SELECTOR,
      allowlistEnabled: false,
      feeUSDCents: FEE_USD_CENTS,
      gasForVerification: GAS_FOR_VERIFICATION,
      payloadSizeBytes: PAYLOAD_SIZE_BYTES
    });
    verifier.applyRemoteChainConfigUpdates(remotes);

    // Resolver: inbound keyed by this chain's versionTag, outbound keyed by dest selector.
    VersionedVerifierResolver.InboundImplementationArgs[] memory inbound =
      new VersionedVerifierResolver.InboundImplementationArgs[](1);
    inbound[0] =
      VersionedVerifierResolver.InboundImplementationArgs({version: VERSION_TAG, verifier: address(verifier)});
    resolver.applyInboundImplementationUpdates(inbound);

    VersionedVerifierResolver.OutboundImplementationArgs[] memory outbound =
      new VersionedVerifierResolver.OutboundImplementationArgs[](1);
    outbound[0] = VersionedVerifierResolver.OutboundImplementationArgs({
      destChainSelector: REMOTE_SELECTOR, verifier: address(verifier)
    });
    resolver.applyOutboundImplementationUpdates(outbound);

    resolver.setFeeAggregator(RESOLVER_FEE_AGGREGATOR);
  }

  // ===========================================================================
  //  clean baseline
  // ===========================================================================

  function test_clean_reportsNoDrift() public view {
    assertEq(script.checkAll(_deployment(), _chain(), _roles(), _lanes()), 0, "clean state must report no drift");
  }

  // ===========================================================================
  //  roles
  // ===========================================================================

  function test_drift_verifierOwner() public view {
    Types.OperatorConfig memory operator = _roles();
    operator.verifiers[0].roles.owner = address(0xBAD);
    assertEq(script.checkRoles(_deployment(), operator), 1, "verifier owner mismatch");
  }

  function test_drift_resolverOwner() public view {
    Types.OperatorConfig memory operator = _roles();
    operator.resolver.roles.owner = address(0xBAD);
    assertEq(script.checkRoles(_deployment(), operator), 1, "resolver owner mismatch");
  }

  function test_drift_storageLocationsAdmin() public view {
    Types.OperatorConfig memory operator = _roles();
    operator.verifiers[0].roles.storageLocationsAdmin = address(0xBAD);
    assertEq(script.checkRoles(_deployment(), operator), 1, "storageLocationsAdmin mismatch");
  }

  function test_drift_dynamicConfigRoles() public view {
    Types.OperatorConfig memory operator = _roles();
    operator.verifiers[0].roles.feeAggregator = address(0xBAD);
    operator.verifiers[0].roles.allowlistAdmin = address(0xBAD);
    assertEq(script.checkRoles(_deployment(), operator), 2, "both DynamicConfig roles counted separately");
  }

  function test_drift_factoryOwner() public view {
    Types.OperatorConfig memory operator = _roles();
    operator.factory.roles.owner = address(0xBAD);
    assertEq(script.checkRoles(_deployment(), operator), 1, "factory owner mismatch");
  }

  function test_drift_factoryAllowlist_notInConfig() public view {
    Types.OperatorConfig memory operator = _roles();
    operator.factory.roles.allowlist = new address[](0);
    assertEq(script.checkRoles(_deployment(), operator), 1, "account on-chain but not in config");
  }

  function test_drift_factoryAllowlist_missingOnChain() public view {
    Types.OperatorConfig memory operator = _roles();
    operator.factory.roles.allowlist[0] = address(0xBAD);
    assertEq(script.checkRoles(_deployment(), operator), 1, "config account never allowlisted on-chain");
  }

  function test_factoryAllowlist_orderIsNotDrift() public {
    address replacement = address(0xD3B7);
    address[] memory adds = new address[](1);
    adds[0] = replacement;
    factory.applyAllowListUpdates(new address[](0), adds);

    Types.OperatorConfig memory operator = _roles();
    operator.factory.roles.allowlist = new address[](2);
    operator.factory.roles.allowlist[0] = replacement;
    operator.factory.roles.allowlist[1] = address(this);

    assertEq(script.checkRoles(_deployment(), operator), 0, "same set, different order");
  }

  /// @dev The two fee aggregators are distinct values on distinct contracts; a stale
  ///      config that reuses one for both must be caught, not silently accepted.
  function test_drift_feeAggregatorsAreNotInterchangeable() public view {
    Types.OperatorConfig memory operator = _roles();
    operator.resolver.roles.feeAggregator = FEE_AGGREGATOR; // the VERIFIER's aggregator
    assertEq(script.checkRoles(_deployment(), operator), 1, "resolver aggregator must be compared independently");
  }

  /// @dev An unset factory.roles.owner means BootstrapFactory kept the deployer, so the
  ///      owner is compared with the deployer the record holds.
  function test_unsetFactoryOwner_matchingRecordedDeployer_isNotDrift() public view {
    Types.Deployment memory deployment = _deployment();
    deployment.factoryParams.deployer = address(this);
    Types.OperatorConfig memory operator = _roles();
    operator.factory.roles.owner = address(0);
    assertEq(script.checkRoles(deployment, operator), 0, "deployer still owns the factory");
  }

  function test_drift_unsetFactoryOwner_ownershipMovedFromRecordedDeployer() public {
    address newOwner = address(0xBEEF);
    factory.transferOwnership(newOwner);
    vm.prank(newOwner);
    factory.acceptOwnership();

    Types.Deployment memory deployment = _deployment();
    deployment.factoryParams.deployer = address(this);
    Types.OperatorConfig memory operator = _roles();
    operator.factory.roles.owner = address(0);
    assertEq(script.checkRoles(deployment, operator), 1, "an owner other than the recorded deployer is drift");
  }

  function test_drift_unsetFactoryOwner_noRecordedDeployer() public view {
    Types.OperatorConfig memory operator = _roles();
    operator.factory.roles.owner = address(0);
    assertEq(script.checkRoles(_deployment(), operator), 1, "no expected owner at all is drift, not a skip");
  }

  /// @dev An unrecorded factory is skipped rather than compared against zero.
  function test_absentFactory_rolesAreSkipped() public view {
    Types.Deployment memory deployment = _deployment();
    deployment.factory = address(0);
    assertEq(script.checkRoles(deployment, _roles()), 0, "checkRoles skips an absent factory");
  }

  /// @dev Roles are per verifier: a recorded verifier with no roles entry has no
  ///      machine-checkable intent, which is drift, not a skip.
  function test_drift_recordedVerifierWithoutRolesEntry() public view {
    Types.OperatorConfig memory operator = _roles();
    operator.verifiers[0].versionTag = VERSION_TAG_V2; // entry names a tag the record does not carry
    assertEq(script.checkRoles(_deployment(), operator), 1, "missing roles entry is one drift");
  }

  // ===========================================================================
  //  chain-scoped verifier config
  // ===========================================================================

  function test_drift_versionTag() public view {
    Types.Deployment memory deployment = _deployment();
    deployment.verifiers[0].versionTag = 0xDEADBEEF; // record disagrees with the immutable on-chain tag
    assertEq(script.checkVerifierConfig(deployment, _roles()), 1, "immutable versionTag mismatch");
  }

  function test_drift_allowedFinality() public view {
    Types.OperatorConfig memory operator = _roles();
    operator.verifiers[0].allowedFinality.minBlockDepth = 9;
    assertEq(script.checkVerifierConfig(_deployment(), operator), 1, "allowedFinality mismatch");
  }

  function test_drift_storageLocations_content() public view {
    Types.OperatorConfig memory operator = _roles();
    operator.verifiers[0].storageLocations[0] = "https://elsewhere.example/ccv";
    assertEq(script.checkVerifierConfig(_deployment(), operator), 1, "storage location content mismatch");
  }

  function test_drift_storageLocations_count() public view {
    Types.OperatorConfig memory operator = _roles();
    operator.verifiers[0].storageLocations = new string[](2);
    operator.verifiers[0].storageLocations[0] = STORAGE_LOCATION;
    operator.verifiers[0].storageLocations[1] = "https://second.example/ccv";
    assertEq(script.checkVerifierConfig(_deployment(), operator), 1, "storage location count mismatch");
  }

  // ===========================================================================
  //  lanes — direction mapping
  // ===========================================================================

  function test_drift_signerThreshold() public view {
    Types.LaneCommittee[] memory lanes = _lanes();
    lanes[1].committee.threshold = THRESHOLD + 1;
    assertEq(script.checkLanes(_deployment(), _roles(), lanes), 1, "threshold mismatch");
  }

  function test_drift_signerSet() public view {
    Types.LaneCommittee[] memory lanes = _lanes();
    lanes[1].committee.signers[0] = address(0xBAD);
    assertEq(script.checkLanes(_deployment(), _roles(), lanes), 1, "signer set mismatch");
  }

  /// @dev The on-chain set is an EnumerableSet, so iteration order carries no meaning.
  ///      Re-ordering the config must NOT be reported as drift, or every CI run would
  ///      cry wolf after a cosmetic config edit.
  function test_signerSet_comparedAsSetNotList() public view {
    Types.LaneCommittee[] memory lanes = _lanes();
    address[] memory reversed = new address[](3);
    reversed[0] = signers[2];
    reversed[1] = signers[1];
    reversed[2] = signers[0];
    lanes[1].committee.signers = reversed;
    assertEq(script.checkLanes(_deployment(), _roles(), lanes), 0, "signer order must be irrelevant");
  }

  /// @dev Direction lock-in: the signer set for a lane lives on the DEST chain's
  ///      verifier. A lane where this chain is the SOURCE must not be signature-checked
  ///      here, even though the lane declares a signer set.
  function test_direction_signatureConfigCheckedOnDestOnly() public view {
    Types.LaneCommittee[] memory lanes = new Types.LaneCommittee[](1);
    lanes[0] = _outboundLane();
    // This lane's signer set is never applied to the local verifier; if the check ran
    // on the source side it would see an empty set and report drift.
    lanes[0].committee.signers = signers;
    lanes[0].committee.threshold = THRESHOLD;
    assertEq(script.checkLanes(_deployment(), _roles(), lanes), 0, "source side must not check signatures");
  }

  /// @dev The mirror of the above: remote chain config lives on the SOURCE verifier,
  ///      so a lane where this chain is the DEST must not be remote-config-checked.
  function test_direction_remoteChainConfigCheckedOnSourceOnly() public view {
    Types.LaneCommittee[] memory lanes = new Types.LaneCommittee[](1);
    lanes[0] = _inboundLane();
    lanes[0].lane.remote.router = address(0xBAD);
    lanes[0].lane.remote.gasForVerification = 1;
    assertEq(script.checkLanes(_deployment(), _roles(), lanes), 0, "dest side must not check remote config");
  }

  function test_drift_remoteChainConfig_router() public view {
    Types.LaneCommittee[] memory lanes = _lanes();
    lanes[0].lane.remote.router = address(0xBAD);
    assertEq(script.checkLanes(_deployment(), _roles(), lanes), 1, "router mismatch");
  }

  function test_drift_remoteChainConfig_everyField() public view {
    Types.LaneCommittee[] memory lanes = _lanes();
    lanes[0].lane.remote.router = address(0xBAD);
    lanes[0].lane.allowlist.allowlistEnabled = true;
    lanes[0].lane.remote.feeUSDCents = FEE_USD_CENTS + 1;
    lanes[0].lane.remote.gasForVerification = GAS_FOR_VERIFICATION + 1;
    lanes[0].lane.remote.payloadSizeBytes = PAYLOAD_SIZE_BYTES + 1;
    assertEq(script.checkLanes(_deployment(), _roles(), lanes), 5, "each remote field counted separately");
  }

  function _seedAllowlist(
    bool enabled,
    address[] memory added
  ) internal {
    BaseVerifier.AllowlistConfigArgs[] memory args = new BaseVerifier.AllowlistConfigArgs[](1);
    args[0] = BaseVerifier.AllowlistConfigArgs({
      destChainSelector: REMOTE_SELECTOR,
      allowlistEnabled: enabled,
      addedAllowlistedSenders: added,
      removedAllowlistedSenders: new address[](0)
    });
    verifier.applyAllowlistUpdates(args);
  }

  /// @dev `allowedSenders` is the desired full set, so membership is compared both ways,
  ///      as one drift item per lane like the signer set.
  function test_drift_allowlist_senderOnChainNotInConfig() public {
    address[] memory onChain = new address[](1);
    onChain[0] = address(0xA9);
    _seedAllowlist(true, onChain);

    Types.LaneCommittee[] memory lanes = _lanes();
    lanes[0].lane.allowlist.allowlistEnabled = true; // flag agrees; only membership differs
    assertEq(script.checkLanes(_deployment(), _roles(), lanes), 1, "undeclared sender is drift");
  }

  function test_drift_allowlist_senderInConfigMissingOnChain() public {
    _seedAllowlist(true, new address[](0));

    Types.LaneCommittee[] memory lanes = _lanes();
    lanes[0].lane.allowlist.allowlistEnabled = true;
    lanes[0].lane.allowlist.allowedSenders = new address[](1);
    lanes[0].lane.allowlist.allowedSenders[0] = address(0xA9);
    assertEq(script.checkLanes(_deployment(), _roles(), lanes), 1, "declared sender never added is drift");
  }

  function test_allowlist_senderOrderIsNotDrift() public {
    address[] memory onChain = new address[](2);
    onChain[0] = address(0xA8);
    onChain[1] = address(0xA9);
    _seedAllowlist(true, onChain);

    Types.LaneCommittee[] memory lanes = _lanes();
    lanes[0].lane.allowlist.allowlistEnabled = true;
    lanes[0].lane.allowlist.allowedSenders = new address[](2);
    lanes[0].lane.allowlist.allowedSenders[0] = address(0xA9);
    lanes[0].lane.allowlist.allowedSenders[1] = address(0xA8);
    assertEq(script.checkLanes(_deployment(), _roles(), lanes), 0, "same set, different order");
  }

  /// @dev An unconfigured lane reads back as a zeroed struct, not a revert. It is one
  ///      drift, and its fields are not compared.
  function test_drift_unconfiguredOutboundLane() public view {
    Types.LaneCommittee[] memory lanes = new Types.LaneCommittee[](1);
    lanes[0] = _outboundLane();
    lanes[0].lane.dest.chainSelector = UNCONFIGURED_SELECTOR;
    assertEq(script.checkLanes(_deployment(), _roles(), lanes), 1, "unconfigured lane is one drift");
  }

  /// @dev The lane file holds the same zeros an unconfigured destination reads back as.
  function test_drift_unconfiguredOutboundLane_zeroedLaneFile() public view {
    Types.LaneCommittee[] memory lanes = new Types.LaneCommittee[](1);
    lanes[0] = _outboundLane();
    lanes[0].lane.dest.chainSelector = UNCONFIGURED_SELECTOR;
    lanes[0].lane.remote =
      Types.RemoteChainConfig({router: address(0), feeUSDCents: 0, gasForVerification: 0, payloadSizeBytes: 0});
    assertEq(
      script.checkLanes(_deployment(), _roles(), lanes), 1, "zeros in the file do not match an unconfigured lane"
    );
  }

  /// @dev A paused lane (zero router, gasForVerification kept) is configured, so its
  ///      fields are compared.
  function test_pausedOutboundLane_isComparedFieldByField() public {
    BaseVerifier.RemoteChainConfigArgs[] memory remotes = new BaseVerifier.RemoteChainConfigArgs[](1);
    remotes[0] = BaseVerifier.RemoteChainConfigArgs({
      router: IRouter(address(0)),
      remoteChainSelector: REMOTE_SELECTOR,
      allowlistEnabled: false,
      feeUSDCents: FEE_USD_CENTS,
      gasForVerification: GAS_FOR_VERIFICATION,
      payloadSizeBytes: PAYLOAD_SIZE_BYTES
    });
    verifier.applyRemoteChainConfigUpdates(remotes);

    Types.LaneCommittee[] memory lanes = _lanes();
    lanes[0].lane.remote.router = address(0);
    assertEq(script.checkLanes(_deployment(), _roles(), lanes), 0, "paused in the file and on-chain");
    lanes[0].lane.remote.feeUSDCents = FEE_USD_CENTS + 1;
    assertEq(script.checkLanes(_deployment(), _roles(), lanes), 1, "a paused lane's fee is still compared");
  }

  /// @dev A source the verifier has no signature config for is one drift, and the
  ///      threshold and signers are not compared.
  function test_drift_unconfiguredInboundLane() public view {
    Types.LaneCommittee[] memory lanes = new Types.LaneCommittee[](1);
    lanes[0] = _inboundLane();
    lanes[0].lane.source.chainSelector = UNCONFIGURED_SELECTOR;
    assertEq(script.checkLanes(_deployment(), _roles(), lanes), 1, "unconfigured source is one drift");
  }

  /// @dev The lane's source declares no committee, which is what an unconfigured source
  ///      reads back as.
  function test_drift_unconfiguredInboundLane_noCommitteeDeclared() public view {
    Types.LaneCommittee[] memory lanes = new Types.LaneCommittee[](1);
    lanes[0] = _inboundLane();
    lanes[0].lane.source.chainSelector = UNCONFIGURED_SELECTOR;
    lanes[0].committee.threshold = 0;
    lanes[0].committee.signers = new address[](0);
    assertEq(script.checkLanes(_deployment(), _roles(), lanes), 1, "no committee declared does not match none on-chain");
  }

  // ===========================================================================
  //  resolver implementation maps
  // ===========================================================================

  function test_drift_inboundImplementation_missing() public {
    VersionedVerifierResolver fresh = new VersionedVerifierResolver();
    Types.Deployment memory deployment = _deployment();
    deployment.resolver = address(fresh);
    // No inbound registration and no outbound registration on the fresh resolver:
    // one inbound miss + one outbound miss for the single source-side lane.
    assertEq(script.checkResolverImplementations(deployment, _roles(), _lanes()), 2, "both maps must be flagged");
  }

  function test_drift_outboundImplementation_pointsElsewhere() public {
    VersionedVerifierResolver.OutboundImplementationArgs[] memory outbound =
      new VersionedVerifierResolver.OutboundImplementationArgs[](1);
    outbound[0] = VersionedVerifierResolver.OutboundImplementationArgs({
      destChainSelector: REMOTE_SELECTOR, verifier: address(0xBAD)
    });
    resolver.applyOutboundImplementationUpdates(outbound);

    assertEq(
      script.checkResolverImplementations(_deployment(), _roles(), _lanes()),
      1,
      "outbound impl must point at the local verifier"
    );
  }

  /// @dev Direction lock-in for the resolver: outbound entries are only expected for
  ///      lanes whose SOURCE is this chain. With only the dest-side lane declared, the
  ///      single drift is the setUp-wired outbound entry no lane declares any more
  ///      (closed world), NOT a missing entry for the dest-side lane.
  function test_direction_outboundImplementationCheckedOnSourceOnly() public view {
    Types.LaneCommittee[] memory lanes = new Types.LaneCommittee[](1);
    lanes[0] = _inboundLane();
    assertEq(
      script.checkResolverImplementations(_deployment(), _roles(), lanes),
      1,
      "dest-side lane expects no outbound entry; only the undeclared on-chain entry is flagged"
    );
  }

  /// @dev CLOSED WORLD, inbound: an on-chain registration whose tag the operator file
  ///      does not declare is attack surface and must be drift.
  function test_drift_unknownInboundRegistration() public {
    VersionedVerifierResolver.InboundImplementationArgs[] memory rogue =
      new VersionedVerifierResolver.InboundImplementationArgs[](1);
    rogue[0] = VersionedVerifierResolver.InboundImplementationArgs({version: 0xDEADBEEF, verifier: address(0xBAD)});
    resolver.applyInboundImplementationUpdates(rogue);

    assertEq(
      script.checkResolverImplementations(_deployment(), _roles(), _lanes()),
      1,
      "unknown registered inbound verifier must be drift"
    );
  }

  /// @dev CLOSED WORLD, inbound: a declared verifier the resolver does not serve is
  ///      drift (its in-flight messages would stop verifying).
  function test_drift_declaredTagNotRegisteredInbound() public {
    _deploySecondVerifier();
    Types.Deployment memory deployment = _deployment();
    deployment.verifiers = new Types.VerifierDeployment[](2);
    deployment.verifiers[0].versionTag = VERSION_TAG;
    deployment.verifiers[0].addr = address(verifier);
    deployment.verifiers[1].versionTag = VERSION_TAG_V2;
    deployment.verifiers[1].addr = address(verifierV2);
    assertEq(
      script.checkResolverImplementations(deployment, _rolesBothVerifiers(), _lanes()),
      1,
      "declared-but-unregistered verifier must be drift"
    );
  }

  /// @dev A declared tag with no recorded verifier has no address to map: `checkUnrecorded`
  ///      reports it, so the resolver maps do not count it again.
  function test_declaredTagWithoutRecordedVerifier_isLeftToCheckUnrecorded() public view {
    assertEq(
      script.checkResolverImplementations(_deployment(), _rolesBothVerifiers(), _lanes()),
      0,
      "declared tag that was never deployed"
    );
  }

  /// @dev A recorded verifier with no `verifiers[]` entry is not expected inbound. Its
  ///      missing entry is reported by `checkRoles`.
  function test_recordedTagWithoutOperatorEntry_isNotExpectedInbound() public {
    _deploySecondVerifier();
    Types.Deployment memory deployment = _deployment();
    deployment.verifiers = new Types.VerifierDeployment[](2);
    deployment.verifiers[0] = _verifierRecord(VERSION_TAG, address(verifier));
    deployment.verifiers[1] = _verifierRecord(VERSION_TAG_V2, address(verifierV2));

    assertEq(script.checkResolverImplementations(deployment, _roles(), _lanes()), 0, "not expected inbound");
    assertEq(script.checkRoles(deployment, _roles()), 1, "reported as a missing verifiers[] entry");
  }

  /// @dev The same verifier once the resolver maps it: an undeclared registration.
  function test_drift_registeredInboundForRecordedTagWithoutOperatorEntry() public {
    _deploySecondVerifier();
    VersionedVerifierResolver.InboundImplementationArgs[] memory inbound =
      new VersionedVerifierResolver.InboundImplementationArgs[](1);
    inbound[0] =
      VersionedVerifierResolver.InboundImplementationArgs({version: VERSION_TAG_V2, verifier: address(verifierV2)});
    resolver.applyInboundImplementationUpdates(inbound);

    Types.Deployment memory deployment = _deployment();
    deployment.verifiers = new Types.VerifierDeployment[](2);
    deployment.verifiers[0] = _verifierRecord(VERSION_TAG, address(verifier));
    deployment.verifiers[1] = _verifierRecord(VERSION_TAG_V2, address(verifierV2));

    assertEq(
      script.checkResolverImplementations(deployment, _roles(), _lanes()),
      1,
      "a recorded verifier does not declare its own inbound entry"
    );
  }

  /// @dev CLOSED WORLD, outbound: an on-chain outbound entry no lane declares is drift.
  function test_drift_outboundEntryNoLaneDeclares() public view {
    assertEq(
      script.checkResolverImplementations(_deployment(), _roles(), new Types.LaneCommittee[](0)),
      1,
      "the setUp-wired outbound entry is undeclared once no lane names it"
    );
  }

  /// @dev A lane pinned to a versionTag that was never deployed here cannot be checked;
  ///      it must be reported as drift, not revert the whole run.
  function test_drift_lanePinnedToUnrecordedTag() public view {
    Types.LaneCommittee[] memory lanes = new Types.LaneCommittee[](1);
    lanes[0] = _outboundLane();
    lanes[0].lane.versionTag = VERSION_TAG_V2; // never deployed in this fixture
    // One drift from the resolver map (no verifier for the tag) is counted; the wired
    // outbound entry stays declared by the lane's dest selector, so no undeclared hit.
    assertEq(script.checkResolverImplementations(_deployment(), _roles(), lanes), 1, "resolver tier");
    assertEq(script.checkLanes(_deployment(), _roles(), lanes), 1, "lane tier");
  }

  /// @dev Two verifiers live at once, each fully wired, must be CLEAN — the whole
  ///      point of the multi-verifier record.
  function test_twoVerifiers_cleanState() public {
    _deploySecondVerifier();

    // Register the second verifier inbound (upgrade ceremony step one).
    VersionedVerifierResolver.InboundImplementationArgs[] memory inbound =
      new VersionedVerifierResolver.InboundImplementationArgs[](1);
    inbound[0] =
      VersionedVerifierResolver.InboundImplementationArgs({version: VERSION_TAG_V2, verifier: address(verifierV2)});
    resolver.applyInboundImplementationUpdates(inbound);

    Types.Deployment memory deployment = _deployment();
    deployment.verifiers = new Types.VerifierDeployment[](2);
    deployment.verifiers[0] = _verifierRecord(VERSION_TAG, address(verifier));
    deployment.verifiers[1] = _verifierRecord(VERSION_TAG_V2, address(verifierV2));
    assertEq(script.checkAll(deployment, _chain(), _rolesBothVerifiers(), _lanes()), 0, "two live verifiers, no drift");
  }

  // ===========================================================================
  //  signature configs — closed world (on-chain -> lanes)
  // ===========================================================================

  /// @dev The setUp-wired committee for REMOTE_SELECTOR is declared by the inbound lane.
  function test_signatureConfigs_declaredCommitteeIsClean() public view {
    assertEq(script.checkSignatureConfigs(_deployment(), _roles(), _lanes()), 0, "declared committee");
  }

  /// @dev CLOSED WORLD: retiring the inbound lane (moving its file out) leaves its
  ///      committee live on-chain. That must be drift, in the per-area seam and in checkAll.
  function test_drift_signatureConfigNoLaneDeclares() public view {
    Types.LaneCommittee[] memory lanes = new Types.LaneCommittee[](1);
    lanes[0] = _outboundLane();
    assertEq(script.checkSignatureConfigs(_deployment(), _roles(), lanes), 1, "undeclared committee is drift");
    assertEq(script.checkAll(_deployment(), _chain(), _roles(), lanes), 1, "and checkAll counts it");
  }

  /// @dev A lane repinned to another tag declares a committee for THAT verifier only;
  ///      the old verifier's entry is still undeclared.
  function test_drift_signatureConfigDeclaredOnlyForAnotherTag() public view {
    Types.LaneCommittee[] memory lanes = _lanes();
    lanes[1].lane.versionTag = VERSION_TAG_V2;
    assertEq(script.checkSignatureConfigs(_deployment(), _roles(), lanes), 1, "other tag does not declare it");
  }

  /// @dev A committee for an extra source selector no lane names is drift, next to a
  ///      clean declared one.
  function test_drift_extraSignatureConfigOnChain() public {
    SignatureQuorumValidator.SignatureConfig[] memory extra = new SignatureQuorumValidator.SignatureConfig[](1);
    extra[0] = SignatureQuorumValidator.SignatureConfig({sourceChainSelector: 7777, threshold: 1, signers: signers});
    verifier.applySignatureConfigs(new uint64[](0), extra);
    assertEq(script.checkSignatureConfigs(_deployment(), _roles(), _lanes()), 1, "extra committee is drift");
  }

  /// @dev Removing the undeclared committee on-chain clears the drift.
  function test_signatureConfigs_cleanAfterRemoval() public {
    uint64[] memory removals = new uint64[](1);
    removals[0] = REMOTE_SELECTOR;
    verifier.applySignatureConfigs(removals, new SignatureQuorumValidator.SignatureConfig[](0));

    Types.LaneCommittee[] memory lanes = new Types.LaneCommittee[](1);
    lanes[0] = _outboundLane();
    assertEq(script.checkSignatureConfigs(_deployment(), _roles(), lanes), 0, "revoked committee is not drift");
  }

  // ===========================================================================
  //  reachability: a codeless recorded address is drift for that contract only
  // ===========================================================================
  // A wrong --rpc-url never gets this far: run() matches the chainid first. So a recorded
  // address with no code is a bad record, reported as drift while every other contract
  // is still compared.

  address internal constant CODELESS = address(0xC0DE1E55);

  function test_unreachableVerifier_isDriftAndOtherChecksStillRun() public view {
    Types.Deployment memory deployment = _deployment();
    deployment.verifiers[0].addr = CODELESS;
    Types.OperatorConfig memory operator = _roles();
    operator.resolver.roles.feeAggregator = address(0xBAD);

    assertEq(script.checkReachability(deployment), 1, "codeless verifier is drift");
    // The verifier's own checks are skipped instead of reverting...
    assertEq(script.checkVerifierConfig(deployment, operator), 0, "verifier config skipped");
    assertEq(script.checkSignatureConfigs(deployment, operator, _lanes()), 0, "signature configs skipped");
    assertEq(script.checkLanes(deployment, operator, _lanes()), 0, "lane legs skipped");
    // ...while drift elsewhere is still found: the resolver role, and the resolver maps
    // that point at the real verifier rather than the recorded address.
    assertEq(script.checkRoles(deployment, operator), 1, "resolver feeAggregator still compared");
    assertEq(script.checkResolverImplementations(deployment, operator, _lanes()), 2, "inbound + outbound");
    assertEq(script.checkAll(deployment, _chain(), operator, _lanes()), 4, "all counted, nothing reverted");
  }

  function test_unreachableResolver_isDriftAndItsChecksAreSkipped() public view {
    Types.Deployment memory deployment = _deployment();
    deployment.resolver = CODELESS;
    assertEq(script.checkReachability(deployment), 1, "codeless resolver is drift");
    assertEq(script.checkResolverImplementations(deployment, _roles(), _lanes()), 0, "resolver maps skipped");
    assertEq(script.checkAll(deployment, _chain(), _roles(), _lanes()), 1, "only the reachability drift");
  }

  function test_unreachableFactory_isDriftAndItsChecksAreSkipped() public view {
    Types.Deployment memory deployment = _deployment();
    deployment.factory = CODELESS;
    assertEq(script.checkReachability(deployment), 1, "codeless factory is drift");
    assertEq(script.checkAll(deployment, _chain(), _roles(), _lanes()), 1, "only the reachability drift");
  }

  function test_reachability_cleanFixtureAndUnrecordedContractsAreNotCodeless() public view {
    Types.Deployment memory deployment = _deployment();
    assertEq(script.checkReachability(deployment), 0, "every recorded contract has code");
    deployment.resolver = address(0);
    deployment.factory = address(0);
    assertEq(script.checkReachability(deployment), 0, "unrecorded is not codeless");
  }

  // ===========================================================================
  //  declared in the operator file, absent from the deployment record
  // ===========================================================================

  /// @dev The resolver's role and implementation checks are skipped, so the missing
  ///      record entry is the one drift.
  function test_drift_unrecordedResolver() public view {
    Types.Deployment memory deployment = _deployment();
    deployment.resolver = address(0);
    assertEq(script.checkUnrecorded(deployment, _roles()), 1, "unrecorded resolver is drift");
    assertEq(script.checkRoles(deployment, _roles()), 0, "resolver roles skipped");
    assertEq(script.checkResolverImplementations(deployment, _roles(), _lanes()), 0, "resolver maps skipped");
    assertEq(script.checkAll(deployment, _chain(), _roles(), _lanes()), 1, "only the unrecorded drift");
  }

  function test_drift_unrecordedFactory() public view {
    Types.Deployment memory deployment = _deployment();
    deployment.factory = address(0);
    assertEq(script.checkUnrecorded(deployment, _roles()), 1, "unrecorded factory is drift");
    assertEq(script.checkAll(deployment, _chain(), _roles(), _lanes()), 1, "only the unrecorded drift");
  }

  /// @dev The operator file declares a second verifier that no lane pins and the record
  ///      does not carry.
  function test_drift_declaredVerifierNotRecorded() public view {
    assertEq(script.checkUnrecorded(_deployment(), _rolesBothVerifiers()), 1, "declared, never deployed");
    assertEq(script.checkAll(_deployment(), _chain(), _rolesBothVerifiers(), _lanes()), 1, "and checkAll counts it");
  }

  function test_unrecorded_cleanFixtureAndCodelessContractsAreNotUnrecorded() public view {
    Types.Deployment memory deployment = _deployment();
    assertEq(script.checkUnrecorded(deployment, _roles()), 0, "everything declared is recorded");
    deployment.resolver = CODELESS;
    deployment.factory = CODELESS;
    assertEq(script.checkUnrecorded(deployment, _roles()), 0, "codeless is not unrecorded");
  }

  // ===========================================================================
  //  recorded rmn vs chain config (record-vs-config, no RPC)
  // ===========================================================================

  function test_recordedRmn_matchesChainConfig() public view {
    assertEq(script.checkRecordedRmn(_deployment(), _chain()), 0, "recorded rmn == config rmn");
  }

  /// @dev The upstream ARMProxy moved and a sync rewrote the chain config: every verifier
  ///      built on the old one is now flagged, since its rmn is immutable.
  function test_drift_recordedRmnDiffersFromChainConfig() public view {
    Types.ChainConfig memory chainConfig = _chain();
    chainConfig.rmn = ROTATED_RMN;
    assertEq(script.checkRecordedRmn(_deployment(), chainConfig), 1, "rmn mismatch is drift");
    assertEq(script.checkAll(_deployment(), chainConfig, _roles(), _lanes()), 1, "and checkAll counts it");
  }

  function test_drift_recordedRmn_perVerifier() public {
    _deploySecondVerifier();
    Types.Deployment memory deployment = _deployment();
    deployment.verifiers = new Types.VerifierDeployment[](2);
    deployment.verifiers[0] = _verifierRecord(VERSION_TAG, address(verifier));
    deployment.verifiers[1] = _verifierRecord(VERSION_TAG_V2, address(verifierV2));
    deployment.verifiers[1].rmn = ROTATED_RMN;
    assertEq(script.checkRecordedRmn(deployment, _chain()), 1, "only the verifier built on another rmn");
  }

  /// @dev No RPC is needed for this comparison, so a codeless record is still compared.
  function test_drift_recordedRmn_comparedForCodelessRecord() public view {
    Types.Deployment memory deployment = _deployment();
    deployment.verifiers[0].addr = CODELESS;
    deployment.verifiers[0].rmn = ROTATED_RMN;
    assertEq(script.checkRecordedRmn(deployment, _chain()), 1, "compared without code");
  }

  // ===========================================================================
  //  aggregate
  // ===========================================================================

  /// @dev Drift is counted, not short-circuited: an operator needs the full list in
  ///      one run, not a fix-one-rerun loop.
  function test_multipleDrifts_areAllCounted() public view {
    Types.OperatorConfig memory operator = _roles();
    operator.verifiers[0].roles.owner = address(0xBAD);
    operator.resolver.roles.feeAggregator = address(0xBAD);
    operator.verifiers[0].allowedFinality.minBlockDepth = 9;

    Types.LaneCommittee[] memory lanes = _lanes();
    lanes[0].lane.remote.router = address(0xBAD);

    assertEq(script.checkAll(_deployment(), _chain(), operator, lanes), 4, "every mismatch reported in one pass");
  }

  // ===========================================================================
  //  a check that reverts
  // ===========================================================================

  function test_checkAll_aCheckThatRevertsIsOneDriftAndTheOthersStillRun() public {
    vm.mockCallRevert(
      address(verifier), abi.encodeWithSelector(verifier.getStorageLocationsAdmin.selector), "not a verifier"
    );

    vm.expectRevert("not a verifier");
    // called for its expected revert; the return is irrelevant
    // forge-lint: disable-next-line(unused-return)
    script.checkRoles(_deployment(), _roles());

    assertEq(script.checkAll(_deployment(), _chain(), _roles(), _lanes()), 1, "the roles check alone");

    Types.LaneCommittee[] memory lanes = _lanes();
    lanes[0].lane.remote.router = address(0xBAD);
    assertEq(script.checkAll(_deployment(), _chain(), _roles(), lanes), 2, "the lanes check after it still ran");
  }

  function test_checkChain_cleanFixtureReportsNoDrift() public view {
    assertEq(
      script.checkChain(_deployment(), _chain(), _roles(), _lanes(), _noLaneFees(), _noPolicies()),
      0,
      "checkAll plus the bps and price adapter passes"
    );
  }

  function test_checkChain_codelessPriceAdapterIsOneDriftOnTopOfCheckAll() public view {
    Types.Deployment memory deployment = _deployment();
    deployment.priceAdapters = new Types.PriceAdapterDeployment[](1);
    deployment.priceAdapters[0].addr = address(0xC0DE1E55);
    Types.OperatorConfig memory operator = _roles();
    operator.resolver.roles.owner = address(0xBAD);

    assertEq(
      script.checkChain(deployment, _chain(), operator, _lanes(), _noLaneFees(), _noPolicies()),
      2,
      "the resolver owner and the price adapter record"
    );
  }

  function _noLaneFees() internal pure returns (BpsConfigLib.LaneBpsFee[] memory) {
    return new BpsConfigLib.LaneBpsFee[](0);
  }

  function _noPolicies() internal pure returns (BpsConfigLib.VerifierBpsPolicy[] memory) {
    return new BpsConfigLib.VerifierBpsPolicy[](0);
  }

  // ===========================================================================
  //  fixture builders
  // ===========================================================================

  function _deployment() internal view returns (Types.Deployment memory deployment) {
    deployment.aliasName = ALIAS;
    deployment.factory = address(factory);
    deployment.resolver = address(resolver);
    deployment.verifiers = _verifiersOf(address(verifier));
  }

  function _chain() internal pure returns (Types.ChainConfig memory chainConfig) {
    chainConfig.aliasName = ALIAS;
    chainConfig.chainSelector = LOCAL_SELECTOR;
    chainConfig.rmn = RMN;
    chainConfig.router = ROUTER;
  }

  function _roles() internal view returns (Types.OperatorConfig memory operator) {
    operator.aliasName = ALIAS;
    // the fixture entry mirrors what setUp() deployed: constructor finality default,
    // the same storage locations, and the deployer in every role
    operator.verifiers = _singleVerifierConfig(_fixtureVerifierConfig(VERSION_TAG));
    operator.resolver.roles.owner = address(this);
    operator.resolver.roles.feeAggregator = RESOLVER_FEE_AGGREGATOR;
    operator.factory.roles.owner = address(this);
    // setUp allowlists the deployer so it can drive CREATE2; the clean state says so.
    operator.factory.roles.allowlist = new address[](1);
    operator.factory.roles.allowlist[0] = address(this);
  }

  function _rolesBothVerifiers() internal view returns (Types.OperatorConfig memory operator) {
    operator = _roles();
    operator.verifiers = new Types.VerifierConfig[](2);
    operator.verifiers[0] = _fixtureVerifierConfig(VERSION_TAG);
    operator.verifiers[1] = _fixtureVerifierConfig(VERSION_TAG_V2);
  }

  /// @dev Index 0 is the SOURCE-side lane, index 1 is the DEST-side lane. Tests index
  ///      deliberately so a direction regression shows up as a failing assertion.
  // ===========================================================================
  //  two lane files for one direction
  // ===========================================================================

  function test_drift_twoLanesForOneDirection() public view {
    Types.LaneCommittee[] memory lanes = new Types.LaneCommittee[](3);
    lanes[0] = _outboundLane();
    lanes[1] = _inboundLane();
    lanes[2] = _outboundLane();
    lanes[2].lane.name = "local_to_remote_v2";
    lanes[2].lane.versionTag = bytes4(0x00010002);

    assertEq(script.checkLaneDirections(_roles(), lanes), 1, "one pair, one report");
  }

  function test_twoLanesForOneDirection_elsewhereIsNotThisChainsDrift() public view {
    Types.LaneCommittee[] memory lanes = new Types.LaneCommittee[](2);
    lanes[0] = _outboundLane();
    lanes[0].lane.source = Types.LaneEndpoint({aliasName: "third_chain", chainSelector: 3333});
    lanes[1] = lanes[0];
    lanes[1].lane.name = "third_to_remote_v2";

    assertEq(script.checkLaneDirections(_roles(), lanes), 0, "a pair not touching this chain is reported there");
  }

  // ===========================================================================
  //  lane selectors vs chain files
  //  (committed fixtures: config/chains/zz-scratch-lane-src.json = 1001,
  //   config/chains/zz-scratch-lane-dest.json = 1002)
  // ===========================================================================

  function _selectorLane(
    string memory destAlias,
    uint64 destSelector
  ) internal pure returns (Types.LaneCommittee[] memory lanes) {
    lanes = new Types.LaneCommittee[](1);
    lanes[0].lane.name = "zz-scratch-lane";
    lanes[0].lane.source = Types.LaneEndpoint({aliasName: "zz-scratch-lane-src", chainSelector: 1001});
    lanes[0].lane.dest = Types.LaneEndpoint({aliasName: destAlias, chainSelector: destSelector});
  }

  function _operatorFor(
    string memory aliasName
  ) internal pure returns (Types.OperatorConfig memory operator) {
    operator.aliasName = aliasName;
  }

  function test_laneSelectors_matchingChainFilesAreClean() public view {
    assertEq(
      script.checkLaneSelectors(_operatorFor("zz-scratch-lane-src"), _selectorLane("zz-scratch-lane-dest", 1002)),
      0,
      "both selectors match their chain files"
    );
  }

  function test_drift_laneSelectorDiffersFromChainFile() public view {
    assertEq(
      script.checkLaneSelectors(_operatorFor("zz-scratch-lane-src"), _selectorLane("zz-scratch-lane-dest", 9999)),
      1,
      "dest selector mismatch"
    );
  }

  function test_drift_laneEndWithoutChainFile() public view {
    assertEq(
      script.checkLaneSelectors(_operatorFor("zz-scratch-lane-src"), _selectorLane("zz-scratch-lane-nowhere", 1002)),
      1,
      "missing dest chain file"
    );
  }

  function test_laneSelectorMismatch_elsewhereIsNotThisChainsDrift() public view {
    assertEq(
      script.checkLaneSelectors(_operatorFor(ALIAS), _selectorLane("zz-scratch-lane-dest", 9999)),
      0,
      "a lane not touching this chain is reported there"
    );
  }

  function _lanes() internal view returns (Types.LaneCommittee[] memory lanes) {
    lanes = new Types.LaneCommittee[](2);
    lanes[0] = _outboundLane();
    lanes[1] = _inboundLane();
  }

  function _outboundLane() internal view returns (Types.LaneCommittee memory entry) {
    entry.lane.name = "local_to_remote";
    entry.lane.source = Types.LaneEndpoint({aliasName: ALIAS, chainSelector: LOCAL_SELECTOR});
    entry.lane.dest = Types.LaneEndpoint({aliasName: REMOTE_ALIAS, chainSelector: REMOTE_SELECTOR});
    entry.lane.versionTag = VERSION_TAG;
    entry.lane.remote = Types.RemoteChainConfig({
      router: ROUTER,
      feeUSDCents: FEE_USD_CENTS,
      gasForVerification: GAS_FOR_VERIFICATION,
      payloadSizeBytes: PAYLOAD_SIZE_BYTES
    });
    // Signature config for this lane is applied on the DEST chain, not here.
    entry.committee.threshold = THRESHOLD;
    entry.committee.signers = signers;
  }

  function _inboundLane() internal view returns (Types.LaneCommittee memory entry) {
    entry.lane.name = "remote_to_local";
    entry.lane.source = Types.LaneEndpoint({aliasName: REMOTE_ALIAS, chainSelector: REMOTE_SELECTOR});
    entry.lane.dest = Types.LaneEndpoint({aliasName: ALIAS, chainSelector: LOCAL_SELECTOR});
    entry.lane.versionTag = VERSION_TAG;
    entry.committee.threshold = THRESHOLD;
    entry.committee.signers = signers;
    // Remote chain config for this lane is applied on the SOURCE chain, not here.
  }
}
