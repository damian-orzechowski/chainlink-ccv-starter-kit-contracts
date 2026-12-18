// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ConfigLoader, ValidateConfig} from "../../script/governance/ValidateConfig.s.sol";
import {Types} from "../../src/lib/Types.sol";
import {Test} from "forge-std/Test.sol";

/// @notice L-32: the offline checks for invariants the contracts or later scripts enforce,
///         on in-memory config through the same seams `run()` uses.
contract ValidateConfigInvariantsTest is Test {
  bytes4 internal constant TAG = 0x00010001;

  ConfigLoader internal loader;
  ValidateConfig internal validator;

  function setUp() public {
    loader = new ConfigLoader();
    validator = new ValidateConfig();
  }

  // ---------------------------------------------------------------------------
  //  lane fields
  // ---------------------------------------------------------------------------

  function _lane() internal pure returns (Types.LaneConfig memory lane) {
    lane.name = "a-to-b";
    lane.versionTag = TAG;
    lane.remote.gasForVerification = 200_000;
  }

  function test_laneFields_cleanLanePasses() public view {
    assertEq(loader.laneFieldFindings(_lane()), "");
  }

  /// @dev The lane template ships gasForVerification 0; BaseVerifier reverts on it.
  function test_laneFields_flagsZeroGasForVerification() public view {
    Types.LaneConfig memory lane = _lane();
    lane.remote.gasForVerification = 0;
    assertTrue(vm.contains(loader.laneFieldFindings(lane), "gasForVerification is 0"));
  }

  function test_laneFields_flagsSendersWithTheAllowlistOff() public view {
    Types.LaneConfig memory lane = _lane();
    lane.allowlist.allowedSenders = new address[](1);
    lane.allowlist.allowedSenders[0] = address(0x5E11);
    assertTrue(vm.contains(loader.laneFieldFindings(lane), "allowlistEnabled is false"));
    lane.allowlist.allowlistEnabled = true;
    assertEq(loader.laneFieldFindings(lane), "", "fine once enabled");
  }

  function test_laneFields_flagsZeroAndDuplicateSenders() public view {
    Types.LaneConfig memory lane = _lane();
    lane.allowlist.allowlistEnabled = true;
    lane.allowlist.allowedSenders = new address[](3);
    lane.allowlist.allowedSenders[0] = address(0x5E11);
    lane.allowlist.allowedSenders[1] = address(0);
    lane.allowlist.allowedSenders[2] = address(0x5E11);
    string memory findings = loader.laneFieldFindings(lane);
    assertTrue(vm.contains(findings, "has the zero address"), findings);
    assertTrue(vm.contains(findings, string.concat(vm.toString(address(0x5E11)), " twice")), findings);
  }

  // ---------------------------------------------------------------------------
  //  committees (mirrors ApplySignatureConfigs)
  // ---------------------------------------------------------------------------

  function _committee(
    uint8 threshold,
    uint256 n
  ) internal pure returns (Types.SignatureConfig memory c) {
    c.threshold = threshold;
    c.signers = new address[](n);
    for (uint256 i = 0; i < n; ++i) {
      // casting to 'uint160' is safe because n is a small test count
      // forge-lint: disable-next-line(unsafe-typecast)
      c.signers[i] = address(uint160(0x1000 + i));
    }
  }

  function test_committee_noCommitteeIsNotAFinding() public view {
    assertEq(loader.committeeFinding(_committee(0, 0), false), "", "destination-only entry");
  }

  function test_committee_hardRules() public view {
    assertEq(loader.committeeFinding(_committee(1, 0), true), "has a threshold but no signers");
    assertEq(loader.committeeFinding(_committee(0, 3), true), "threshold must be in [1, signers.length]");
    assertEq(loader.committeeFinding(_committee(4, 3), true), "threshold must be in [1, signers.length]");

    Types.SignatureConfig memory zero = _committee(3, 4);
    zero.signers[2] = address(0);
    assertEq(loader.committeeFinding(zero, true), "has a zero-address signer");

    Types.SignatureConfig memory dup = _committee(3, 4);
    dup.signers[3] = dup.signers[0];
    assertEq(loader.committeeFinding(dup, true), string.concat("lists signer ", vm.toString(dup.signers[0]), " twice"));
  }

  function test_committee_policyRules() public view {
    assertTrue(vm.contains(loader.committeeFinding(_committee(1, 1), false), "1-of-1"));
    assertTrue(vm.contains(loader.committeeFinding(_committee(3, 3), false), "N-of-N"));
    assertTrue(vm.contains(loader.committeeFinding(_committee(2, 3), false), "2/3"), "2-of-3 is exactly 2/3");
    assertEq(loader.committeeFinding(_committee(3, 4), false), "", "3-of-4: the smallest compliant committee");
    assertEq(loader.committeeFinding(_committee(7, 10), false), "", "the example's 7-of-10");
  }

  function test_committee_weakWaiverCoversOnlyThePolicy() public view {
    assertEq(loader.committeeFinding(_committee(1, 1), true), "");
    assertEq(loader.committeeFinding(_committee(2, 3), true), "");
    assertEq(
      loader.committeeFinding(_committee(4, 3), true), "threshold must be in [1, signers.length]", "hard rule stays"
    );
  }

  // ---------------------------------------------------------------------------
  //  operator rules: catalogued tags
  // ---------------------------------------------------------------------------

  function test_operatorRules_flagsAnUnlistedTag() public view {
    Types.OperatorConfig memory operator;
    operator.verifiers = new Types.VerifierConfig[](1);
    operator.verifiers[0].versionTag = 0x00010009;
    bytes4[] memory catalog = new bytes4[](1);
    catalog[0] = TAG;

    assertEq(
      loader.operatorRuleFindings(operator, catalog, false),
      "verifiers[0x00010009] is not catalogued in config/operator.json"
    );
    catalog[0] = 0x00010009;
    assertEq(loader.operatorRuleFindings(operator, catalog, false), "");
  }

  // ---------------------------------------------------------------------------
  //  deployment records
  // ---------------------------------------------------------------------------

  function _record(
    string memory aliasName,
    address resolver
  ) internal pure returns (Types.Deployment memory d) {
    d.aliasName = aliasName;
    d.resolver = resolver;
  }

  function test_rmn_flagsARecordThatDisagreesWithTheChainFile() public view {
    Types.Deployment memory d = _record("a", address(0));
    d.verifiers = new Types.VerifierDeployment[](1);
    d.verifiers[0].versionTag = TAG;
    d.verifiers[0].rmn = address(0xAAA);

    assertEq(loader.rmnFindings(d, address(0xAAA)), "");
    assertTrue(vm.contains(loader.rmnFindings(d, address(0xBBB)), "verifier 0x00010001 recorded rmn"));
  }

  function _two(
    Types.Deployment memory a,
    Types.Deployment memory b
  ) internal pure returns (Types.Deployment[] memory out) {
    out = new Types.Deployment[](2);
    out[0] = a;
    out[1] = b;
  }

  function test_resolverParity_passesOnOneAddress() public {
    validator.checkResolverParity(_two(_record("a", address(0xAE5)), _record("b", address(0xAE5))));
  }

  function test_resolverParity_ignoresChainsWithoutAResolver() public {
    validator.checkResolverParity(_two(_record("a", address(0)), _record("b", address(0xAE5))));
  }

  function test_resolverParity_failsOnDivergence() public {
    vm.expectRevert(abi.encodeWithSelector(ValidateConfig.ValidationFailed.selector, 1));
    validator.checkResolverParity(_two(_record("a", address(0xAE5)), _record("b", address(0xAE6))));
  }

  // ---------------------------------------------------------------------------
  //  chain files
  // ---------------------------------------------------------------------------

  function _chain(
    string memory aliasName,
    uint256 chainId,
    uint64 selector
  ) internal pure returns (Types.ChainConfig memory c) {
    c.aliasName = aliasName;
    c.chainId = chainId;
    c.chainSelector = selector;
  }

  function _twoChains(
    Types.ChainConfig memory a,
    Types.ChainConfig memory b
  ) internal pure returns (Types.ChainConfig[] memory out) {
    out = new Types.ChainConfig[](2);
    out[0] = a;
    out[1] = b;
  }

  function test_chainIdentities_passWhenDistinct() public {
    validator.checkChainIdentities(_twoChains(_chain("a", 1, 11), _chain("b", 2, 22)));
  }

  function test_chainIdentities_failOnADuplicateChainId() public {
    vm.expectRevert(abi.encodeWithSelector(ValidateConfig.ValidationFailed.selector, 1));
    validator.checkChainIdentities(_twoChains(_chain("a", 1, 11), _chain("b", 1, 22)));
  }

  function test_chainIdentities_failOnADuplicateSelector() public {
    vm.expectRevert(abi.encodeWithSelector(ValidateConfig.ValidationFailed.selector, 1));
    validator.checkChainIdentities(_twoChains(_chain("a", 1, 11), _chain("b", 2, 11)));
  }

  // ---------------------------------------------------------------------------
  //  lane endpoints: read through the seam `_checkLaneEndpoint` wraps in try/catch, so a
  //  malformed chain or operator file is reported, not a run abort. (A malformed fixture
  //  cannot be written here: fs_permissions keep config/chains read-only for tests.)
  // ---------------------------------------------------------------------------

  function test_laneEndpoint_readsAWellFormedChain() public view {
    // the threshold is covered by its own test
    // forge-lint: disable-next-line(unused-return)
    (uint64 selector, bool hasTag,) = loader.laneEndpoint("zz-scratch-ownership-factory", TAG);
    assertTrue(selector != 0, "chain file read");
    assertFalse(hasTag, "no operator file: no tag");
  }
}
