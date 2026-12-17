// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {DeployResolver} from "../../script/deploy/DeployResolver.s.sol";
import {CREATE2Factory} from "@chainlink/contracts-ccip/contracts/CREATE2Factory.sol";
import {VersionedVerifierResolver} from "@chainlink/contracts-ccip/contracts/ccvs/VersionedVerifierResolver.sol";
import {Test} from "forge-std/Test.sol";

/// @notice Who owns the resolver after DeployResolver.
contract DeployResolverTest is Test {
  bytes32 internal constant SALT = bytes32(uint256(1));
  address internal constant CONFIGURED_OWNER = address(0x5AFE);
  address internal constant STRANGER = address(0xBEEF);

  Harness internal harness;
  CREATE2Factory internal factory;
  address internal deployer;

  function setUp() public {
    harness = new Harness();
    // vm.broadcast() without an argument sends from the default sender.
    deployer = tx.origin;
    address[] memory allowList = new address[](1);
    allowList[0] = deployer;
    factory = new CREATE2Factory(allowList);
  }

  function test_deployerOwnsAndConfiguredOwnerIsProposed() public {
    VersionedVerifierResolver resolver = _deploy(CONFIGURED_OWNER);

    assertEq(resolver.owner(), deployer, "the deployer owns until the configured owner accepts");

    vm.prank(CONFIGURED_OWNER);
    resolver.acceptOwnership();
    assertEq(resolver.owner(), CONFIGURED_OWNER);
  }

  function test_deployerCanReproposeAWrongConfiguredOwner() public {
    VersionedVerifierResolver resolver = _deploy(STRANGER);

    vm.prank(deployer);
    resolver.transferOwnership(CONFIGURED_OWNER);
    vm.prank(CONFIGURED_OWNER);
    resolver.acceptOwnership();
    assertEq(resolver.owner(), CONFIGURED_OWNER);
  }

  function test_deployerAsConfiguredOwnerOwnsWithNothingProposed() public {
    VersionedVerifierResolver resolver = _deploy(deployer);

    assertEq(resolver.owner(), deployer);
  }

  function _deploy(
    address configuredOwner
  ) private returns (VersionedVerifierResolver) {
    address resolver = harness.deployOwnedByDeployer(address(factory), SALT, deployer);
    harness.proposeConfiguredOwner(resolver, deployer, configuredOwner);
    return VersionedVerifierResolver(resolver);
  }
}

contract Harness is DeployResolver {
  function deployOwnedByDeployer(
    address factory,
    bytes32 salt,
    address deployer
  ) external returns (address) {
    return _deployOwnedByDeployer(factory, salt, deployer);
  }

  function proposeConfiguredOwner(
    address resolver,
    address deployer,
    address configuredOwner
  ) external {
    _proposeConfiguredOwner(resolver, deployer, configuredOwner);
  }
}
