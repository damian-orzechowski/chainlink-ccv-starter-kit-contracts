// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ConfigLib} from "../../src/lib/ConfigLib.sol";
import {Types} from "../../src/lib/Types.sol";
import {CREATE2Factory} from "@chainlink/contracts-ccip/contracts/CREATE2Factory.sol";
import {VersionedVerifierResolver} from "@chainlink/contracts-ccip/contracts/ccvs/VersionedVerifierResolver.sol";
import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";

/// @title DeployResolver
/// @notice Deploys the VersionedVerifierResolver via CREATE2 with a
///         FIXED salt so it gets the SAME address on every chain, makes the deployer its
///         owner, and proposes ownership to the CONFIGURED resolver owner
///         (config/operator/chains/<alias>.json `resolver.roles.owner`).
///
/// @dev The resolver has NO constructor arguments, so its CREATE2 initcode is just the
///      creation bytecode: nothing per-chain can perturb the address (only the salt +
///      compiler settings). The salt is the repo-wide `resolverSalt` in config/operator.json;
///      deploy with the default (release) profile so the bytecode matches everywhere.
///
/// @dev Ownership. The factory is the resolver's initial owner and can only propose a new
///      one, so it always proposes the deployer, which accepts in the same run:
///        - configured owner == deployer: nothing more to do.
///        - configured owner is another EOA / a Safe: the deployer proposes it. The
///          deployer stays the owner until that holder calls acceptOwnership() (via
///          script/ownership/AcceptOwnership or the handover batch).
///
/// @dev A resolver already on record reverts before anything is broadcast;
///      ALLOW_RESOLVER_REPLACE=true deploys and records a new one instead.
///
/// Usage:
///   OUTPUT_MODE=EOA forge script script/deploy/DeployResolver.s.sol \
///     --sig "run(string)" sepolia --rpc-url $SEPOLIA_RPC_URL --broadcast --aws
contract DeployResolver is Script {
  function run(
    string calldata chainAlias
  ) external returns (address resolver) {
    // CREATE2 makes a wrong-chain deploy succeed at the expected address, so verify first.
    Types.ChainConfig memory chainConfig = ConfigLib.readChain(chainAlias);
    ConfigLib.assertChainMatches(chainConfig, chainAlias);
    // The loader rejects a zero salt. Read before the roles and deployment: a config
    // fault should fail on itself.
    bytes32 salt = ConfigLib.readResolverSalt();
    Types.OperatorConfig memory operator = ConfigLib.readOperator(chainAlias);
    Types.Deployment memory deployment = ConfigLib.readDeploymentOrEmpty(chainAlias);

    require(deployment.factory != address(0), "DeployResolver: factory not recorded; run BootstrapFactory first");
    _checkResolverReplace(deployment, vm.envOr("ALLOW_RESOLVER_REPLACE", false));
    address configuredOwner = operator.resolver.roles.owner;
    require(configuredOwner != address(0), "DeployResolver: resolver.roles.owner unset");

    address deployer = msg.sender;

    console2.log("[DeployResolver] chain:", chainAlias);
    console2.log("  factory:", deployment.factory);

    resolver = _deployOwnedByDeployer(deployment.factory, salt, deployer);
    _proposeConfiguredOwner(resolver, deployer, configuredOwner);

    deployment.resolver = resolver;
    // No constructor args; the salt is the deploy-time input that fixed this address.
    deployment.resolverParams = Types.ResolverDeployParams({salt: salt, encodedArgs: ""});
    if (ConfigLib.isDryRun()) {
      console2.log("  DRY RUN: nothing deployed, record NOT written - re-run with --broadcast");
      return resolver;
    }
    ConfigLib.writeDeployment(deployment);
    console2.log("  recorded ->", ConfigLib.deploymentPath(chainAlias));
    console2.log("  ACTION: confirm this matches the resolver address on other chains.");
    console2.log("  ACTION: run set-fee-aggregator; the resolver's feeAggregator is unset until then.");
  }

  /// @dev Deploys the resolver and makes the deployer its owner.
  function _deployOwnedByDeployer(
    address factory,
    bytes32 salt,
    address deployer
  ) internal returns (address resolver) {
    bytes memory creationCode = type(VersionedVerifierResolver).creationCode;

    // Precompute the address so parity can be asserted after deployment.
    address predicted = CREATE2Factory(factory).computeAddress(creationCode, salt);
    console2.log("  predicted resolver:", predicted);

    vm.broadcast();
    resolver = CREATE2Factory(factory).createAndTransferOwnership(creationCode, salt, deployer);
    require(resolver == predicted, "DeployResolver: deployed address != predicted (determinism broken)");
    console2.log("  resolver deployed:", resolver);

    vm.broadcast();
    VersionedVerifierResolver(resolver).acceptOwnership();
    console2.log("  owner: deployer (accepted)");
  }

  /// @dev Proposes the configured owner from the deployer. Does nothing when the deployer
  ///      is the configured owner.
  function _proposeConfiguredOwner(
    address resolver,
    address deployer,
    address configuredOwner
  ) internal {
    if (configuredOwner == deployer) return;

    vm.broadcast();
    VersionedVerifierResolver(resolver).transferOwnership(configuredOwner);
    console2.log("  owner PROPOSED to configured resolver.roles.owner:", configuredOwner);
    console2.log("  (the deployer stays the owner until that holder calls acceptOwnership())");
  }

  /// @dev Reverts if the record already names a resolver, unless explicitly waived.
  function _checkResolverReplace(
    Types.Deployment memory deployment,
    bool allowReplace
  ) internal pure {
    if (deployment.resolver == address(0)) return;
    require(
      allowReplace,
      string.concat(
        "DeployResolver: a resolver is already recorded for ",
        deployment.aliasName,
        " - set ALLOW_RESOLVER_REPLACE=true to replace it"
      )
    );
    console2.log("  WARN replacing recorded resolver (ALLOW_RESOLVER_REPLACE):", deployment.resolver);
  }
}
