// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {BpsFeeCommitteeVerifier} from "../../src/bps/BpsFeeCommitteeVerifier.sol";
import {BaseScript} from "../../src/lib/BaseScript.sol";
import {BpsConfigLib} from "../../src/lib/BpsConfigLib.sol";
import {ConfigLib} from "../../src/lib/ConfigLib.sol";
import {Types} from "../../src/lib/Types.sol";
import {IPriceAdapter} from "../../src/price-adapters/IPriceAdapter.sol";
import {console2} from "forge-std/console2.sol";

/// @title RemovePriceAdapter
/// @notice Stops ONE BpsFeeCommitteeVerifier (CHAIN + TAG) pricing one token:
///         `setPriceAdapter(token, address(0))`, staged only while the verifier still has
///         an adapter for it, so a re-run is a no-op. The adapter itself stays deployed
///         (it is ownerless and has nothing to switch off) and stays in
///         config/deployments/<alias>.json, which only the deploy scripts write.
/// @dev Config first: refuses while the verifier entry's `pricedTokens` in
///      config/operator/chains/<alias>.json still lists the token. Deleting that entry is
///      the intent: apply-bps-config stops registering the adapter, and DriftCheck reports
///      the verifier until the call staged here is on chain.
/// @dev Refuses to unregister on a verifier with requireAllTokensPriced on: getFee would
///      revert for every message carrying the token, blocking it on that verifier's
///      lanes. ALLOW_UNPRICED=true overrides (e.g. the token is being delisted).
///
/// Usage:
///   OUTPUT_MODE=SAFE forge script script/configure/RemovePriceAdapter.s.sol \
///     --sig "run(string,bytes4,address)" sepolia 0x00020001 <token> --rpc-url $SEPOLIA_RPC_URL
///   (EOA path: OUTPUT_MODE=EOA + --broadcast --aws)
contract RemovePriceAdapter is BaseScript {
  function run(
    string calldata chainAlias,
    bytes4 versionTag,
    address token
  ) external {
    require(versionTag != bytes4(0), "RemovePriceAdapter: versionTag cannot be zero");
    require(token != address(0), "RemovePriceAdapter: token must be non-zero");
    _initOutput(chainAlias);

    Types.Deployment memory deployment = ConfigLib.readDeployment(chainAlias);
    BpsConfigLib.requireBpsVerifier(deployment, versionTag);
    address verifier = ConfigLib.verifierByTag(deployment, versionTag);
    _assertReachable(verifier, "verifier");
    requireUndeclared(BpsConfigLib.readVerifierPolicies(chainAlias), chainAlias, versionTag, token);

    console2.log("[RemovePriceAdapter] chain:", chainAlias);
    console2.log("  versionTag:", ConfigLib.tagToString(versionTag));
    console2.log("  target verifier:", verifier);
    console2.log("  token:", token);

    Call[] memory calls = callsFor(verifier, token, vm.envOr("ALLOW_UNPRICED", false));
    if (calls.length != 0 && outputMode == OutputMode.SAFE) requireExecutorIsCurrentOwner(verifier, outputSafeAddress);
    _stageMany(calls);
    _flush(
      string.concat(
        "remove-price-adapter-", chainAlias, "-", ConfigLib.tagToString(versionTag), "-", vm.toString(token)
      )
    );
  }

  /// @notice setPriceAdapter(token, 0) while `verifier` still has an adapter for `token`;
  ///         empty once it does not.
  function callsFor(
    address verifier,
    address token,
    bool allowUnpriced
  ) public view returns (Call[] memory calls) {
    BpsFeeCommitteeVerifier bps = BpsFeeCommitteeVerifier(verifier);
    address current = address(bps.getPriceAdapter(token));
    if (current == address(0)) {
      console2.log("[RemovePriceAdapter] nothing to do: the verifier has no adapter registered for the token");
      return calls;
    }
    bool strict = bps.requireAllTokensPriced();
    require(
      allowUnpriced || !strict,
      string.concat(
        "RemovePriceAdapter: the verifier has requireAllTokensPriced on - unregistering ",
        vm.toString(token),
        " makes getFee revert for every message carrying it; set ALLOW_UNPRICED=true to proceed anyway"
      )
    );
    if (strict) {
      console2.log(
        "  WARN requireAllTokensPriced is on: getFee will revert for messages carrying the token, waived by ALLOW_UNPRICED"
      );
    }
    console2.log("[RemovePriceAdapter] STAGED: unregister adapter", current);
    calls = new Call[](1);
    calls[0] = Call({
      to: verifier,
      value: 0,
      data: abi.encodeCall(BpsFeeCommitteeVerifier.setPriceAdapter, (token, IPriceAdapter(address(0))))
    });
  }

  /// @notice Reverts while the verifier entry for `versionTag` still lists `token` in its
  ///         `pricedTokens`: the declaration is the intent, so it goes first.
  function requireUndeclared(
    BpsConfigLib.VerifierBpsPolicy[] memory policies,
    string memory chainAlias,
    bytes4 versionTag,
    address token
  ) public pure {
    require(
      BpsConfigLib.adapterFor(BpsConfigLib.pricedTokensFor(policies, versionTag), token) == address(0),
      string.concat(
        "RemovePriceAdapter: ",
        ConfigLib.operatorPath(chainAlias),
        " still lists token ",
        vm.toString(token),
        " in pricedTokens of verifier ",
        ConfigLib.tagToString(versionTag),
        " - delete it first (config is the intent this script applies)"
      )
    );
  }
}
