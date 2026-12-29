// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

// vm.serializeX accumulates into the object; only the final call returns the JSON.
// forge-lint: disable-start(unused-return)

import {PriceFeedLib} from "../price-adapters/PriceFeedLib.sol";
import {ConfigSchemaLib} from "./ConfigSchemaLib.sol";
import {Types} from "./Types.sol";
import {BaseVerifier} from "@chainlink/contracts-ccip/contracts/ccvs/components/BaseVerifier.sol";
import {FinalityCodec} from "@chainlink/contracts-ccip/contracts/libraries/FinalityCodec.sol";
import {Vm, VmSafe} from "forge-std/Vm.sol";

/// @title ConfigLib
/// @notice Loads config-as-data JSON from `config/` into typed structs.
/// @dev Fields are read one-by-one (rather than abi.decode of a whole object) so
///      the loader is robust to JSON key ordering and to fields being added later.
///      Chain selectors are stored as JSON strings and parsed here, because they
///      exceed the 2^53 safe-integer range of most JSON tooling.
library ConfigLib {
  Vm private constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

  string private constant CHAINS_DIR = "config/chains/";
  string private constant LANES_DIR = "config/operator/lanes/";
  string private constant OPERATOR_DIR = "config/operator/chains/";
  string private constant DEPLOYMENTS_DIR = "config/deployments/";
  string private constant OPERATOR_PATH = "config/operator.json";
  /// @dev The implementation a verifier record names when it names none.
  string internal constant DEFAULT_VERIFIER_CONTRACT = "CommitteeVerifier";

  string internal constant BARE_VERIFIER_TARGET_ERROR =
    "ConfigLib: target 'verifier' needs a versionTag - use verifier:<versionTag> (e.g. verifier:0x00010001)";

  // --------------------------------------------------------------------------
  //  config/operator.json (the repo-wide operator file)
  // --------------------------------------------------------------------------
  /// @notice Every versionTag this repo uses, from config/operator.json. Tags are
  ///         CROSS-CHAIN identities (a lane's tag must match on both endpoints), so the
  ///         catalog is repo-wide, not per chain: one spelling everywhere.
  function readVersionTags() internal view returns (bytes4[] memory tags) {
    require(vm.exists(OPERATOR_PATH), string.concat("ConfigLib: missing ", OPERATOR_PATH));
    string memory json = vm.readFile(OPERATOR_PATH);
    ConfigSchemaLib.requireOperatorFile(json, OPERATOR_PATH);
    uint256 count = ConfigSchemaLib.arrayLength(json, ".versionTags", OPERATOR_PATH);
    tags = new bytes4[](count);
    for (uint256 i = 0; i < count; ++i) {
      bytes4 tag = _parseVersionTag(json, string.concat(".versionTags[", vm.toString(i), "].tag"), OPERATOR_PATH);
      for (uint256 j = 0; j < i; ++j) {
        require(
          tags[j] != tag, string.concat("ConfigLib: duplicate versionTag ", tagToString(tag), " in ", OPERATOR_PATH)
        );
      }
      tags[i] = tag;
    }
  }

  /// @notice The CREATE2 salt the resolver uses on every chain, from config/operator.json.
  ///         One repo-wide value: the resolver lands on the same address everywhere only
  ///         if the salt is identical.
  function readResolverSalt() internal view returns (bytes32) {
    return readResolverSaltByPath(OPERATOR_PATH);
  }

  /// @dev A zero salt is the example file's unfilled state; every unfilled fork would
  ///      deploy to the same address, so it is rejected at load.
  function readResolverSaltByPath(
    string memory path
  ) internal view returns (bytes32 salt) {
    require(vm.exists(path), string.concat("ConfigLib: missing ", path));
    string memory json = vm.readFile(path);
    ConfigSchemaLib.requireOperatorFile(json, path);
    salt = vm.parseJsonBytes32(json, ".resolverSalt");
    require(
      salt != bytes32(0),
      string.concat("ConfigLib: resolverSalt in ", path, " is zero - set the repo-wide CREATE2 salt")
    );
  }

  /// @dev Parses a versionTag field and enforces the documented scheme: 2 bytes operator
  ///      id + 2 bytes version, both halves non-zero.
  function _parseVersionTag(
    string memory json,
    string memory key,
    string memory source
  ) private pure returns (bytes4 tag) {
    tag = _parseBytes4(json, key);
    // truncating to 'bytes2' is deliberate: each half of the tag is inspected separately
    // forge-lint: disable-next-item(unsafe-typecast)
    bool wellFormed = bytes2(tag) != bytes2(0) && bytes2(tag << 16) != bytes2(0);
    require(
      wellFormed,
      string.concat(
        "ConfigLib: versionTag ",
        tagToString(tag),
        " in ",
        source,
        " is malformed - scheme is 2-byte operator id + 2-byte version, both non-zero"
      )
    );
  }

  /// @notice Reverts unless `tag` is catalogued. Applied where a HUMAN introduces a tag
  ///         (the DeployVerifier argument, lane files); machine-written records are
  ///         cross-checked against the chain by DriftCheck instead.
  function requireKnownTag(
    bytes4 tag,
    string memory context
  ) internal view {
    bytes4[] memory tags = readVersionTags();
    for (uint256 i = 0; i < tags.length; ++i) {
      if (tags[i] == tag) return;
    }
    revert(
      string.concat(
        "ConfigLib: versionTag ",
        tagToString(tag),
        " (",
        context,
        ") is not catalogued in ",
        OPERATOR_PATH,
        " - add it there first"
      )
    );
  }

  // --------------------------------------------------------------------------
  //  chains
  // --------------------------------------------------------------------------
  function chainPath(
    string memory aliasName
  ) internal pure returns (string memory) {
    return string.concat(CHAINS_DIR, aliasName, ".json");
  }

  function readChain(
    string memory aliasName
  ) internal view returns (Types.ChainConfig memory) {
    return readChainByPath(chainPath(aliasName));
  }

  /// @notice Chain config if the file exists, else an empty struct (`chainId == 0`).
  /// @dev For callers that must tolerate an alias with no chain file, e.g. a test scope.
  function readChainOrEmpty(
    string memory aliasName
  ) internal view returns (Types.ChainConfig memory chainConfig) {
    string memory path = chainPath(aliasName);
    if (vm.exists(path)) return readChainByPath(path);
  }

  /// @dev The file is Chainlink's synced reference, so its key set is closed: a key the
  ///      sync does not own would be operator data in the wrong file.
  function readChainByPath(
    string memory path
  ) internal view returns (Types.ChainConfig memory chainConfig) {
    string memory json = vm.readFile(path);
    ConfigSchemaLib.requireChainFile(json, path);
    chainConfig.aliasName = vm.parseJsonString(json, ".alias");
    chainConfig.chainId = vm.parseJsonUint(json, ".chainId");
    chainConfig.chainSelector = _toUint64(vm.parseUint(vm.parseJsonString(json, ".chainSelector")), ".chainSelector");
    chainConfig.rmn = vm.parseJsonAddress(json, ".rmn");
    chainConfig.router = vm.parseJsonAddress(json, ".router");
    // [] is legal: fee scripts are a logged no-op on a chain with no fee tokens.
    chainConfig.feeTokens = vm.parseJsonAddressArray(json, ".feeTokens");
  }

  /// @dev Typed block, so the FinalityCodec encoding is generated rather than typed by hand.
  function _parseAllowedFinality(
    string memory json,
    string memory key,
    string memory path
  ) private view returns (Types.AllowedFinality memory finality) {
    require(vm.keyExistsJson(json, key), string.concat("ConfigLib: ", path, " has no ", key));
    if (vm.keyExistsJson(json, string.concat(key, ".allowSafeTag"))) {
      finality.allowSafeTag = vm.parseJsonBool(json, string.concat(key, ".allowSafeTag"));
    }
    if (vm.keyExistsJson(json, string.concat(key, ".minBlockDepth"))) {
      uint256 depth = vm.parseJsonUint(json, string.concat(key, ".minBlockDepth"));
      require(
        depth >= 1 && depth <= FinalityCodec.MAX_BLOCK_DEPTH,
        string.concat(
          "ConfigLib: allowedFinality.minBlockDepth in ",
          path,
          " must be 1..65535 - omit it to allow full finality only"
        )
      );
      // casting to 'uint16' is safe because the require above bounds `depth`
      // forge-lint: disable-next-line(unsafe-typecast)
      finality.minBlockDepth = uint16(depth);
    }
  }

  /// @notice Fail-fast chain-identity preflight: the named chain config must exist,
  ///         name itself consistently, and — when an RPC backs the run — match the
  ///         connected network. Call before deployment lookup, reads, or staging.
  /// @dev A valid config against the wrong RPC can pass every other check, so only the
  ///      connected network's own chainid settles which chain a run is acting on.
  function assertChain(
    string memory aliasName
  ) internal view {
    string memory path = chainPath(aliasName);
    require(vm.exists(path), string.concat("ConfigLib: no chain config at ", path));
    assertChainMatches(readChainByPath(path), aliasName);
  }

  /// @dev Split from assertChain for callers that already loaded the config (and tests).
  function assertChainMatches(
    Types.ChainConfig memory chainConfig,
    string memory aliasName
  ) internal view {
    require(
      _stringsEqual(chainConfig.aliasName, aliasName),
      string.concat("ConfigLib: ", chainPath(aliasName), " declares alias '", chainConfig.aliasName, "'")
    );
    require(chainConfig.chainId != 0, string.concat("ConfigLib: ", chainPath(aliasName), " has no chainId"));
    // Every script requires a live RPC (preflights and batch gating read chain state).
    // Without --rpc-url forge runs at 31337, so for a config expecting another chain an
    // unexpected 31337 almost always means the flag is missing — fail with that hint.
    // A config genuinely FOR 31337 (a local anvil chain) is compared like any other.
    require(
      block.chainid != 31337 || chainConfig.chainId == 31337,
      string.concat(
        "ConfigLib: chainid is 31337 but ",
        aliasName,
        " is chain ",
        vm.toString(chainConfig.chainId),
        " - no --rpc-url passed?"
      )
    );
    require(
      block.chainid == chainConfig.chainId,
      string.concat(
        "ConfigLib: connected to chain ",
        vm.toString(block.chainid),
        " but ",
        aliasName,
        " is chain ",
        vm.toString(chainConfig.chainId)
      )
    );
  }

  // --------------------------------------------------------------------------
  //  lanes
  // --------------------------------------------------------------------------
  function lanePath(
    string memory laneName
  ) internal pure returns (string memory) {
    return string.concat(LANES_DIR, laneName, ".json");
  }

  /// @notice Loads one lane by name.
  /// @dev The filename and the `name` field must agree. A mismatch is a config error, not
  ///      a lookup miss, so it fails with that reason rather than "no such lane".
  function readLane(
    string memory laneName
  ) internal view returns (Types.LaneConfig memory lane) {
    lane = readLaneUnchecked(laneName);
    requireLaneMatchesChains(lane);
  }

  /// @notice `readLane` without the chain-file check. For LaneParityCheck, which reports
  ///         a selector mismatch as a finding.
  function readLaneUnchecked(
    string memory laneName
  ) internal view returns (Types.LaneConfig memory lane) {
    lane = readLaneByPath(lanePath(laneName));
    require(
      _stringsEqual(lane.name, laneName),
      string.concat("ConfigLib: ", lanePath(laneName), " declares name '", lane.name, "'")
    );
  }

  /// @notice Returns the file paths of every real lane config (skips `_template`,
  ///         `*.example.json` and `zz-scratch-*` test fixtures).
  /// @dev For callers that need "every lane touching chain X" — they filter on
  ///      `lane.source`/`lane.dest`. To fetch a single known lane, use `readLane`.
  /// @dev Sorted before returning. `vm.readDir` order is filesystem-dependent, and the
  ///      lane-iterating scripts stage every lane into ONE Safe batch, so unsorted paths
  ///      make the generated JSON byte-differ between machines and defeat batch diffing.
  function listLanes() internal view returns (string[] memory paths) {
    paths = listRealJsonFiles(LANES_DIR);
    sortPaths(paths);
  }

  /// @notice Returns the paths of the real config files directly in `dir`, in
  ///         `vm.readDir` order (see `isRealConfigFile`).
  function listRealJsonFiles(
    string memory dir
  ) internal view returns (string[] memory paths) {
    Vm.DirEntry[] memory entries = vm.readDir(dir);
    string[] memory buf = new string[](entries.length);
    uint256 n = 0;
    for (uint256 i = 0; i < entries.length; ++i) {
      string memory p = entries[i].path;
      if (isRealConfigFile(p)) {
        buf[n++] = p;
      }
    }

    paths = new string[](n);
    for (uint256 i = 0; i < n; ++i) {
      paths[i] = buf[i];
    }
  }

  /// @notice True when the file name of `path` (the text after its last '/') ends in
  ///         `.json`, does not start with `_template` or `zz-scratch-`, and does not end
  ///         in `.example.json`. Folder names in `path` are not looked at.
  function isRealConfigFile(
    string memory path
  ) internal pure returns (bool) {
    string memory name = _fileName(path);
    return _hasSuffix(name, ".json") && !_hasPrefix(name, "_template") && !_hasSuffix(name, ".example.json")
      && !_hasPrefix(name, "zz-scratch-");
  }

  /// @notice Sorts byte-wise lexicographically, in place. Insertion sort: the input is a
  ///         directory listing, so n is small.
  function sortPaths(
    string[] memory paths
  ) internal pure {
    for (uint256 i = 1; i < paths.length; ++i) {
      string memory key = paths[i];
      uint256 j = i;
      while (j > 0 && _stringLessThan(key, paths[j - 1])) {
        paths[j] = paths[j - 1];
        --j;
      }
      paths[j] = key;
    }
  }

  /// @notice Every lane in `config/operator/lanes/`, parsed and checked against its chain
  ///         files (see `readLanesByPaths`). Reverts when two files declare the same
  ///         direction (see `requireUniqueDirections`).
  function readLanes() internal view returns (Types.LaneConfig[] memory lanes) {
    string[] memory paths = listLanes();
    lanes = readLanesByPaths(paths);
    requireUniqueDirections(lanes, paths);
  }

  /// @notice The lanes that name `aliasName` as their source or dest, by alias or by chain
  ///         selector, parsed, without the chain-file or same-direction checks. For
  ///         DriftCheck, which reports both as drift.
  function readLanesForChain(
    string memory aliasName
  ) internal view returns (Types.LaneConfig[] memory lanes) {
    string[] memory paths = listLanesForChain(aliasName);
    lanes = new Types.LaneConfig[](paths.length);
    for (uint256 i = 0; i < paths.length; ++i) {
      lanes[i] = readLaneByPath(paths[i]);
    }
  }

  /// @notice The `listLanes()` paths whose lane names `aliasName` as its source or dest, by
  ///         alias or by the chain selector in `aliasName`'s chain file.
  function listLanesForChain(
    string memory aliasName
  ) internal view returns (string[] memory) {
    return lanesForChain(listLanes(), aliasName, readChain(aliasName).chainSelector);
  }

  /// @notice The `paths` whose lane names the chain as its source or dest, by `aliasName` or
  ///         by `chainSelector`, in the same order. Reads only the aliases and chain
  ///         selectors of each file, reverts naming a file that lacks an alias, and treats a
  ///         chain selector that is missing or not a number as no match.
  function lanesForChain(
    string[] memory paths,
    string memory aliasName,
    uint64 chainSelector
  ) internal view returns (string[] memory forChain) {
    string[] memory buf = new string[](paths.length);
    uint256 n = 0;
    for (uint256 i = 0; i < paths.length; ++i) {
      string memory json = vm.readFile(paths[i]);
      require(
        vm.keyExistsJson(json, ".source.alias") && vm.keyExistsJson(json, ".dest.alias"),
        string.concat("ConfigLib: ", paths[i], " has no source.alias or no dest.alias")
      );
      if (
        _stringsEqual(vm.parseJsonString(json, ".source.alias"), aliasName)
          || _stringsEqual(vm.parseJsonString(json, ".dest.alias"), aliasName)
          || _hasChainSelector(json, ".source.chainSelector", chainSelector)
          || _hasChainSelector(json, ".dest.chainSelector", chainSelector)
      ) {
        buf[n++] = paths[i];
      }
    }

    forChain = new string[](n);
    for (uint256 i = 0; i < n; ++i) {
      forChain[i] = buf[i];
    }
  }

  /// @dev True when `key` parses as `chainSelector` the way `readLaneByPath` parses it. A
  ///      missing key or a value that does not parse is false.
  function _hasChainSelector(
    string memory json,
    string memory key,
    uint64 chainSelector
  ) private pure returns (bool) {
    try vm.parseJsonString(json, key) returns (string memory text) {
      try vm.parseUint(text) returns (uint256 value) {
        return value == chainSelector;
      } catch {
        return false;
      }
    } catch {
      return false;
    }
  }

  /// @notice The lanes at `paths`, parsed, each checked with `requireLaneMatchesChains`.
  function readLanesByPaths(
    string[] memory paths
  ) internal view returns (Types.LaneConfig[] memory lanes) {
    lanes = new Types.LaneConfig[](paths.length);
    for (uint256 i = 0; i < paths.length; ++i) {
      lanes[i] = readLaneByPath(paths[i]);
      requireLaneMatchesChains(lanes[i]);
    }
  }

  /// @notice Reverts unless each end of `lane` carries the chainSelector of the chain
  ///         file its alias names (see `requireEndpointSelectorMatchesChain`).
  function requireLaneMatchesChains(
    Types.LaneConfig memory lane
  ) internal view {
    requireEndpointSelectorMatchesChain(lane.name, lane.source, "source");
    requireEndpointSelectorMatchesChain(lane.name, lane.dest, "dest");
  }

  /// @notice True when the chain file of `endpoint.aliasName` exists and carries
  ///         `endpoint.chainSelector`.
  function endpointMatchesChain(
    Types.LaneEndpoint memory endpoint
  ) internal view returns (bool) {
    string memory path = chainPath(endpoint.aliasName);
    return vm.exists(path) && readChainByPath(path).chainSelector == endpoint.chainSelector;
  }

  /// @notice Reverts unless `endpoint.chainSelector` equals the chainSelector in the chain
  ///         file of `endpoint.aliasName`. Reverts too when that chain file is missing.
  /// @param laneName The lane the endpoint belongs to, named in the revert.
  /// @param side     "source" or "dest", named in the revert.
  function requireEndpointSelectorMatchesChain(
    string memory laneName,
    Types.LaneEndpoint memory endpoint,
    string memory side
  ) internal view {
    string memory path = chainPath(endpoint.aliasName);
    require(vm.exists(path), string.concat("ConfigLib: lane ", laneName, " ", side, " has no chain config at ", path));
    require(
      readChainByPath(path).chainSelector == endpoint.chainSelector,
      string.concat(
        "ConfigLib: lane ",
        laneName,
        " ",
        side,
        " chainSelector does not match ",
        path,
        " - the chain file is API-synced; fix the lane"
      )
    );
  }

  /// @notice True when two lanes describe the same direction: the same aliases at both
  ///         ends, or the same selectors at both ends. Tags do not matter.
  function sameDirection(
    Types.LaneConfig memory a,
    Types.LaneConfig memory b
  ) internal pure returns (bool) {
    return (_stringsEqual(a.source.aliasName, b.source.aliasName) && _stringsEqual(a.dest.aliasName, b.dest.aliasName))
      || (a.source.chainSelector == b.source.chainSelector && a.dest.chainSelector == b.dest.chainSelector);
  }

  /// @notice Reverts when two lanes describe the same direction, naming both files.
  /// @param paths The file each lane was read from, index for index.
  function requireUniqueDirections(
    Types.LaneConfig[] memory lanes,
    string[] memory paths
  ) internal pure {
    for (uint256 i = 0; i < lanes.length; ++i) {
      for (uint256 j = i + 1; j < lanes.length; ++j) {
        require(
          !sameDirection(lanes[i], lanes[j]),
          string.concat(
            "ConfigLib: ", paths[i], " and ", paths[j], " declare the same direction - one file per directed lane"
          )
        );
      }
    }
  }

  /// @notice The committee that signs messages leaving `lane`'s source chain under the
  ///         tag the lane pins, from that chain's operator file.
  /// @dev The one accessor for it. Declared once on the source, so two destinations of
  ///      the same source and tag cannot disagree about the set.
  function committeeFor(
    Types.LaneConfig memory lane
  ) internal view returns (Types.SignatureConfig memory) {
    return verifierConfigByTag(readOperator(lane.source.aliasName), lane.versionTag).signatureConfig;
  }

  /// @notice Every lane paired with its source's committee, for the scripts that need both.
  function readLaneCommittees() internal view returns (Types.LaneCommittee[] memory) {
    return _pairCommittees(readLanes());
  }

  /// @notice `readLaneCommittees` over `readLanesForChain`. For DriftCheck only.
  function readLaneCommitteesForChain(
    string memory aliasName
  ) internal view returns (Types.LaneCommittee[] memory) {
    return _pairCommittees(readLanesForChain(aliasName));
  }

  function _pairCommittees(
    Types.LaneConfig[] memory lanes
  ) private view returns (Types.LaneCommittee[] memory paired) {
    paired = new Types.LaneCommittee[](lanes.length);
    for (uint256 i = 0; i < lanes.length; ++i) {
      paired[i] = Types.LaneCommittee({lane: lanes[i], committee: committeeFor(lanes[i])});
    }
  }

  function readLaneByPath(
    string memory path
  ) internal view returns (Types.LaneConfig memory lane) {
    string memory json = vm.readFile(path);
    ConfigSchemaLib.requireLaneFile(json, path);
    lane.name = vm.parseJsonString(json, ".name");

    lane.source.aliasName = vm.parseJsonString(json, ".source.alias");
    lane.source.chainSelector =
      _toUint64(vm.parseUint(vm.parseJsonString(json, ".source.chainSelector")), ".source.chainSelector");
    lane.dest.aliasName = vm.parseJsonString(json, ".dest.alias");
    lane.dest.chainSelector =
      _toUint64(vm.parseUint(vm.parseJsonString(json, ".dest.chainSelector")), ".dest.chainSelector");

    // A lane from a chain to itself is never valid, whichever field says so.
    require(
      !_stringsEqual(lane.source.aliasName, lane.dest.aliasName),
      string.concat("ConfigLib: lane ", lane.name, " has the same chain on both ends: ", lane.source.aliasName)
    );
    require(
      lane.source.chainSelector != lane.dest.chainSelector,
      string.concat("ConfigLib: lane ", lane.name, " has the same chainSelector on both ends")
    );

    // Mandatory: the lane pins the verifier serving it (both legs — the contract forces
    // source tag == dest tag).
    require(
      vm.keyExistsJson(json, ".versionTag"),
      string.concat("ConfigLib: lane ", lane.name, " has no versionTag - add \"versionTag\": \"0x00010001\" (bytes4)")
    );
    lane.versionTag = _parseVersionTag(json, ".versionTag", path);
    requireKnownTag(lane.versionTag, string.concat("lane ", lane.name));

    // Optional override: absent inherits the SOURCE chain's synced router; an explicit
    // 0x0 pauses the lane. An inherited zero means the chain was never synced - error.
    if (vm.keyExistsJson(json, ".remoteChainConfig.router")) {
      lane.remote.router = vm.parseJsonAddress(json, ".remoteChainConfig.router");
    } else {
      lane.remote.router = readChain(lane.source.aliasName).router;
      require(
        lane.remote.router != address(0),
        string.concat(
          "ConfigLib: lane ",
          lane.name,
          " inherits its router, but chains/",
          lane.source.aliasName,
          ".json has none - run sync-ccip-config.sh sync ",
          lane.source.aliasName
        )
      );
    }
    lane.remote.feeUSDCents =
      _toUint16(vm.parseJsonUint(json, ".remoteChainConfig.feeUSDCents"), ".remoteChainConfig.feeUSDCents");
    lane.remote.gasForVerification = _toUint32(
      vm.parseJsonUint(json, ".remoteChainConfig.gasForVerification"), ".remoteChainConfig.gasForVerification"
    );
    lane.remote.payloadSizeBytes =
      _toUint16(vm.parseJsonUint(json, ".remoteChainConfig.payloadSizeBytes"), ".remoteChainConfig.payloadSizeBytes");

    lane.allowlist.allowlistEnabled = vm.parseJsonBool(json, ".allowlist.allowlistEnabled");
    lane.allowlist.allowedSenders = vm.parseJsonAddressArray(json, ".allowlist.allowedSenders");
    string memory allowlistErr = allowlistError(lane.allowlist);
    require(bytes(allowlistErr).length == 0, string.concat("ConfigLib: ", allowlistErr, " in ", path));
  }

  /// @notice Every rule `allowlist` breaks, joined by "; ", or "" when it breaks none:
  ///         senders need allowlistEnabled, and no sender is zero or listed twice.
  function allowlistError(
    Types.AllowlistConfig memory allowlist
  ) internal pure returns (string memory err) {
    address[] memory senders = allowlist.allowedSenders;
    if (senders.length > 0 && !allowlist.allowlistEnabled) {
      err = _appendError(err, "allowedSenders requires allowlistEnabled=true");
    }
    for (uint256 i = 0; i < senders.length; ++i) {
      if (senders[i] == address(0)) {
        err = _appendError(err, "zero address in .allowlist.allowedSenders");
      }
      for (uint256 j = i + 1; j < senders.length; ++j) {
        if (senders[i] == senders[j]) {
          err = _appendError(
            err, string.concat("duplicate address ", vm.toString(senders[i]), " in .allowlist.allowedSenders")
          );
        }
      }
    }
  }

  function _appendError(
    string memory err,
    string memory item
  ) private pure returns (string memory) {
    return bytes(err).length == 0 ? item : string.concat(err, "; ", item);
  }

  /// @notice Why `lane`'s router is not its source chain's router, or "" when it is. An
  ///         explicit zero (a paused lane) is never an error.
  function laneRouterError(
    Types.LaneConfig memory lane,
    Types.ChainConfig memory sourceChain
  ) internal pure returns (string memory) {
    if (lane.remote.router == address(0) || lane.remote.router == sourceChain.router) return "";
    return string.concat(
      "lane ",
      lane.name,
      " router ",
      vm.toString(lane.remote.router),
      " is not the router in ",
      chainPath(lane.source.aliasName),
      " (",
      vm.toString(sourceChain.router),
      ") - delete remoteChainConfig.router to inherit it, or set it to 0x0 to pause the lane"
    );
  }

  // --------------------------------------------------------------------------
  //  operator (per chain)
  // --------------------------------------------------------------------------
  function operatorPath(
    string memory aliasName
  ) internal pure returns (string memory) {
    return string.concat(OPERATOR_DIR, aliasName, ".json");
  }

  /// @notice Operator config of `aliasName`. Reverts when the file declares another alias.
  function readOperator(
    string memory aliasName
  ) internal view returns (Types.OperatorConfig memory operator) {
    string memory path = operatorPath(aliasName);
    operator = readOperatorByPath(path);
    _requireAlias(operator.aliasName, aliasName, path);
  }

  /// @notice Operator config, or a zeroed struct if the file does not exist. Lets optional
  ///         steps (e.g. factory ownership handover) proceed without one.
  function readOperatorOrEmpty(
    string memory aliasName
  ) internal view returns (Types.OperatorConfig memory operator) {
    if (vm.exists(operatorPath(aliasName))) return readOperator(aliasName);
    operator.aliasName = aliasName;
  }

  function readOperatorByPath(
    string memory path
  ) internal view returns (Types.OperatorConfig memory operator) {
    string memory json = vm.readFile(path);
    ConfigSchemaLib.requireOperatorChainFile(json, path);
    operator.aliasName = vm.parseJsonString(json, ".alias");

    // Absent array == no verifiers declared yet (factory-only chains).
    uint256 count = ConfigSchemaLib.arrayLength(json, ".verifiers", path);
    operator.verifiers = new Types.VerifierConfig[](count);
    for (uint256 i = 0; i < count; ++i) {
      bytes4 tag = _parseVersionTag(json, _verifierConfigKey(i, ".versionTag"), path);
      for (uint256 j = 0; j < i; ++j) {
        require(
          operator.verifiers[j].versionTag != tag,
          string.concat("ConfigLib: duplicate versionTag ", tagToString(tag), " in ", path)
        );
      }
      operator.verifiers[i].versionTag = tag;
      operator.verifiers[i].allowedFinality =
        _parseAllowedFinality(json, _verifierConfigKey(i, ".allowedFinality"), path);
      operator.verifiers[i].storageLocations = vm.parseJsonStringArray(json, _verifierConfigKey(i, ".storageLocations"));
      operator.verifiers[i].signatureConfig =
        _parseSignatureConfig(json, _verifierConfigKey(i, ".signatureConfig"), path);
      operator.verifiers[i].roles = Types.VerifierRoles({
        owner: vm.parseJsonAddress(json, _verifierConfigKey(i, ".roles.owner")),
        storageLocationsAdmin: vm.parseJsonAddress(json, _verifierConfigKey(i, ".roles.storageLocationsAdmin")),
        allowlistAdmin: vm.parseJsonAddress(json, _verifierConfigKey(i, ".roles.allowlistAdmin")),
        feeAggregator: vm.parseJsonAddress(json, _verifierConfigKey(i, ".roles.feeAggregator"))
      });
    }

    operator.resolver.roles.owner = vm.parseJsonAddress(json, ".resolver.roles.owner");
    operator.resolver.roles.feeAggregator = vm.parseJsonAddress(json, ".resolver.roles.feeAggregator");
    operator.factory.roles.owner = vm.parseJsonAddress(json, ".factory.roles.owner");
    operator.factory.roles.allowlist = vm.parseJsonAddressArray(json, ".factory.roles.allowlist");
    for (uint256 i = 0; i < operator.factory.roles.allowlist.length; ++i) {
      require(
        operator.factory.roles.allowlist[i] != address(0),
        string.concat("ConfigLib: zero address in factory.allowlist in ", path)
      );
    }
    _requireNoDuplicates(operator.factory.roles.allowlist, ".factory.roles.allowlist", path);

    // Absent array == no price adapters declared (chains without a bps verifier).
    count = ConfigSchemaLib.arrayLength(json, ".priceAdapters", path);
    operator.priceAdapters = new Types.PriceAdapterConfig[](count);
    for (uint256 i = 0; i < count; ++i) {
      Types.PriceAdapterConfig memory a = _parsePriceAdapterConfig(json, _adapterConfigKey(i, ""), path);
      for (uint256 j = 0; j < i; ++j) {
        require(
          operator.priceAdapters[j].token != a.token,
          string.concat("ConfigLib: duplicate priceAdapters token ", vm.toString(a.token), " in ", path)
        );
      }
      operator.priceAdapters[i] = a;
    }
  }

  function _adapterConfigKey(
    uint256 index,
    string memory field
  ) private pure returns (string memory) {
    return string.concat(".priceAdapters[", vm.toString(index), "]", field);
  }

  string internal constant L1_PRICE_ADAPTER = "WstETHUSDPriceAdapter";
  string internal constant L2_PRICE_ADAPTER = "WstETHUSDL2PriceAdapter";

  /// @dev One declared adapter. Strict both ways: every key its `contract` takes must be
  ///      present (a missing feed must not read as address(0)), and any other key is
  ///      rejected (an L2-only key on an L1 adapter is a mistake, not a no-op).
  function _parsePriceAdapterConfig(
    string memory json,
    string memory key,
    string memory path
  ) private view returns (Types.PriceAdapterConfig memory a) {
    a.contractName = vm.parseJsonString(json, string.concat(key, ".contract"));
    bool isL2 = _stringsEqual(a.contractName, L2_PRICE_ADAPTER);
    require(
      isL2 || _stringsEqual(a.contractName, L1_PRICE_ADAPTER),
      string.concat(
        "ConfigLib: ",
        key,
        ".contract '",
        a.contractName,
        "' in ",
        path,
        " - must be ",
        L1_PRICE_ADAPTER,
        " or ",
        L2_PRICE_ADAPTER
      )
    );

    ConfigSchemaLib.requireKeys(
      json, key, isL2 ? ConfigSchemaLib.L2_PRICE_ADAPTER_KEYS : ConfigSchemaLib.L1_PRICE_ADAPTER_KEYS, path
    );

    a.token = _requiredAddress(json, key, "token", path);
    a.usdFeed = _requiredAddress(json, key, "usdFeed", path);
    a.usdMaxStaleness = _requiredUint(json, key, "usdMaxStaleness", path);
    if (isL2) {
      a.rateFeed = _requiredAddress(json, key, "rateFeed", path);
      a.rateMaxStaleness = _requiredUint(json, key, "rateMaxStaleness", path);
      a.gracePeriod = _requiredUint(json, key, "gracePeriod", path);
      a.sequencerUptimeFeed = _sequencerUptimeFeed(json, key, a.gracePeriod, path);
    }
  }

  /// @dev Both keys stay required. A zero `sequencerUptimeFeed` disables the adapter's
  ///      sequencer check, and only together with `gracePeriod: 0`: the same explicit
  ///      pair the constructor demands, rejected here with a hint instead of a bare revert.
  function _sequencerUptimeFeed(
    string memory json,
    string memory key,
    uint256 gracePeriod,
    string memory path
  ) private view returns (address value) {
    string memory full = string.concat(key, ".sequencerUptimeFeed");
    require(vm.keyExistsJson(json, full), string.concat("ConfigLib: missing ", full, " in ", path));
    value = vm.parseJsonAddress(json, full);
    require(
      value != address(0) || gracePeriod == 0,
      string.concat(
        "ConfigLib: zero address at ",
        full,
        " in ",
        path,
        " - to deploy without a sequencer check set ",
        key,
        ".gracePeriod to 0 as well"
      )
    );
    // With a feed, the adapter constructor reverts InvalidGracePeriod outside these bounds.
    require(
      value == address(0)
        || (gracePeriod >= PriceFeedLib.GRACE_PERIOD_MIN && gracePeriod <= PriceFeedLib.GRACE_PERIOD_MAX),
      string.concat(
        "ConfigLib: ",
        key,
        ".gracePeriod ",
        vm.toString(gracePeriod),
        " in ",
        path,
        " must be in [",
        vm.toString(PriceFeedLib.GRACE_PERIOD_MIN),
        ", ",
        vm.toString(PriceFeedLib.GRACE_PERIOD_MAX),
        "] seconds while a sequencerUptimeFeed is set"
      )
    );
  }

  function _requiredAddress(
    string memory json,
    string memory key,
    string memory field,
    string memory path
  ) private view returns (address value) {
    string memory full = string.concat(key, ".", field);
    require(vm.keyExistsJson(json, full), string.concat("ConfigLib: missing ", full, " in ", path));
    value = vm.parseJsonAddress(json, full);
    require(value != address(0), string.concat("ConfigLib: zero address at ", full, " in ", path));
  }

  function _requiredUint(
    string memory json,
    string memory key,
    string memory field,
    string memory path
  ) private view returns (uint256) {
    string memory full = string.concat(key, ".", field);
    require(vm.keyExistsJson(json, full), string.concat("ConfigLib: missing ", full, " in ", path));
    return vm.parseJsonUint(json, full);
  }

  /// @notice The adapter declared for `token`. Reverts when none is: the declaration is
  ///         intent and precedes the deploy, so write it first.
  function priceAdapterConfigByToken(
    Types.OperatorConfig memory operator,
    address token
  ) internal pure returns (Types.PriceAdapterConfig memory) {
    for (uint256 i = 0; i < operator.priceAdapters.length; ++i) {
      if (operator.priceAdapters[i].token == token) return operator.priceAdapters[i];
    }
    revert(
      string.concat(
        "ConfigLib: no priceAdapters entry for token ",
        vm.toString(token),
        " in ",
        operatorPath(operator.aliasName),
        " - declare it before deploying"
      )
    );
  }

  function _parseSignatureConfig(
    string memory json,
    string memory key,
    string memory path
  ) private pure returns (Types.SignatureConfig memory config) {
    config.threshold = _toUint8(vm.parseJsonUint(json, string.concat(key, ".threshold")), key);
    string memory signersKey = string.concat(key, ".signers");
    config.signers = vm.parseJsonAddressArray(json, signersKey);
    _requireNoDuplicates(config.signers, signersKey, path);
  }

  /// @notice Reverts when `list` holds the same address twice.
  function _requireNoDuplicates(
    address[] memory list,
    string memory key,
    string memory path
  ) private pure {
    for (uint256 i = 0; i < list.length; ++i) {
      for (uint256 j = i + 1; j < list.length; ++j) {
        if (list[i] == list[j]) {
          revert(string.concat("ConfigLib: duplicate address ", vm.toString(list[i]), " in ", key, " in ", path));
        }
      }
    }
  }

  function _verifierConfigKey(
    uint256 index,
    string memory field
  ) private pure returns (string memory) {
    return string.concat(".verifiers[", vm.toString(index), "]", field);
  }

  /// @notice Everything declared for the verifier carrying `tag`: its finality, storage
  ///         locations, committee and role holders. Reverts when that tag has no entry —
  ///         the declaration is intent and precedes the deploy, so write it first.
  function verifierConfigByTag(
    Types.OperatorConfig memory operator,
    bytes4 tag
  ) internal pure returns (Types.VerifierConfig memory) {
    for (uint256 i = 0; i < operator.verifiers.length; ++i) {
      if (operator.verifiers[i].versionTag == tag) return operator.verifiers[i];
    }
    revert(
      string.concat(
        "ConfigLib: no verifiers entry for versionTag ",
        tagToString(tag),
        " in config/operator/chains/",
        operator.aliasName,
        ".json - declare that verifier first"
      )
    );
  }

  function hasVerifierConfigTag(
    Types.OperatorConfig memory operator,
    bytes4 tag
  ) internal pure returns (bool) {
    for (uint256 i = 0; i < operator.verifiers.length; ++i) {
      if (operator.verifiers[i].versionTag == tag) return true;
    }
    return false;
  }

  // --------------------------------------------------------------------------
  //  target resolution ("verifier:<versionTag>" | "resolver" | "factory")
  // --------------------------------------------------------------------------
  /// @notice Maps a target name to its address in the deployment record.
  /// @dev A verifier is always addressed by versionTag: `verifier:0x00010001`. A bare
  ///      `verifier` is rejected — several verifiers can be live at once, and nothing
  ///      may silently pick one.
  function targetAddress(
    Types.Deployment memory deployment,
    string memory target
  ) internal pure returns (address) {
    if (_stringsEqual(target, "verifier")) revert(BARE_VERIFIER_TARGET_ERROR);
    if (_hasPrefix(target, "verifier:")) return verifierByTag(deployment, _tagSuffix(target));
    if (_stringsEqual(target, "resolver")) return deployment.resolver;
    if (_stringsEqual(target, "factory")) return deployment.factory;
    revert(_unknownTarget(target));
  }

  /// @notice Maps a target name to the owner declared for it in `config/operator/chains/<alias>.json`.
  /// @dev Role holders are per verifier; `verifier:<tag>` selects that verifier's
  ///      owner (same grammar as `targetAddress`).
  function targetOwner(
    Types.OperatorConfig memory operator,
    string memory target
  ) internal pure returns (address) {
    if (_stringsEqual(target, "verifier")) revert(BARE_VERIFIER_TARGET_ERROR);
    if (_hasPrefix(target, "verifier:")) return verifierConfigByTag(operator, _tagSuffix(target)).roles.owner;
    if (_stringsEqual(target, "resolver")) return operator.resolver.roles.owner;
    if (_stringsEqual(target, "factory")) return operator.factory.roles.owner;
    revert(_unknownTarget(target));
  }

  /// @notice The one spelling of a target: `verifier:` plus the lowercase 0x-prefixed tag,
  ///         `resolver` or `factory`. Every spelling `targetAddress` accepts for the same
  ///         contract (`0x0001000A`, `0x0001000a`, `0001000a`) maps to the same string, so
  ///         batch file names built from it replace or clear each other.
  function canonicalTarget(
    string memory target
  ) internal pure returns (string memory) {
    if (_stringsEqual(target, "verifier")) revert(BARE_VERIFIER_TARGET_ERROR);
    if (_hasPrefix(target, "verifier:")) return string.concat("verifier:", tagToString(_tagSuffix(target)));
    if (_stringsEqual(target, "resolver") || _stringsEqual(target, "factory")) return target;
    revert(_unknownTarget(target));
  }

  function _unknownTarget(
    string memory target
  ) private pure returns (string memory) {
    return string.concat("ConfigLib: unknown target '", target, "' (expected verifier:<versionTag>|resolver|factory)");
  }

  /// @dev Parses the bytes4 after "verifier:", e.g. "verifier:0x00010001".
  function _tagSuffix(
    string memory target
  ) private pure returns (bytes4) {
    bytes memory targetBytes = bytes(target);
    bytes memory suffix = new bytes(targetBytes.length - 9); // len("verifier:") == 9
    for (uint256 i = 0; i < suffix.length; ++i) {
      suffix[i] = targetBytes[i + 9];
    }
    bytes memory raw = vm.parseBytes(string(suffix));
    require(raw.length == 4, string.concat("ConfigLib: '", target, "' must carry a 4-byte hex versionTag"));
    return _toBytes4(raw);
  }

  function _stringsEqual(
    string memory left,
    string memory right
  ) private pure returns (bool) {
    return keccak256(bytes(left)) == keccak256(bytes(right));
  }

  /// @dev Reverts when the alias a file declares is not the alias it was read for.
  function _requireAlias(
    string memory declared,
    string memory aliasName,
    string memory path
  ) private pure {
    require(
      _stringsEqual(declared, aliasName),
      string.concat("ConfigLib: ", path, " declares alias '", declared, "' (must equal the filename)")
    );
  }

  // --------------------------------------------------------------------------
  //  deployments (addresses + deploy params; written by the deploy scripts)
  // --------------------------------------------------------------------------
  function deploymentPath(
    string memory aliasName
  ) internal pure returns (string memory) {
    return string.concat(DEPLOYMENTS_DIR, aliasName, ".json");
  }

  /// @notice Deployment record of `aliasName`. Reverts when the file declares another alias.
  function readDeployment(
    string memory aliasName
  ) internal view returns (Types.Deployment memory deployment) {
    string memory path = deploymentPath(aliasName);
    deployment = readDeploymentByPath(path);
    _requireAlias(deployment.aliasName, aliasName, path);
  }

  function readDeploymentByPath(
    string memory path
  ) internal view returns (Types.Deployment memory deployment) {
    string memory json = vm.readFile(path);
    ConfigSchemaLib.requireDeploymentFile(json, path);
    deployment.aliasName = vm.parseJsonString(json, ".alias");
    // Parsed strictly: every save writes the factory and resolver blocks, zeroed while
    // that contract is not deployed, so a missing key means a malformed record and must
    // not read as zero.
    deployment.factory = vm.parseJsonAddress(json, ".factory.address");
    deployment.resolver = vm.parseJsonAddress(json, ".resolver.address");

    // A zero address means the contract is not deployed yet, so the params beside it are
    // placeholders. Skipping them also avoids parsing the zeroed arrays back out.
    if (deployment.factory != address(0)) {
      deployment.factoryParams.deployer = vm.parseJsonAddress(json, ".factory.deployer");
      deployment.factoryParams.allowList = vm.parseJsonAddressArray(json, ".factory.args.allowList");
      deployment.factoryParams.encodedArgs = vm.parseJsonBytes(json, ".factory.encodedArgs");
    }

    if (deployment.resolver != address(0)) {
      deployment.resolverParams.salt = vm.parseJsonBytes32(json, ".resolver.salt");
      deployment.resolverParams.encodedArgs = vm.parseJsonBytes(json, ".resolver.encodedArgs");
    }

    // Lenient: records written before the block existed have no BatchPrecondition, which
    // is exactly what an absent block reads as.
    if (vm.keyExistsJson(json, ".batchPrecondition.address")) {
      deployment.batchPrecondition = vm.parseJsonAddress(json, ".batchPrecondition.address");
      if (deployment.batchPrecondition != address(0)) {
        deployment.batchPreconditionSalt = vm.parseJsonBytes32(json, ".batchPrecondition.salt");
      }
    }

    // Absent array == nothing deployed yet (records are written one contract at a time).
    uint256 count = ConfigSchemaLib.arrayLength(json, ".verifiers", path);
    deployment.verifiers = new Types.VerifierDeployment[](count);
    for (uint256 i = 0; i < count; ++i) {
      bytes4 tag = _parseVersionTag(json, _verifierEntryKey(i, ".versionTag"), path);
      address addr = vm.parseJsonAddress(json, _verifierEntryKey(i, ".address"));
      require(addr != address(0), string.concat("ConfigLib: zero verifier address in ", path));
      for (uint256 j = 0; j < i; ++j) {
        require(
          deployment.verifiers[j].versionTag != tag,
          string.concat("ConfigLib: duplicate versionTag ", tagToString(tag), " in ", path)
        );
      }
      deployment.verifiers[i].versionTag = tag;
      deployment.verifiers[i].addr = addr;
      // Lenient on purpose, unlike the args below: records written before the key existed
      // all describe a plain CommitteeVerifier, so an absent key reads as exactly that.
      string memory contractKey = _verifierEntryKey(i, ".contract");
      deployment.verifiers[i].contractName =
        verifierContractName(vm.keyExistsJson(json, contractKey) ? vm.parseJsonString(json, contractKey) : "");
      // Parsed strictly like the blocks above: DeployVerifier writes every entry
      // complete, so a missing key means a malformed record.
      deployment.verifiers[i].feeAggregator = vm.parseJsonAddress(json, _verifierEntryKey(i, ".args.feeAggregator"));
      deployment.verifiers[i].allowlistAdmin = vm.parseJsonAddress(json, _verifierEntryKey(i, ".args.allowlistAdmin"));
      deployment.verifiers[i].storageLocations =
        vm.parseJsonStringArray(json, _verifierEntryKey(i, ".args.storageLocations"));
      deployment.verifiers[i].rmn = vm.parseJsonAddress(json, _verifierEntryKey(i, ".args.rmn"));
      deployment.verifiers[i].encodedArgs = vm.parseJsonBytes(json, _verifierEntryKey(i, ".encodedArgs"));
    }

    // Absent array == none deployed (and records written before the key existed).
    count = ConfigSchemaLib.arrayLength(json, ".priceAdapters", path);
    deployment.priceAdapters = new Types.PriceAdapterDeployment[](count);
    for (uint256 i = 0; i < count; ++i) {
      Types.PriceAdapterDeployment memory d = deployment.priceAdapters[i];
      d.addr = vm.parseJsonAddress(json, _adapterEntryKey(i, ".address"));
      require(d.addr != address(0), string.concat("ConfigLib: zero price adapter address in ", path));
      // A token may repeat (every adapter deployed for it is kept); an address may not.
      for (uint256 j = 0; j < i; ++j) {
        require(
          deployment.priceAdapters[j].addr != d.addr,
          string.concat("ConfigLib: duplicate price adapter address ", vm.toString(d.addr), " in ", path)
        );
      }
      // Parsed strictly: the writer emits every args key, zero where unused.
      Types.PriceAdapterConfig memory a = d.args;
      a.contractName = vm.parseJsonString(json, _adapterEntryKey(i, ".contract"));
      a.token = vm.parseJsonAddress(json, _adapterEntryKey(i, ".args.token"));
      a.rateFeed = vm.parseJsonAddress(json, _adapterEntryKey(i, ".args.rateFeed"));
      a.usdFeed = vm.parseJsonAddress(json, _adapterEntryKey(i, ".args.usdFeed"));
      a.rateMaxStaleness = vm.parseJsonUint(json, _adapterEntryKey(i, ".args.rateMaxStaleness"));
      a.usdMaxStaleness = vm.parseJsonUint(json, _adapterEntryKey(i, ".args.usdMaxStaleness"));
      a.sequencerUptimeFeed = vm.parseJsonAddress(json, _adapterEntryKey(i, ".args.sequencerUptimeFeed"));
      a.gracePeriod = vm.parseJsonUint(json, _adapterEntryKey(i, ".args.gracePeriod"));
      d.encodedArgs = vm.parseJsonBytes(json, _adapterEntryKey(i, ".encodedArgs"));
    }
  }

  function _adapterEntryKey(
    uint256 index,
    string memory field
  ) private pure returns (string memory) {
    return string.concat(".priceAdapters[", vm.toString(index), "]", field);
  }

  /// @notice True when the record lists a price adapter for `token`.
  function hasPriceAdapterFor(
    Types.Deployment memory deployment,
    address token
  ) internal pure returns (bool) {
    for (uint256 i = 0; i < deployment.priceAdapters.length; ++i) {
      if (deployment.priceAdapters[i].args.token == token) return true;
    }
    return false;
  }

  /// @notice True when an entry before `index` in the record prices the same token.
  function priceAdapterTokenSeenBefore(
    Types.Deployment memory deployment,
    uint256 index
  ) internal pure returns (bool) {
    for (uint256 i = 0; i < index; ++i) {
      if (deployment.priceAdapters[i].args.token == deployment.priceAdapters[index].args.token) return true;
    }
    return false;
  }

  function _verifierEntryKey(
    uint256 index,
    string memory field
  ) private pure returns (string memory) {
    return string.concat(".verifiers[", vm.toString(index), "]", field);
  }

  /// @notice The implementation a verifier entry names, with an unset name meaning the
  ///         stock CommitteeVerifier (the only implementation before the field existed).
  function verifierContractName(
    string memory contractName
  ) internal pure returns (string memory) {
    return bytes(contractName).length == 0 ? DEFAULT_VERIFIER_CONTRACT : contractName;
  }

  /// @notice The verifier deployed for `tag`. Reverts when that tag is not
  ///         recorded — deploy it first (DeployVerifier appends it to the record).
  function verifierByTag(
    Types.Deployment memory deployment,
    bytes4 tag
  ) internal pure returns (address) {
    for (uint256 i = 0; i < deployment.verifiers.length; ++i) {
      if (deployment.verifiers[i].versionTag == tag) return deployment.verifiers[i].addr;
    }
    revert(
      string.concat(
        "ConfigLib: no verifier with versionTag ",
        tagToString(tag),
        " recorded for ",
        deployment.aliasName,
        " - deploy that verifier first"
      )
    );
  }

  /// @notice The verifier recorded for `tag`, after checking on-chain that it has code and
  ///         that its immutable `versionTag()` is `tag`. Reverts otherwise.
  function liveVerifierByTag(
    Types.Deployment memory deployment,
    bytes4 tag
  ) internal view returns (address verifier) {
    verifier = verifierByTag(deployment, tag);
    string memory label = string.concat(
      "ConfigLib: verifier ", vm.toString(verifier), " recorded for ", tagToString(tag), " on ", deployment.aliasName
    );
    require(verifier.code.length != 0, string.concat(label, " has no code - deploy never landed, or wrong --rpc-url?"));
    (bool ok, bytes memory ret) = verifier.staticcall(abi.encodeCall(BaseVerifier.versionTag, ()));
    require(ok && ret.length == 32, string.concat(label, " does not answer versionTag() - not a verifier"));
    bytes4 onChain = abi.decode(ret, (bytes4));
    require(onChain == tag, string.concat(label, " reports versionTag ", tagToString(onChain)));
  }

  /// @notice Reverts unless the chain's CREATE2 factory is recorded and deployed. Every
  ///         deploy after BootstrapFactory calls this before broadcasting: the factory must
  ///         be the shared deployer's FIRST transaction (nonce 0) on each chain for its
  ///         address, and the resolver's, to match the fleet. Any other deploy sent first
  ///         consumes nonce 0 and loses that parity for good.
  function requireFactoryBootstrapped(
    Types.Deployment memory deployment,
    string memory caller
  ) internal view {
    require(
      deployment.factory != address(0),
      string.concat(
        caller,
        ": no factory recorded for ",
        deployment.aliasName,
        " - run make bootstrap-factory first. It must be the deployer's first transaction (nonce 0) on the"
        " chain, and this deploy would use that nonce up, breaking cross-chain address parity for good"
      )
    );
    require(
      deployment.factory.code.length != 0,
      string.concat(
        caller,
        ": no code at the recorded factory ",
        vm.toString(deployment.factory),
        " - wrong --rpc-url, or a stale record?"
      )
    );
  }

  function hasVerifierTag(
    Types.Deployment memory deployment,
    bytes4 tag
  ) internal pure returns (bool) {
    for (uint256 i = 0; i < deployment.verifiers.length; ++i) {
      if (deployment.verifiers[i].versionTag == tag) return true;
    }
    return false;
  }

  /// @notice Read the deployment record, or a zeroed struct (with alias set) if the
  ///         file does not exist yet. Lets deploy scripts merge one contract at a time.
  function readDeploymentOrEmpty(
    string memory aliasName
  ) internal view returns (Types.Deployment memory deployment) {
    if (vm.exists(deploymentPath(aliasName))) return readDeployment(aliasName);
    deployment.aliasName = aliasName;
  }

  /// @notice True for a `forge script` run with no `--broadcast`.
  /// @dev forge executes the entire script in simulation BEFORE submitting anything, so a
  ///      record written on a dry run describes a contract that was never deployed. Only
  ///      this one context is excluded: tests, `--broadcast` and `--resume` all record.
  function isDryRun() internal view returns (bool) {
    return vm.isContext(VmSafe.ForgeContext.ScriptDryRun);
  }

  /// @notice Persist a deployment record to config/deployments/<alias>.json.
  function writeDeployment(
    Types.Deployment memory deployment
  ) internal {
    vm.createDir(DEPLOYMENTS_DIR, true); // idempotent
    writeDeploymentByPath(deploymentPath(deployment.aliasName), deployment);
  }

  /// @notice Persist a deployment record to an explicit path (used by tests).
  /// @dev Whole-file replacement, so a deploy script must read the record first and set
  ///      only its own contract's block. A deploy script reverts over a block already on
  ///      record unless its ALLOW_*_REPLACE waiver is set; a config edit alone never
  ///      reaches this path.
  function writeDeploymentByPath(
    string memory path,
    Types.Deployment memory deployment
  ) internal {
    // Blocks are built with vm.serialize* (proper escaping for arrays and bytes) and the
    // top level is assembled by hand: string.concat cannot mis-nest, while relying on the
    // serializer to inline an array of objects could.
    string memory entries = "";
    for (uint256 i = 0; i < deployment.verifiers.length; ++i) {
      entries = string.concat(entries, i == 0 ? "" : ",", _serializeVerifierEntry(deployment.verifiers[i], i));
    }
    string memory adapters = "";
    for (uint256 i = 0; i < deployment.priceAdapters.length; ++i) {
      adapters = string.concat(adapters, i == 0 ? "" : ",", _serializeAdapterEntry(deployment.priceAdapters[i], i));
    }
    string memory json = string.concat(
      "{\"alias\":\"",
      deployment.aliasName,
      "\",\"factory\":",
      _serializeFactory(deployment.factory, deployment.factoryParams),
      ",\"resolver\":",
      _serializeResolver(deployment.resolver, deployment.resolverParams),
      ",\"verifiers\":[",
      entries,
      "],\"priceAdapters\":[",
      adapters,
      "],\"batchPrecondition\":",
      _serializeBatchPrecondition(deployment.batchPrecondition, deployment.batchPreconditionSalt),
      "}"
    );
    vm.writeJson(json, path);
  }

  /// @dev Every block is written on every save, zeroed when the contract is not deployed
  ///      yet. Foundry's serializer keeps one in-memory object per objectKey for the whole
  ///      run, so a conditionally-emitted key would survive into a later write of a
  ///      different record.
  function _serializeFactory(
    address deployedAddress,
    Types.FactoryDeployParams memory params
  ) private returns (string memory) {
    string memory argsKey = "ccv_deployment_factory_args";
    string memory argsJson = vm.serializeAddress(argsKey, "allowList", params.allowList);

    string memory objectKey = "ccv_deployment_factory";
    vm.serializeAddress(objectKey, "address", deployedAddress);
    // Not a constructor argument: the CREATE address derives from this nonce-0 account,
    // which makes it the deploy-time input worth recording.
    vm.serializeAddress(objectKey, "deployer", params.deployer);
    vm.serializeString(objectKey, "args", argsJson);
    return vm.serializeBytes(objectKey, "encodedArgs", params.encodedArgs);
  }

  function _serializeResolver(
    address deployedAddress,
    Types.ResolverDeployParams memory params
  ) private returns (string memory) {
    string memory objectKey = "ccv_deployment_resolver";
    vm.serializeAddress(objectKey, "address", deployedAddress);
    // `salt` sits beside the address, not under `args`: it fixes the CREATE2 address
    // rather than being a constructor argument.
    vm.serializeBytes32(objectKey, "salt", params.salt);
    vm.serializeString(objectKey, "args", "{}");
    return vm.serializeBytes(objectKey, "encodedArgs", params.encodedArgs);
  }

  /// @dev Written on every save like the factory and resolver blocks, zeroed until deployed.
  function _serializeBatchPrecondition(
    address deployedAddress,
    bytes32 salt
  ) private returns (string memory) {
    string memory objectKey = "ccv_deployment_batch_precondition";
    vm.serializeAddress(objectKey, "address", deployedAddress);
    // No constructor arguments: the salt alone fixes the CREATE2 address.
    return vm.serializeBytes32(objectKey, "salt", salt);
  }

  /// @dev The objectKey carries the array index: the serializer keeps one in-memory
  ///      object per key for the whole run, so entries sharing a key would bleed fields
  ///      into each other.
  function _serializeVerifierEntry(
    Types.VerifierDeployment memory entry,
    uint256 index
  ) private returns (string memory) {
    string memory argsKey = string.concat("ccv_deployment_verifier_args_", vm.toString(index));
    vm.serializeAddress(argsKey, "feeAggregator", entry.feeAggregator);
    vm.serializeAddress(argsKey, "allowlistAdmin", entry.allowlistAdmin);
    vm.serializeString(argsKey, "storageLocations", entry.storageLocations);
    string memory argsJson = vm.serializeAddress(argsKey, "rmn", entry.rmn);

    string memory objectKey = string.concat("ccv_deployment_verifier_", vm.toString(index));
    vm.serializeString(objectKey, "versionTag", tagToString(entry.versionTag));
    vm.serializeAddress(objectKey, "address", entry.addr);
    vm.serializeString(objectKey, "contract", verifierContractName(entry.contractName));
    vm.serializeString(objectKey, "args", argsJson);
    return vm.serializeBytes(objectKey, "encodedArgs", entry.encodedArgs);
  }

  /// @dev Every args key is written for every adapter, zero where that contract does not
  ///      take it: a conditionally-emitted key would bleed between records in one run
  ///      (see _serializeFactory), and the reader parses them all strictly.
  function _serializeAdapterEntry(
    Types.PriceAdapterDeployment memory entry,
    uint256 index
  ) private returns (string memory) {
    Types.PriceAdapterConfig memory a = entry.args;
    string memory argsKey = string.concat("ccv_deployment_adapter_args_", vm.toString(index));
    vm.serializeAddress(argsKey, "token", a.token);
    vm.serializeAddress(argsKey, "rateFeed", a.rateFeed);
    vm.serializeAddress(argsKey, "usdFeed", a.usdFeed);
    vm.serializeUint(argsKey, "rateMaxStaleness", a.rateMaxStaleness);
    vm.serializeUint(argsKey, "usdMaxStaleness", a.usdMaxStaleness);
    vm.serializeAddress(argsKey, "sequencerUptimeFeed", a.sequencerUptimeFeed);
    string memory argsJson = vm.serializeUint(argsKey, "gracePeriod", a.gracePeriod);

    string memory objectKey = string.concat("ccv_deployment_adapter_", vm.toString(index));
    vm.serializeString(objectKey, "contract", a.contractName);
    vm.serializeAddress(objectKey, "address", entry.addr);
    vm.serializeString(objectKey, "args", argsJson);
    return vm.serializeBytes(objectKey, "encodedArgs", entry.encodedArgs);
  }

  // --------------------------------------------------------------------------
  //  bytes4 parsing
  // --------------------------------------------------------------------------
  /// @dev Parse a 4-byte hex string (e.g. "0x00010001") into bytes4 unambiguously.
  ///      Uses parseJsonBytes (dynamic) + explicit big-endian reconstruction, so the
  ///      result does not depend on Foundry's fixed-bytes padding convention.
  function _parseBytes4(
    string memory json,
    string memory key
  ) private pure returns (bytes4) {
    bytes memory raw = vm.parseJsonBytes(json, key);
    require(raw.length == 4, "ConfigLib: expected a 4-byte hex value");
    return _toBytes4(raw);
  }

  function _toBytes4(
    bytes memory raw
  ) private pure returns (bytes4 result) {
    uint32 accumulated = 0;
    for (uint256 i = 0; i < 4; ++i) {
      accumulated = (accumulated << 8) | uint32(uint8(raw[i]));
    }
    result = bytes4(accumulated);
  }

  /// @notice Renders a versionTag as "0x00010001". `vm.toString(bytes4)` is a trap: the
  ///         argument widens to bytes32 and prints 64 hex chars.
  function tagToString(
    bytes4 tag
  ) internal pure returns (string memory) {
    bytes memory raw = new bytes(4);
    for (uint256 i = 0; i < 4; ++i) {
      raw[i] = tag[i];
    }
    return vm.toString(raw);
  }

  /// @dev For callers without the cheatcode handle (plain contracts like ValidateConfig's loader).
  function addressToString(
    address value
  ) internal pure returns (string memory) {
    return vm.toString(value);
  }

  // --------------------------------------------------------------------------
  //  range-checked narrowing
  // --------------------------------------------------------------------------
  /// @dev Config numbers are hand-edited, so a bare downcast turns an out-of-range value
  ///      into a valid-looking smaller one with no error. A typo'd extra digit on a chain
  ///      selector is the dangerous case: any uint64 is a syntactically valid selector, so
  ///      nothing downstream can catch it and the lane targets the wrong chain.
  function _toUint64(
    uint256 value,
    string memory key
  ) private pure returns (uint64) {
    require(value <= type(uint64).max, string.concat("ConfigLib: ", key, " exceeds uint64"));
    // casting to 'uint64' is safe because the require above bounds `value`
    // forge-lint: disable-next-line(unsafe-typecast)
    return uint64(value);
  }

  function _toUint32(
    uint256 value,
    string memory key
  ) private pure returns (uint32) {
    require(value <= type(uint32).max, string.concat("ConfigLib: ", key, " exceeds uint32"));
    // casting to 'uint32' is safe because the require above bounds `value`
    // forge-lint: disable-next-line(unsafe-typecast)
    return uint32(value);
  }

  function _toUint16(
    uint256 value,
    string memory key
  ) private pure returns (uint16) {
    require(value <= type(uint16).max, string.concat("ConfigLib: ", key, " exceeds uint16"));
    // casting to 'uint16' is safe because the require above bounds `value`
    // forge-lint: disable-next-line(unsafe-typecast)
    return uint16(value);
  }

  function _toUint8(
    uint256 value,
    string memory key
  ) private pure returns (uint8) {
    require(value <= type(uint8).max, string.concat("ConfigLib: ", key, " exceeds uint8"));
    // casting to 'uint8' is safe because the require above bounds `value`
    // forge-lint: disable-next-line(unsafe-typecast)
    return uint8(value);
  }

  // --------------------------------------------------------------------------
  //  small string helpers
  // --------------------------------------------------------------------------
  function _hasPrefix(
    string memory text,
    string memory prefix
  ) private pure returns (bool) {
    bytes memory textBytes = bytes(text);
    bytes memory prefixBytes = bytes(prefix);
    if (prefixBytes.length > textBytes.length) return false;
    for (uint256 i = 0; i < prefixBytes.length; ++i) {
      if (textBytes[i] != prefixBytes[i]) return false;
    }
    return true;
  }

  function _hasSuffix(
    string memory text,
    string memory suffix
  ) private pure returns (bool) {
    bytes memory textBytes = bytes(text);
    bytes memory suffixBytes = bytes(suffix);
    if (suffixBytes.length > textBytes.length) return false;
    for (uint256 i = 0; i < suffixBytes.length; ++i) {
      if (textBytes[textBytes.length - suffixBytes.length + i] != suffixBytes[i]) return false;
    }
    return true;
  }

  /// @dev Byte-wise lexicographic `left < right`, for a deterministic `listLanes` order.
  function _stringLessThan(
    string memory left,
    string memory right
  ) private pure returns (bool) {
    bytes memory leftBytes = bytes(left);
    bytes memory rightBytes = bytes(right);
    uint256 shortest = leftBytes.length < rightBytes.length ? leftBytes.length : rightBytes.length;
    for (uint256 i = 0; i < shortest; ++i) {
      if (leftBytes[i] != rightBytes[i]) return uint8(leftBytes[i]) < uint8(rightBytes[i]);
    }
    return leftBytes.length < rightBytes.length;
  }

  /// @dev The text after the last '/' in `path`; all of `path` when it has none.
  function _fileName(
    string memory path
  ) private pure returns (string memory) {
    string[] memory segments = vm.split(path, "/");
    return segments[segments.length - 1];
  }
}
