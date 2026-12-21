// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Vm} from "forge-std/Vm.sol";

/// @title ConfigSchemaLib
/// @notice The key set of every object in the `config/` JSON files, and the checks that
///         hold a file to it: an object carries no key outside its set, and a value that
///         must be an array or an object is one. The readers in ConfigLib call the
///         file-level check for their file before parsing it.
/// @dev Each set is one string of keys separated by ", ", used both for the lookup and
///      in the error message.
library ConfigSchemaLib {
  Vm private constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

  // config/operator.json
  string internal constant OPERATOR_FILE_KEYS = "resolverSalt, versionTags";
  string internal constant VERSION_TAG_KEYS = "tag, description";

  // config/chains/<alias>.json
  string internal constant CHAIN_FILE_KEYS =
    "alias, chainId, chainSelector, router, rmn, feeTokens, explorerAddressPath";

  // config/operator/lanes/<lane>.json
  string internal constant LANE_FILE_KEYS =
    "name, source, dest, versionTag, remoteChainConfig, allowlist, bpsFeeConfig";
  string internal constant LANE_END_KEYS = "alias, chainSelector";
  string internal constant REMOTE_CHAIN_CONFIG_KEYS = "router, feeUSDCents, gasForVerification, payloadSizeBytes";
  string internal constant LANE_ALLOWLIST_KEYS = "allowlistEnabled, allowedSenders";
  string internal constant BPS_FEE_CONFIG_KEYS = "enabled, feeBps, minFeeUSDCents, capUSDCents";

  // config/operator/chains/<alias>.json
  string internal constant OPERATOR_CHAIN_FILE_KEYS = "alias, verifiers, resolver, factory, priceAdapters";
  string internal constant VERIFIER_CONFIG_KEYS =
    "versionTag, allowedFinality, storageLocations, signatureConfig, roles, requireAllTokensPriced, pricedTokens";
  string internal constant ALLOWED_FINALITY_KEYS = "allowSafeTag, minBlockDepth";
  string internal constant SIGNATURE_CONFIG_KEYS = "threshold, signers";
  string internal constant VERIFIER_ROLES_KEYS = "owner, storageLocationsAdmin, allowlistAdmin, feeAggregator";
  string internal constant PRICED_TOKEN_KEYS = "token, adapter";
  string internal constant ROLES_ONLY_KEYS = "roles";
  string internal constant RESOLVER_ROLES_KEYS = "owner, feeAggregator";
  string internal constant FACTORY_ROLES_KEYS = "owner, allowlist";
  string internal constant L1_PRICE_ADAPTER_KEYS = "contract, token, usdFeed, usdMaxStaleness";
  string internal constant L2_PRICE_ADAPTER_KEYS =
    "contract, token, usdFeed, usdMaxStaleness, rateFeed, rateMaxStaleness, sequencerUptimeFeed, gracePeriod";

  // config/deployments/<alias>.json
  string internal constant DEPLOYMENT_FILE_KEYS =
    "alias, factory, resolver, verifiers, priceAdapters, batchPrecondition";
  string internal constant FACTORY_RECORD_KEYS = "address, deployer, args, encodedArgs";
  string internal constant FACTORY_ARGS_KEYS = "allowList";
  string internal constant RESOLVER_RECORD_KEYS = "address, salt, args, encodedArgs";
  string internal constant NO_KEYS = "";
  string internal constant VERIFIER_RECORD_KEYS = "versionTag, address, contract, args, encodedArgs";
  string internal constant VERIFIER_ARGS_KEYS = "feeAggregator, allowlistAdmin, storageLocations, rmn";
  string internal constant ADAPTER_RECORD_KEYS = "contract, address, args, encodedArgs";
  string internal constant ADAPTER_ARGS_KEYS =
    "token, rateFeed, usdFeed, rateMaxStaleness, usdMaxStaleness, sequencerUptimeFeed, gracePeriod";
  string internal constant BATCH_PRECONDITION_KEYS = "address, salt";

  // --------------------------------------------------------------------------
  //  file-level checks
  // --------------------------------------------------------------------------

  function requireOperatorFile(
    string memory json,
    string memory path
  ) internal view {
    requireKeys(json, ".", OPERATOR_FILE_KEYS, path);
    uint256 count = arrayLength(json, ".versionTags", path);
    for (uint256 i = 0; i < count; ++i) {
      _keysIfPresent(json, _at(".versionTags", i), VERSION_TAG_KEYS, path);
    }
  }

  function requireChainFile(
    string memory json,
    string memory path
  ) internal view {
    requireKeys(json, ".", CHAIN_FILE_KEYS, path);
    arrayLength(json, ".feeTokens", path);
  }

  function requireLaneFile(
    string memory json,
    string memory path
  ) internal view {
    requireKeys(json, ".", LANE_FILE_KEYS, path);
    _keysIfPresent(json, ".source", LANE_END_KEYS, path);
    _keysIfPresent(json, ".dest", LANE_END_KEYS, path);
    _keysIfPresent(json, ".remoteChainConfig", REMOTE_CHAIN_CONFIG_KEYS, path);
    _keysIfPresent(json, ".allowlist", LANE_ALLOWLIST_KEYS, path);
    arrayLength(json, ".allowlist.allowedSenders", path);
    _keysIfPresent(json, ".bpsFeeConfig", BPS_FEE_CONFIG_KEYS, path);
  }

  /// @dev A priceAdapters entry's keys depend on its `contract`, so its reader checks
  ///      them (`L1_PRICE_ADAPTER_KEYS` / `L2_PRICE_ADAPTER_KEYS`); this checks the shape.
  function requireOperatorChainFile(
    string memory json,
    string memory path
  ) internal view {
    requireKeys(json, ".", OPERATOR_CHAIN_FILE_KEYS, path);

    uint256 count = arrayLength(json, ".verifiers", path);
    for (uint256 i = 0; i < count; ++i) {
      string memory key = _at(".verifiers", i);
      _keysIfPresent(json, key, VERIFIER_CONFIG_KEYS, path);
      _keysIfPresent(json, string.concat(key, ".allowedFinality"), ALLOWED_FINALITY_KEYS, path);
      arrayLength(json, string.concat(key, ".storageLocations"), path);
      _keysIfPresent(json, string.concat(key, ".signatureConfig"), SIGNATURE_CONFIG_KEYS, path);
      arrayLength(json, string.concat(key, ".signatureConfig.signers"), path);
      _keysIfPresent(json, string.concat(key, ".roles"), VERIFIER_ROLES_KEYS, path);
      uint256 priced = arrayLength(json, string.concat(key, ".pricedTokens"), path);
      for (uint256 j = 0; j < priced; ++j) {
        _keysIfPresent(json, _at(string.concat(key, ".pricedTokens"), j), PRICED_TOKEN_KEYS, path);
      }
    }

    _keysIfPresent(json, ".resolver", ROLES_ONLY_KEYS, path);
    _keysIfPresent(json, ".resolver.roles", RESOLVER_ROLES_KEYS, path);
    _keysIfPresent(json, ".factory", ROLES_ONLY_KEYS, path);
    _keysIfPresent(json, ".factory.roles", FACTORY_ROLES_KEYS, path);
    arrayLength(json, ".factory.roles.allowlist", path);

    count = arrayLength(json, ".priceAdapters", path);
    for (uint256 i = 0; i < count; ++i) {
      objectKeys(json, _at(".priceAdapters", i), path);
    }
  }

  function requireDeploymentFile(
    string memory json,
    string memory path
  ) internal view {
    requireKeys(json, ".", DEPLOYMENT_FILE_KEYS, path);
    _keysIfPresent(json, ".factory", FACTORY_RECORD_KEYS, path);
    _keysIfPresent(json, ".factory.args", FACTORY_ARGS_KEYS, path);
    arrayLength(json, ".factory.args.allowList", path);
    _keysIfPresent(json, ".resolver", RESOLVER_RECORD_KEYS, path);
    _keysIfPresent(json, ".resolver.args", NO_KEYS, path);

    uint256 count = arrayLength(json, ".verifiers", path);
    for (uint256 i = 0; i < count; ++i) {
      string memory key = _at(".verifiers", i);
      _keysIfPresent(json, key, VERIFIER_RECORD_KEYS, path);
      _keysIfPresent(json, string.concat(key, ".args"), VERIFIER_ARGS_KEYS, path);
      arrayLength(json, string.concat(key, ".args.storageLocations"), path);
    }

    count = arrayLength(json, ".priceAdapters", path);
    for (uint256 i = 0; i < count; ++i) {
      string memory key = _at(".priceAdapters", i);
      _keysIfPresent(json, key, ADAPTER_RECORD_KEYS, path);
      _keysIfPresent(json, string.concat(key, ".args"), ADAPTER_ARGS_KEYS, path);
    }

    _keysIfPresent(json, ".batchPrecondition", BATCH_PRECONDITION_KEYS, path);
  }

  // --------------------------------------------------------------------------
  //  building blocks
  // --------------------------------------------------------------------------

  /// @notice Reverts unless `key` is an object whose every key is in `allowed`.
  function requireKeys(
    string memory json,
    string memory key,
    string memory allowed,
    string memory path
  ) internal view {
    string[] memory keys = objectKeys(json, key, path);
    for (uint256 i = 0; i < keys.length; ++i) {
      require(
        _listed(allowed, keys[i]),
        string.concat(
          "ConfigLib: ",
          path,
          " has unknown key '",
          keys[i],
          "' at ",
          key,
          bytes(allowed).length == 0 ? " - it takes no keys" : string.concat(" - keys are ", allowed)
        )
      );
    }
  }

  /// @notice The keys of the object at `key`. Reverts when `key` is absent or not an object.
  function objectKeys(
    string memory json,
    string memory key,
    string memory path
  ) internal view returns (string[] memory keys) {
    require(vm.keyExistsJson(json, key), string.concat("ConfigLib: ", path, " has no ", key));
    try vm.parseJsonKeys(json, key) returns (string[] memory found) {
      keys = found;
    } catch {
      revert(string.concat("ConfigLib: ", key, " in ", path, " must be an object"));
    }
  }

  /// @notice The length of the array at `key`; 0 when `key` is absent. Reverts when
  ///         `key` holds an object or a scalar.
  function arrayLength(
    string memory json,
    string memory key,
    string memory path
  ) internal view returns (uint256 count) {
    if (!vm.keyExistsJson(json, key)) return 0;
    require(
      !_isObject(json, key) && !_isScalar(json, key),
      string.concat("ConfigLib: ", key, " in ", path, " must be an array")
    );
    while (vm.keyExistsJson(json, _at(key, count))) {
      ++count;
    }
  }

  /// @dev `requireKeys` when `key` is present. Whether a key is required is the reader's check.
  function _keysIfPresent(
    string memory json,
    string memory key,
    string memory allowed,
    string memory path
  ) private view {
    if (vm.keyExistsJson(json, key)) requireKeys(json, key, allowed, path);
  }

  function _isObject(
    string memory json,
    string memory key
  ) private pure returns (bool) {
    try vm.parseJsonKeys(json, key) returns (string[] memory) {
      return true;
    } catch {
      return false;
    }
  }

  /// @dev parseJsonString accepts every scalar (string, number, bool, null) and
  ///      rejects arrays and objects.
  function _isScalar(
    string memory json,
    string memory key
  ) private pure returns (bool) {
    try vm.parseJsonString(json, key) returns (string memory) {
      return true;
    } catch {
      return false;
    }
  }

  function _at(
    string memory key,
    uint256 index
  ) private pure returns (string memory) {
    return string.concat(key, "[", vm.toString(index), "]");
  }

  function _listed(
    string memory allowed,
    string memory key
  ) private pure returns (bool) {
    return bytes(key).length != 0 && _contains(string.concat(", ", allowed, ", "), string.concat(", ", key, ", "));
  }

  function _contains(
    string memory text,
    string memory needle
  ) private pure returns (bool) {
    bytes memory textBytes = bytes(text);
    bytes memory needleBytes = bytes(needle);
    if (needleBytes.length > textBytes.length) return false;
    for (uint256 i = 0; i <= textBytes.length - needleBytes.length; ++i) {
      bool matched = true;
      for (uint256 j = 0; j < needleBytes.length; ++j) {
        if (textBytes[i + j] != needleBytes[j]) {
          matched = false;
          break;
        }
      }
      if (matched) return true;
    }
    return false;
  }
}
