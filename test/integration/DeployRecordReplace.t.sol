// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {BootstrapFactory} from "../../script/deploy/BootstrapFactory.s.sol";
import {DeployResolver} from "../../script/deploy/DeployResolver.s.sol";
import {ConfigLib} from "../../src/lib/ConfigLib.sol";
import {Types} from "../../src/lib/Types.sol";
import {Test} from "forge-std/Test.sol";

/// @notice BootstrapFactory and DeployResolver refuse to overwrite a recorded factory or
///         resolver unless ALLOW_FACTORY_REPLACE / ALLOW_RESOLVER_REPLACE waives it.
/// @dev Each run() test writes config/deployments/<alias>.json and uses its own alias, with
///      a committed chain fixture declaring the test EVM's 31337.
contract DeployRecordReplaceTest is Test {
  string internal constant ALIAS = "local";
  string internal constant ALIAS_BLOCKED = "zz-scratch-deploy-record-blocked";
  string internal constant ALIAS_FRESH = "zz-scratch-deploy-record-fresh";
  address internal constant PREVIOUS_FACTORY = address(0x13000000000000000000000000000000000000f1);
  address internal constant PREVIOUS_RESOLVER = address(0x13000000000000000000000000000000000000E1);

  FactoryHarness internal factoryHarness;
  ResolverHarness internal resolverHarness;
  BootstrapFactory internal bootstrap;
  NonceZeroCaller internal caller;

  function setUp() public {
    factoryHarness = new FactoryHarness();
    resolverHarness = new ResolverHarness();
    bootstrap = new BootstrapFactory();
    caller = new NonceZeroCaller();
  }

  // ===========================================================================
  //  BootstrapFactory
  // ===========================================================================

  function test_checkFactoryReplace_passesWithNoRecordedFactory() public view {
    factoryHarness.check(_record(address(0), address(0)), false);
  }

  function test_checkFactoryReplace_revertsOnARecordedFactory() public {
    vm.expectRevert(
      bytes("BootstrapFactory: a factory is already recorded for local - set ALLOW_FACTORY_REPLACE=true to replace it")
    );
    factoryHarness.check(_record(PREVIOUS_FACTORY, PREVIOUS_RESOLVER), false);
  }

  function test_checkFactoryReplace_waiverAllowsReplacing() public view {
    factoryHarness.check(_record(PREVIOUS_FACTORY, PREVIOUS_RESOLVER), true);
  }

  function test_bootstrapFactory_run_blocksBeforeDeployingOverARecordedFactory() public {
    Types.Deployment memory recorded = _record(PREVIOUS_FACTORY, PREVIOUS_RESOLVER);
    recorded.aliasName = ALIAS_BLOCKED;
    ConfigLib.writeDeployment(recorded);
    vm.setNonceUnsafe(address(caller), 0);

    vm.expectRevert(
      bytes(
        string.concat(
          "BootstrapFactory: a factory is already recorded for ",
          ALIAS_BLOCKED,
          " - set ALLOW_FACTORY_REPLACE=true to replace it"
        )
      )
    );
    // called for its expected revert; the return is irrelevant
    // forge-lint: disable-next-line(unused-return)
    caller.bootstrap(bootstrap, ALIAS_BLOCKED);

    Types.Deployment memory after_ = ConfigLib.readDeploymentOrEmpty(ALIAS_BLOCKED);
    assertEq(after_.factory, PREVIOUS_FACTORY, "recorded factory untouched");
    assertEq(after_.resolver, PREVIOUS_RESOLVER, "recorded resolver untouched");
  }

  function test_bootstrapFactory_run_recordsOnAnEmptyRecord() public {
    string memory path = ConfigLib.deploymentPath(ALIAS_FRESH);
    if (vm.exists(path)) vm.removeFile(path);
    vm.setNonceUnsafe(address(caller), 0);

    address factory = caller.bootstrap(bootstrap, ALIAS_FRESH);

    assertGt(factory.code.length, 0, "factory deployed");
    assertEq(ConfigLib.readDeploymentOrEmpty(ALIAS_FRESH).factory, factory, "factory recorded");
  }

  // ===========================================================================
  //  DeployResolver
  // ===========================================================================

  function test_checkResolverReplace_passesWithNoRecordedResolver() public view {
    resolverHarness.check(_record(PREVIOUS_FACTORY, address(0)), false);
  }

  function test_checkResolverReplace_revertsOnARecordedResolver() public {
    vm.expectRevert(
      bytes("DeployResolver: a resolver is already recorded for local - set ALLOW_RESOLVER_REPLACE=true to replace it")
    );
    resolverHarness.check(_record(PREVIOUS_FACTORY, PREVIOUS_RESOLVER), false);
  }

  function test_checkResolverReplace_waiverAllowsReplacing() public view {
    resolverHarness.check(_record(PREVIOUS_FACTORY, PREVIOUS_RESOLVER), true);
  }

  // ===========================================================================
  //  helpers
  // ===========================================================================

  function _record(
    address factory,
    address resolver
  ) internal pure returns (Types.Deployment memory deployment) {
    deployment.aliasName = ALIAS;
    deployment.factory = factory;
    deployment.resolver = resolver;
  }
}

/// @dev The deployer for run(): the test sets its nonce to 0. A pranked top-level call
///      would bump the pranked sender's nonce, and vm.broadcast rejects an active prank.
contract NonceZeroCaller {
  function bootstrap(
    BootstrapFactory script,
    string calldata chainAlias
  ) external returns (address) {
    return script.run(chainAlias);
  }
}

contract FactoryHarness is BootstrapFactory {
  function check(
    Types.Deployment memory deployment,
    bool allowReplace
  ) external pure {
    _checkFactoryReplace(deployment, allowReplace);
  }
}

contract ResolverHarness is DeployResolver {
  function check(
    Types.Deployment memory deployment,
    bool allowReplace
  ) external pure {
    _checkResolverReplace(deployment, allowReplace);
  }
}
