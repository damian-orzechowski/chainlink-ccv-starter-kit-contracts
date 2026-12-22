// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ValidateConfig} from "../../script/governance/ValidateConfig.s.sol";
import {Types} from "../../src/lib/Types.sol";
import {Test} from "forge-std/Test.sol";

/// @notice ValidateConfig's lane router check, through `checkLaneEndpoint` (the per-endpoint
///         checks `run()` applies to every lane file), against the committed chain fixture.
/// @dev The fixture has no operator file, so every endpoint check also fails its missing
///      `verifiers[]` entry: one failure is the baseline. A fresh script per test: failures
///      accumulate on the instance.
contract ValidateConfigLaneRouterTest is Test {
  string internal constant FIXTURE = "zz-scratch-ownership-factory";
  uint64 internal constant FIXTURE_SELECTOR = 1;
  uint64 internal constant SEPOLIA = 16015286601757825753;
  address internal constant OTHER_ROUTER = address(0xD000);

  ValidateConfig internal validator;

  function setUp() public {
    validator = new ValidateConfig();
    string memory chainPath = string.concat("config/chains/", FIXTURE, ".json");
    assertEq(vm.parseJsonAddress(vm.readFile(chainPath), ".router"), address(0), "fixture router");
    assertFalse(vm.exists(string.concat("config/operator/chains/", FIXTURE, ".json")), "fixture has no operator file");
  }

  function _lane(
    string memory sourceAlias,
    uint64 sourceSelector,
    string memory destAlias,
    uint64 destSelector,
    address router
  ) internal pure returns (Types.LaneConfig memory lane) {
    lane.name = string.concat(sourceAlias, "-to-", destAlias);
    lane.source.aliasName = sourceAlias;
    lane.source.chainSelector = sourceSelector;
    lane.dest.aliasName = destAlias;
    lane.dest.chainSelector = destSelector;
    lane.versionTag = 0x00010001;
    lane.remote.router = router;
  }

  function _fromFixture(
    address router
  ) internal pure returns (Types.LaneConfig memory) {
    return _lane(FIXTURE, FIXTURE_SELECTOR, "sepolia", SEPOLIA, router);
  }

  function _toFixture(
    address router
  ) internal pure returns (Types.LaneConfig memory) {
    return _lane("sepolia", SEPOLIA, FIXTURE, FIXTURE_SELECTOR, router);
  }

  function test_sourceSide_rejectsAnExplicitRouterOtherThanTheChains() public {
    vm.expectRevert(abi.encodeWithSelector(ValidateConfig.ValidationFailed.selector, 2));
    validator.checkLaneEndpoint(_fromFixture(OTHER_ROUTER), "source");
  }

  function test_sourceSide_acceptsAPausedLane() public {
    vm.expectRevert(abi.encodeWithSelector(ValidateConfig.ValidationFailed.selector, 1));
    validator.checkLaneEndpoint(_fromFixture(address(0)), "source");
  }

  function test_destSide_doesNotCheckTheRouter() public {
    vm.expectRevert(abi.encodeWithSelector(ValidateConfig.ValidationFailed.selector, 1));
    validator.checkLaneEndpoint(_toFixture(OTHER_ROUTER), "dest");
  }
}
