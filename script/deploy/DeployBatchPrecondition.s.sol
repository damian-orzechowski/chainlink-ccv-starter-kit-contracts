// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ConfigLib} from "../../src/lib/ConfigLib.sol";
import {Types} from "../../src/lib/Types.sol";
import {BatchPrecondition} from "../../src/safe/BatchPrecondition.sol";
import {CREATE2Factory} from "@chainlink/contracts-ccip/contracts/CREATE2Factory.sol";
import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";

/// @title DeployBatchPrecondition
/// @notice Deploys BatchPrecondition through the recorded CREATE2 factory and records it.
///         SAFE batches that rewrite a verifier's remote chain config check it first, so a
///         batch exported before a pause or an allowlist change cannot undo it later.
/// @dev No constructor arguments and no owner: the initcode is the creation bytecode, so
///      with the repo-wide `resolverSalt` it lands at the same address on every chain that
///      shares the factory. Deploy with the default (release) profile, as for the resolver.
/// @dev Idempotent: when the contract is already at the predicted address (deployed by an
///      earlier run whose record was not written), it is recorded without redeploying.
///
/// Usage:
///   forge script script/deploy/DeployBatchPrecondition.s.sol \
///     --sig "run(string)" sepolia --rpc-url $SEPOLIA_RPC_URL --broadcast --aws
contract DeployBatchPrecondition is Script {
  function run(
    string calldata chainAlias
  ) external returns (address precondition) {
    // CREATE2 makes a wrong-chain deploy succeed at the expected address, so verify first.
    Types.ChainConfig memory chainConfig = ConfigLib.readChain(chainAlias);
    ConfigLib.assertChainMatches(chainConfig, chainAlias);
    bytes32 salt = ConfigLib.readResolverSalt();
    Types.Deployment memory deployment = ConfigLib.readDeploymentOrEmpty(chainAlias);
    require(
      deployment.factory != address(0), "DeployBatchPrecondition: factory not recorded; run BootstrapFactory first"
    );

    bytes memory creationCode = type(BatchPrecondition).creationCode;
    address predicted = CREATE2Factory(deployment.factory).computeAddress(creationCode, salt);
    console2.log("[DeployBatchPrecondition] chain:", chainAlias);
    console2.log("  factory:", deployment.factory);
    console2.log("  predicted BatchPrecondition:", predicted);

    if (predicted.code.length != 0) {
      precondition = predicted;
      console2.log("  already deployed at the predicted address: recording it");
    } else {
      vm.broadcast();
      precondition = CREATE2Factory(deployment.factory).createAndCall(creationCode, salt, new bytes[](0));
      require(precondition == predicted, "DeployBatchPrecondition: deployed address != predicted (determinism broken)");
      console2.log("  BatchPrecondition deployed:", precondition);
    }

    deployment.batchPrecondition = precondition;
    deployment.batchPreconditionSalt = salt;
    if (ConfigLib.isDryRun()) {
      console2.log("  DRY RUN: nothing deployed, record NOT written - re-run with --broadcast");
      return precondition;
    }
    ConfigLib.writeDeployment(deployment);
    console2.log("  recorded ->", ConfigLib.deploymentPath(chainAlias));
  }
}
