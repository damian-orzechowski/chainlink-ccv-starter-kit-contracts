// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {BpsFeeCommitteeVerifier} from "../bps/BpsFeeCommitteeVerifier.sol";
import {BpsFeeConfig} from "../bps/BpsFeeConfig.sol";
import {ConfigLib} from "./ConfigLib.sol";
import {Types} from "./Types.sol";
import {Vm} from "forge-std/Vm.sol";

/// @title BpsConfigLib
/// @notice Loads the settings only a BpsFeeCommitteeVerifier has, kept apart from the
///         stock CommitteeVerifier config so that path is unchanged:
///           - `bpsFeeConfig`, an optional block in a lane file: the fee policy the
///             SOURCE verifier applies for the lane's destination (setFeeConfig).
///           - `requireAllTokensPriced`, an optional bool on a verifier entry in
///             config/operator/chains/<alias>.json (setRequireAllTokensPriced).
///           - `pricedTokens`, an optional list on the same verifier entry: each token
///             that verifier prices and the adapter it uses (setPriceAdapters).
///         What an adapter is built from is declared apart, in the chain's
///         `priceAdapters[]`, and where it was deployed is recorded by the deploy script.
/// @dev All three keys are optional and the standard loaders never read them. Absent
///      means the contract's default: fee policy disabled (all zero),
///      requireAllTokensPriced false, no adapter registered. That is also what DriftCheck
///      expects on-chain when the key is absent.
library BpsConfigLib {
  Vm private constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

  /// @dev The deployment record's `contract` for a bps verifier (DeployBpsVerifier).
  string internal constant BPS_VERIFIER_CONTRACT = "BpsFeeCommitteeVerifier";
  uint16 internal constant MAX_FEE_BPS = 10_000;

  /// @dev One lane's declared bps fee policy, with the lane identity it applies under:
  ///      the SOURCE chain's verifier for `versionTag`, keyed by the DEST selector.
  struct LaneBpsFee {
    string laneName;
    string sourceAlias;
    uint64 destSelector;
    bytes4 versionTag;
    BpsFeeConfig fee; // all zero when the lane declares no bpsFeeConfig
  }

  /// @dev One token a verifier prices, and the IPriceAdapter it uses for it.
  struct PricedToken {
    address token;
    address adapter;
  }

  /// @dev One verifier entry's bps posture.
  struct VerifierBpsPolicy {
    bytes4 versionTag;
    bool requireAllTokensPriced;
    PricedToken[] pricedTokens; // tokens unique per verifier
  }

  // --------------------------------------------------------------------------
  //  lanes: bpsFeeConfig
  // --------------------------------------------------------------------------

  /// @notice Every real lane's bps fee policy, in ConfigLib.listLanes() order.
  function readLaneBpsFees() internal view returns (LaneBpsFee[] memory fees) {
    return readLaneBpsFeesByPaths(ConfigLib.listLanes());
  }

  /// @notice `readLaneBpsFees` without the chain-file and same-direction checks. For
  ///         DriftCheck, which reports both as drift.
  function readLaneBpsFeesUnchecked() internal view returns (LaneBpsFee[] memory fees) {
    string[] memory paths = ConfigLib.listLanes();
    fees = new LaneBpsFee[](paths.length);
    for (uint256 i = 0; i < paths.length; ++i) {
      fees[i] = readLaneBpsFeeByPath(paths[i]);
    }
  }

  /// @notice The bps fee policy of each lane at `paths`, each lane checked with
  ///         `ConfigLib.requireLaneMatchesChains`. Reverts when two files declare the
  ///         same direction (see `ConfigLib.requireUniqueDirections`).
  function readLaneBpsFeesByPaths(
    string[] memory paths
  ) internal view returns (LaneBpsFee[] memory fees) {
    Types.LaneConfig[] memory lanes = ConfigLib.readLanesByPaths(paths);
    ConfigLib.requireUniqueDirections(lanes, paths);
    fees = new LaneBpsFee[](paths.length);
    for (uint256 i = 0; i < paths.length; ++i) {
      fees[i] = _laneBpsFee(lanes[i], paths[i]);
    }
  }

  /// @dev The lane identity comes from the standard loader, so a lane that does not load
  ///      there does not load here either.
  function readLaneBpsFeeByPath(
    string memory path
  ) internal view returns (LaneBpsFee memory entry) {
    return _laneBpsFee(ConfigLib.readLaneByPath(path), path);
  }

  function _laneBpsFee(
    Types.LaneConfig memory lane,
    string memory path
  ) private view returns (LaneBpsFee memory entry) {
    entry.laneName = lane.name;
    entry.sourceAlias = lane.source.aliasName;
    entry.destSelector = lane.dest.chainSelector;
    entry.versionTag = lane.versionTag;
    entry.fee = _parseFeeConfig(vm.readFile(path), path);
  }

  /// @dev Strict when present: all four keys, nothing else, each a uint16, and the same
  ///      bounds setFeeConfig enforces, so a bad policy fails at load, not on-chain.
  function _parseFeeConfig(
    string memory json,
    string memory path
  ) private view returns (BpsFeeConfig memory fee) {
    string memory key = ".bpsFeeConfig";
    if (!vm.keyExistsJson(json, key)) return fee;

    string[] memory keys = vm.parseJsonKeys(json, key);
    for (uint256 i = 0; i < keys.length; ++i) {
      string memory k = keys[i];
      require(
        _eq(k, "enabled") || _eq(k, "feeBps") || _eq(k, "minFeeUSDCents") || _eq(k, "capUSDCents"),
        string.concat(
          "BpsConfigLib: bpsFeeConfig in ",
          path,
          " has unknown key '",
          k,
          "' - keys are enabled, feeBps, minFeeUSDCents, capUSDCents"
        )
      );
    }
    fee.enabled = vm.parseJsonBool(json, _required(json, key, "enabled", path));
    fee.feeBps = _toUint16(vm.parseJsonUint(json, _required(json, key, "feeBps", path)), "feeBps", path);
    fee.minFeeUSDCents =
      _toUint16(vm.parseJsonUint(json, _required(json, key, "minFeeUSDCents", path)), "minFeeUSDCents", path);
    fee.capUSDCents = _toUint16(vm.parseJsonUint(json, _required(json, key, "capUSDCents", path)), "capUSDCents", path);

    string memory err = feeConfigError(fee);
    require(bytes(err).length == 0, string.concat("BpsConfigLib: bpsFeeConfig in ", path, ": ", err));
  }

  /// @notice Why setFeeConfig would reject `fee`, or "" when it would accept it. Same
  ///         rules, same order as BpsFeeCommitteeVerifier.setFeeConfig. The remaining
  ///         on-chain rule (an enabled policy needs the destination's remote chain config)
  ///         depends on chain state and is checked by ApplyBpsFeeConfig.
  function feeConfigError(
    BpsFeeConfig memory fee
  ) internal pure returns (string memory) {
    if (fee.enabled && fee.minFeeUSDCents == 0) return "minFeeUSDCents must be non-zero when enabled";
    if (fee.feeBps > MAX_FEE_BPS) return "feeBps must be <= 10000 (100%)";
    if (fee.capUSDCents < fee.minFeeUSDCents) return "capUSDCents must be >= minFeeUSDCents";
    return "";
  }

  function feeConfigEq(
    BpsFeeConfig memory a,
    BpsFeeConfig memory b
  ) internal pure returns (bool) {
    return a.enabled == b.enabled && a.feeBps == b.feeBps && a.minFeeUSDCents == b.minFeeUSDCents
      && a.capUSDCents == b.capUSDCents;
  }

  /// @notice True when `fee` is anything but the contract default (disabled, all zero).
  function isDeclared(
    BpsFeeConfig memory fee
  ) internal pure returns (bool) {
    return fee.enabled || fee.feeBps != 0 || fee.minFeeUSDCents != 0 || fee.capUSDCents != 0;
  }

  // --------------------------------------------------------------------------
  //  operator: verifiers[].requireAllTokensPriced, verifiers[].pricedTokens
  // --------------------------------------------------------------------------

  /// @notice Each verifier entry's bps posture; empty when the chain has no operator file.
  ///         Reverts when the file declares another alias.
  function readVerifierPolicies(
    string memory aliasName
  ) internal view returns (VerifierBpsPolicy[] memory policies) {
    string memory path = ConfigLib.operatorPath(aliasName);
    if (!vm.exists(path)) return policies;
    return _readVerifierPolicies(ConfigLib.readOperator(aliasName), path);
  }

  function readVerifierPoliciesByPath(
    string memory path
  ) internal view returns (VerifierBpsPolicy[] memory policies) {
    return _readVerifierPolicies(ConfigLib.readOperatorByPath(path), path);
  }

  /// @dev Indexes match the standard loader's `verifiers`, which supplies the tags.
  function _readVerifierPolicies(
    Types.OperatorConfig memory operator,
    string memory path
  ) private view returns (VerifierBpsPolicy[] memory policies) {
    string memory json = vm.readFile(path);
    policies = new VerifierBpsPolicy[](operator.verifiers.length);
    for (uint256 i = 0; i < operator.verifiers.length; ++i) {
      policies[i].versionTag = operator.verifiers[i].versionTag;
      string memory key = string.concat(".verifiers[", vm.toString(i), "].requireAllTokensPriced");
      if (vm.keyExistsJson(json, key)) policies[i].requireAllTokensPriced = vm.parseJsonBool(json, key);
      policies[i].pricedTokens = _parsePricedTokens(json, string.concat(".verifiers[", vm.toString(i), "]"), path);
    }
  }

  /// @dev Strict when present: each entry is exactly { token, adapter }, both non-zero,
  ///      and a token appears once per verifier.
  function _parsePricedTokens(
    string memory json,
    string memory verifierKey,
    string memory path
  ) private view returns (PricedToken[] memory priced) {
    uint256 count = 0;
    while (vm.keyExistsJson(json, _pricedTokenKey(verifierKey, count))) {
      ++count;
    }
    priced = new PricedToken[](count);
    for (uint256 i = 0; i < count; ++i) {
      string memory key = _pricedTokenKey(verifierKey, i);
      string[] memory keys = vm.parseJsonKeys(json, key);
      for (uint256 k = 0; k < keys.length; ++k) {
        require(
          _eq(keys[k], "token") || _eq(keys[k], "adapter"),
          string.concat(
            "BpsConfigLib: ", key, " in ", path, " has unknown key '", keys[k], "' - keys are token, adapter"
          )
        );
      }
      priced[i].token = vm.parseJsonAddress(json, _required(json, key, "token", path));
      priced[i].adapter = vm.parseJsonAddress(json, _required(json, key, "adapter", path));
      require(priced[i].token != address(0), string.concat("BpsConfigLib: zero token in ", key, " in ", path));
      require(priced[i].adapter != address(0), string.concat("BpsConfigLib: zero adapter in ", key, " in ", path));
      for (uint256 j = 0; j < i; ++j) {
        require(
          priced[j].token != priced[i].token,
          string.concat("BpsConfigLib: duplicate pricedTokens token ", vm.toString(priced[i].token), " in ", path)
        );
      }
    }
  }

  function _pricedTokenKey(
    string memory verifierKey,
    uint256 index
  ) private pure returns (string memory) {
    return string.concat(verifierKey, ".pricedTokens[", vm.toString(index), "]");
  }

  /// @notice The declared pricedTokens for `tag`; empty when not declared.
  function pricedTokensFor(
    VerifierBpsPolicy[] memory policies,
    bytes4 tag
  ) internal pure returns (PricedToken[] memory priced) {
    for (uint256 i = 0; i < policies.length; ++i) {
      if (policies[i].versionTag == tag) return policies[i].pricedTokens;
    }
  }

  /// @notice The adapter `priced` names for `token`; zero when it does not list the token.
  function adapterFor(
    PricedToken[] memory priced,
    address token
  ) internal pure returns (address) {
    for (uint256 i = 0; i < priced.length; ++i) {
      if (priced[i].token == token) return priced[i].adapter;
    }
    return address(0);
  }

  /// @notice The declared requireAllTokensPriced for `tag`; false when not declared.
  function requireAllTokensPricedFor(
    VerifierBpsPolicy[] memory policies,
    bytes4 tag
  ) internal pure returns (bool) {
    for (uint256 i = 0; i < policies.length; ++i) {
      if (policies[i].versionTag == tag) return policies[i].requireAllTokensPriced;
    }
    return false;
  }

  // --------------------------------------------------------------------------
  //  deployment record: which verifiers are bps verifiers
  // --------------------------------------------------------------------------

  /// @notice True when the record's `contract` names a BpsFeeCommitteeVerifier. Reads the
  ///         label only; `isBpsVerifier` asks the chain.
  function isRecordedAsBps(
    Types.VerifierDeployment memory entry
  ) internal pure returns (bool) {
    return _eq(ConfigLib.verifierContractName(entry.contractName), BPS_VERIFIER_CONTRACT);
  }

  /// @notice True when the verifier at `verifier` answers the BpsFeeCommitteeVerifier-only
  ///         `requireAllTokensPriced()`. Reverts when there is no code at `verifier`.
  function isLiveBps(
    address verifier
  ) internal view returns (bool) {
    require(
      verifier.code.length != 0,
      string.concat("BpsConfigLib: no code at verifier ", vm.toString(verifier), " - cannot tell its kind")
    );
    (bool ok, bytes memory ret) =
      verifier.staticcall(abi.encodeCall(BpsFeeCommitteeVerifier.requireAllTokensPriced, ()));
    return ok && ret.length == 32;
  }

  /// @notice True when the recorded verifier is a BpsFeeCommitteeVerifier on-chain.
  ///         Reverts when there is no code at its address.
  function isBpsVerifier(
    Types.VerifierDeployment memory entry
  ) internal view returns (bool) {
    return isLiveBps(entry.addr);
  }

  /// @notice Why the record's `contract` contradicts the on-chain kind, or "" when it does
  ///         not. Only the stock and BpsFeeCommitteeVerifier names are compared; any other
  ///         name is left to the chain.
  function kindMismatchError(
    Types.VerifierDeployment memory entry,
    bool liveIsBps
  ) internal pure returns (string memory) {
    string memory recorded = ConfigLib.verifierContractName(entry.contractName);
    bool recordedStock = _eq(recorded, ConfigLib.DEFAULT_VERIFIER_CONTRACT);
    bool recordedBps = _eq(recorded, BPS_VERIFIER_CONTRACT);
    if (liveIsBps == recordedBps || (!recordedStock && !recordedBps)) return "";
    return string.concat(
      "verifier ",
      ConfigLib.tagToString(entry.versionTag),
      " at ",
      vm.toString(entry.addr),
      " is recorded as ",
      recorded,
      " but is ",
      liveIsBps ? "a " : "not a ",
      BPS_VERIFIER_CONTRACT,
      " on-chain"
    );
  }

  /// @notice Reverts unless the verifier recorded for `tag` on this chain is a
  ///         BpsFeeCommitteeVerifier on-chain and its record does not say otherwise. The bps
  ///         setters do not exist on a stock CommitteeVerifier, so nothing may be built for one.
  function requireBpsVerifier(
    Types.Deployment memory deployment,
    bytes4 tag
  ) internal view {
    for (uint256 i = 0; i < deployment.verifiers.length; ++i) {
      if (deployment.verifiers[i].versionTag != tag) continue;
      bool liveIsBps = isBpsVerifier(deployment.verifiers[i]);
      string memory mismatch = kindMismatchError(deployment.verifiers[i], liveIsBps);
      require(bytes(mismatch).length == 0, string.concat("BpsConfigLib: ", mismatch));
      require(
        liveIsBps,
        string.concat(
          "BpsConfigLib: verifier ",
          ConfigLib.tagToString(tag),
          " on ",
          deployment.aliasName,
          " is not a ",
          BPS_VERIFIER_CONTRACT,
          " - bps settings apply only to a verifier deployed with make deploy-bps-verifier"
        )
      );
      return;
    }
    // Not recorded at all: same reason the other scripts give.
    ConfigLib.verifierByTag(deployment, tag);
  }

  /// @notice Reverts when bps settings are declared for a tag `deployment` records as a
  ///         stock CommitteeVerifier. An unrecorded tag passes: it may not be deployed yet.
  function requireBpsTargetIfDeclared(
    Types.Deployment memory deployment,
    bytes4 tag,
    string memory context
  ) internal pure {
    for (uint256 i = 0; i < deployment.verifiers.length; ++i) {
      if (deployment.verifiers[i].versionTag != tag || isRecordedAsBps(deployment.verifiers[i])) continue;
      revert(
        string.concat(
          context,
          " declares bps settings for tag ",
          ConfigLib.tagToString(tag),
          ", but ",
          ConfigLib.deploymentPath(deployment.aliasName),
          " records that verifier as ",
          ConfigLib.verifierContractName(deployment.verifiers[i].contractName)
        )
      );
    }
  }

  // --------------------------------------------------------------------------
  //  deployment record: a pricedTokens adapter address must be in it
  // --------------------------------------------------------------------------

  /// @notice True when the deployment record has the address `adapter`, recorded for `token`.
  function isRecordedAdapter(
    Types.Deployment memory deployment,
    address token,
    address adapter
  ) internal pure returns (bool) {
    for (uint256 i = 0; i < deployment.priceAdapters.length; ++i) {
      if (deployment.priceAdapters[i].addr == adapter && deployment.priceAdapters[i].args.token == token) return true;
    }
    return false;
  }

  /// @notice Requires each declared adapter address to be in the deployment record, recorded for
  ///         the same token.
  function requireRecordedAdapters(
    Types.Deployment memory deployment,
    PricedToken[] memory priced
  ) internal pure {
    for (uint256 i = 0; i < priced.length; ++i) {
      require(
        isRecordedAdapter(deployment, priced[i].token, priced[i].adapter),
        string.concat(
          "BpsConfigLib: pricedTokens adapter ",
          vm.toString(priced[i].adapter),
          " is not recorded for token ",
          vm.toString(priced[i].token),
          " in ",
          ConfigLib.deploymentPath(deployment.aliasName),
          " priceAdapters[] - list an adapter make deploy-price-adapter recorded for that token"
        )
      );
    }
  }

  // --------------------------------------------------------------------------
  //  helpers
  // --------------------------------------------------------------------------
  function _required(
    string memory json,
    string memory key,
    string memory field,
    string memory path
  ) private view returns (string memory full) {
    full = string.concat(key, ".", field);
    require(vm.keyExistsJson(json, full), string.concat("BpsConfigLib: missing ", full, " in ", path));
  }

  function _toUint16(
    uint256 value,
    string memory field,
    string memory path
  ) private pure returns (uint16) {
    require(
      value <= type(uint16).max, string.concat("BpsConfigLib: bpsFeeConfig.", field, " in ", path, " exceeds uint16")
    );
    // casting to 'uint16' is safe because the require above bounds `value`
    // forge-lint: disable-next-line(unsafe-typecast)
    return uint16(value);
  }

  function _eq(
    string memory a,
    string memory b
  ) private pure returns (bool) {
    return keccak256(bytes(a)) == keccak256(bytes(b));
  }
}
