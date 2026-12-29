// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {DeployVerifier} from "../../script/deploy/DeployVerifier.s.sol";
import {ConfigLib} from "../../src/lib/ConfigLib.sol";
import {Types} from "../../src/lib/Types.sol";
import {MockERC20} from "../mocks/MockERC20.sol";
import {CommitteeVerifierSetup} from "./CommitteeVerifierSetup.t.sol";

contract FactoryGuardHarness {
  function check(
    Types.Deployment memory deployment
  ) external view {
    ConfigLib.requireFactoryBootstrapped(deployment, "DeployX");
  }
}

/// @notice L-31: the deploy guards that run before any CREATE is broadcast.
contract DeployGuardsTest is CommitteeVerifierSetup {
  DeployVerifier internal script;
  FactoryGuardHarness internal guard;
  MockERC20 internal token;

  function setUp() public override {
    super.setUp();
    script = new DeployVerifier();
    guard = new FactoryGuardHarness();
    token = new MockERC20("Fee Token", "FEE");
  }

  // ---- factory: nonce-0 parity ----

  function test_factoryGuard_passesOnceBootstrapped() public view {
    guard.check(_fixtureDeployment("zz-scratch-guards"));
  }

  /// @dev The finding's case: a price adapter or verifier deployed first on a fresh chain
  ///      would take the deployer's nonce 0 from BootstrapFactory.
  function test_factoryGuard_refusesBeforeBootstrap() public {
    Types.Deployment memory fresh;
    fresh.aliasName = "zz-scratch-fresh";
    vm.expectRevert(
      bytes(
        "DeployX: no factory recorded for zz-scratch-fresh - run make bootstrap-factory first. It must be the"
        " deployer's first transaction (nonce 0) on the chain, and this deploy would use that nonce up, breaking"
        " cross-chain address parity for good"
      )
    );
    guard.check(fresh);
  }

  function test_factoryGuard_refusesACodelessRecord() public {
    Types.Deployment memory deployment = _fixtureDeployment("zz-scratch-guards");
    deployment.factory = address(0xFAC7);
    vm.expectRevert(
      bytes(
        string.concat(
          "DeployX: no code at the recorded factory ",
          vm.toString(address(0xFAC7)),
          " - wrong --rpc-url, or a stale record?"
        )
      )
    );
    guard.check(deployment);
  }

  // ---- rmn: immutable constructor argument ----

  function test_rmnGuard_passesWithCode() public view {
    script.requireRmnDeployed(address(token));
  }

  function test_rmnGuard_refusesACodelessAddress() public {
    vm.expectRevert(
      bytes(
        string.concat(
          "DeployVerifier: no code at rmn ",
          vm.toString(RMN),
          " in config/chains - wrong address, or wrong --rpc-url? It is immutable on the verifier"
        )
      )
    );
    script.requireRmnDeployed(RMN);
  }

  // ---- ALLOW_TAG_REPLACE: no stranded fees ----

  function _tokens() internal view returns (address[] memory tokens) {
    tokens = new address[](3);
    tokens[0] = address(0x60057); // codeless: skipped
    tokens[1] = address(resolver); // not an ERC20: skipped
    tokens[2] = address(token);
  }

  function test_feeGuard_passesWhenNothingIsHeld() public view {
    script.requireNoFeeBalance(address(verifier), _tokens(), VERSION_TAG);
  }

  function test_feeGuard_passesForACodelessPrevious() public {
    token.mint(address(0xBEEF), 1);
    script.requireNoFeeBalance(address(0xBEEF), _tokens(), VERSION_TAG);
  }

  function test_feeGuard_refusesWhileFeesAreHeld() public {
    token.mint(address(verifier), 5);
    vm.expectRevert(
      bytes(
        string.concat(
          "DeployVerifier: the verifier recorded for tag 0x00010001 (",
          vm.toString(address(verifier)),
          ") still holds 5 of fee token ",
          vm.toString(address(token)),
          " - sweep it first (make sweep-fees): replacing the tag drops it from the record, and the sweep only"
          " reaches recorded verifiers"
        )
      )
    );
    script.requireNoFeeBalance(address(verifier), _tokens(), VERSION_TAG);
  }
}
