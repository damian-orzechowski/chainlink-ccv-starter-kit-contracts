// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {BpsConfigLib} from "../../src/lib/BpsConfigLib.sol";
import {ConfigLib} from "../../src/lib/ConfigLib.sol";
import {Types} from "../../src/lib/Types.sol";
import {Script} from "forge-std/Script.sol";
import {Vm} from "forge-std/Vm.sol";
import {console2} from "forge-std/console2.sol";

/// @title ValidateConfig
/// @notice Eager, repo-wide config validation: parses EVERY real file under `config/`
///         through the same strict ConfigLib loaders the action scripts use, plus the
///         cross-file agreements (lane endpoints exist, selectors match, the operator
///         file carries a roles entry for every lane-pinned tag and the source's a
///         committee for it, no two lanes declare the same direction, a bidirectional
///         pair agrees on the tag and mirrors its selectors, every recorded resolver used
///         the repo-wide resolverSalt, every verifier and resolver roles entry names a
///         non-zero feeAggregator, every pricedTokens entry is well formed, on a bps
///         verifier, and its adapter address is in the deployment record). One
///         [PASS]/[FAIL] line per file, no RPC.
/// @dev The action scripts parse lazily — a broken file surfaces only when the first
///      script touches it, possibly mid-ceremony. This runs the same parses up front.
///
/// Usage:
///   make validate-config
///   forge script script/governance/ValidateConfig.s.sol --tc ValidateConfig --sig "run()"
/// @dev The strict loaders revert on the first defect and forge forbids `this.`-calls in
///      scripts, so the parses run through this deployed seam — try/catch on an external
///      call keeps the run going and reports every file.
contract ConfigLoader {
  Vm private constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

  function loadOperatorFile() external view returns (uint256 tagCount, bytes32 salt) {
    tagCount = ConfigLib.readVersionTags().length;
    salt = ConfigLib.readResolverSalt();
  }

  function loadChain(
    string calldata path
  ) external view returns (Types.ChainConfig memory) {
    return ConfigLib.readChainByPath(path);
  }

  /// @dev Returns only the alias and the zero-feeAggregator findings: the parse itself is
  ///      the test, and those are all the caller compares. Handing the whole struct back
  ///      across the seam costs nothing useful and is heavy to decode.
  function loadOperator(
    string calldata path
  ) external view returns (string memory aliasName, string memory zeroFeeAggregators) {
    Types.OperatorConfig memory operator = ConfigLib.readOperatorByPath(path);
    return (operator.aliasName, zeroFeeAggregatorRoles(operator));
  }

  /// @notice Comma-separated list of the roles entries whose feeAggregator is zero, or ""
  ///         when every verifier and the resolver name one.
  /// @dev A zero aggregator makes every fee withdrawal revert, stranding accrued fees.
  ///      DeployVerifier refuses one, SetDynamicConfig / SetFeeAggregator refuse one
  ///      unless ALLOW_ZERO_FEE_AGGREGATOR waives it; this catches it before either runs.
  function zeroFeeAggregatorRoles(
    Types.OperatorConfig memory operator
  ) public pure returns (string memory list) {
    for (uint256 i = 0; i < operator.verifiers.length; ++i) {
      if (operator.verifiers[i].roles.feeAggregator == address(0)) {
        list = _append(
          list,
          string.concat("verifiers[", ConfigLib.tagToString(operator.verifiers[i].versionTag), "].roles.feeAggregator")
        );
      }
    }
    if (operator.resolver.roles.feeAggregator == address(0)) {
      list = _append(list, "resolver.roles.feeAggregator");
    }
  }

  /// @notice The zero addresses among router, rmn and feeTokens, e.g. "router, feeTokens[1]";
  ///         "" when there are none.
  function zeroCoreAddresses(
    Types.ChainConfig memory chainConfig
  ) public pure returns (string memory list) {
    if (chainConfig.router == address(0)) list = _append(list, "router");
    if (chainConfig.rmn == address(0)) list = _append(list, "rmn");
    for (uint256 i = 0; i < chainConfig.feeTokens.length; ++i) {
      if (chainConfig.feeTokens[i] == address(0)) {
        list = _append(list, string.concat("feeTokens[", vm.toString(i), "]"));
      }
    }
  }

  function _append(
    string memory list,
    string memory item
  ) private pure returns (string memory) {
    return bytes(list).length == 0 ? item : string.concat(list, ", ", item);
  }

  function loadLane(
    string calldata path
  ) external view returns (Types.LaneConfig memory) {
    return ConfigLib.readLaneByPath(path);
  }

  function loadDeployment(
    string calldata path
  ) external view returns (Types.Deployment memory) {
    return ConfigLib.readDeploymentByPath(path);
  }

  /// @notice What a lane endpoint is compared against: the chain file's selector, and
  ///         whether the operator file declares the tag and with what committee threshold.
  /// @dev Through the seam because either file may be malformed (reported by its own
  ///      layer); the caller catches the revert instead of aborting the run.
  function laneEndpoint(
    string calldata aliasName,
    bytes4 versionTag
  ) external view returns (uint64 chainSelector, bool hasTag, uint8 threshold) {
    chainSelector = ConfigLib.readChainOrEmpty(aliasName).chainSelector;
    // Read by path: a file that declares another alias still loads here, and _checkOperator reports it.
    Types.OperatorConfig memory operator;
    string memory operatorPath = ConfigLib.operatorPath(aliasName);
    if (vm.exists(operatorPath)) operator = ConfigLib.readOperatorByPath(operatorPath);
    hasTag = ConfigLib.hasVerifierConfigTag(operator, versionTag);
    if (hasTag) threshold = ConfigLib.verifierConfigByTag(operator, versionTag).signatureConfig.threshold;
  }

  /// @notice The operator file's rule findings (see `operatorRuleFindings`).
  function loadOperatorRules(
    string calldata path,
    bool allowWeakCommittee
  ) external view returns (string memory) {
    return operatorRuleFindings(ConfigLib.readOperatorByPath(path), ConfigLib.readVersionTags(), allowWeakCommittee);
  }

  /// @notice Comma-separated problems in one lane's own fields, or "": each would revert
  ///         on chain or leave the lane file meaning something other than it says.
  function laneFieldFindings(
    Types.LaneConfig memory lane
  ) public pure returns (string memory list) {
    // BaseVerifier reverts DestGasCannotBeZero on apply-remote-config, even while paused.
    if (lane.remote.gasForVerification == 0) {
      list =
        _append(list, "remoteChainConfig.gasForVerification is 0 - apply-remote-config reverts DestGasCannotBeZero");
    }
    address[] memory senders = lane.allowlist.allowedSenders;
    // Adding senders with the allowlist off reverts InvalidAllowListRequest.
    if (senders.length != 0 && !lane.allowlist.allowlistEnabled) {
      list =
        _append(list, "allowlist.allowedSenders is non-empty but allowlistEnabled is false - apply-allowlists reverts");
    }
    for (uint256 i = 0; i < senders.length; ++i) {
      if (senders[i] == address(0)) list = _append(list, "allowlist.allowedSenders has the zero address");
      for (uint256 j = i + 1; j < senders.length; ++j) {
        if (senders[i] == senders[j]) {
          list = _append(
            list, string.concat("allowlist.allowedSenders lists ", ConfigLib.addressToString(senders[i]), " twice")
          );
        }
      }
    }
  }

  /// @notice Comma-separated problems with an operator file's verifier entries, or "":
  ///         a tag outside the config/operator.json catalog, and a committee that breaks
  ///         the contract's hard rules or ApplySignatureConfigs' policy (threshold above
  ///         2/3 and below N; waived, like there, by ALLOW_WEAK_COMMITTEE). An entry with
  ///         no committee at all (threshold 0, no signers) is a destination-only entry:
  ///         the lane check fails it where it is a lane's source.
  function operatorRuleFindings(
    Types.OperatorConfig memory operator,
    bytes4[] memory catalog,
    bool allowWeakCommittee
  ) public pure returns (string memory list) {
    for (uint256 i = 0; i < operator.verifiers.length; ++i) {
      string memory tag = ConfigLib.tagToString(operator.verifiers[i].versionTag);
      bool known = false;
      for (uint256 j = 0; j < catalog.length && !known; ++j) {
        known = catalog[j] == operator.verifiers[i].versionTag;
      }
      if (!known) {
        list = _append(list, string.concat("verifiers[", tag, "] is not catalogued in config/operator.json"));
      }
      string memory problem = committeeFinding(operator.verifiers[i].signatureConfig, allowWeakCommittee);
      if (bytes(problem).length != 0) {
        list = _append(list, string.concat("verifiers[", tag, "].signatureConfig ", problem));
      }
    }
  }

  /// @notice The first rule a committee breaks, or "". Mirrors ApplySignatureConfigs.
  function committeeFinding(
    Types.SignatureConfig memory committee,
    bool allowWeakCommittee
  ) public pure returns (string memory) {
    uint256 n = committee.signers.length;
    uint256 threshold = committee.threshold;
    if (threshold == 0 && n == 0) return ""; // no committee declared
    if (n == 0) return "has a threshold but no signers";
    if (threshold == 0 || threshold > n) return "threshold must be in [1, signers.length]";
    for (uint256 i = 0; i < n; ++i) {
      if (committee.signers[i] == address(0)) return "has a zero-address signer";
      for (uint256 j = i + 1; j < n; ++j) {
        if (committee.signers[i] == committee.signers[j]) {
          return string.concat("lists signer ", ConfigLib.addressToString(committee.signers[i]), " twice");
        }
      }
    }
    if (allowWeakCommittee) return "";
    if (n == 1) return "is 1-of-1 (set ALLOW_WEAK_COMMITTEE=true for test committees)";
    if (threshold == n) return "is N-of-N: no redundancy (set ALLOW_WEAK_COMMITTEE=true for test committees)";
    if (threshold * 3 <= n * 2) {
      return "threshold does not exceed 2/3 of the signers (set ALLOW_WEAK_COMMITTEE=true for test committees)";
    }
    return "";
  }

  /// @notice Comma-separated verifiers whose recorded rmn differs from the chain file's, or "".
  /// @dev rmn is immutable on a verifier: a record that disagrees means the verifier was
  ///      built against another RMN, or the chain file was re-synced since.
  function rmnFindings(
    Types.Deployment memory deployment,
    address chainRmn
  ) public pure returns (string memory list) {
    for (uint256 i = 0; i < deployment.verifiers.length; ++i) {
      if (deployment.verifiers[i].rmn == chainRmn) continue;
      list = _append(
        list,
        string.concat(
          "verifier ",
          ConfigLib.tagToString(deployment.verifiers[i].versionTag),
          " recorded rmn ",
          ConfigLib.addressToString(deployment.verifiers[i].rmn),
          " but config/chains has ",
          ConfigLib.addressToString(chainRmn)
        )
      );
    }
  }
}

/// @dev The bps-only keys, through their own seam so the stock path above is unchanged.
///      Each call reverts with the reason a file fails.
contract BpsConfigLoader {
  /// @notice A lane's `bpsFeeConfig`: the setFeeConfig bounds (enforced by the loader),
  ///         and a declared policy must not target a verifier recorded as a stock one.
  function checkLane(
    string calldata path
  ) external view returns (bool declared) {
    BpsConfigLib.LaneBpsFee memory lane = BpsConfigLib.readLaneBpsFeeByPath(path);
    declared = BpsConfigLib.isDeclared(lane.fee);
    if (declared) {
      BpsConfigLib.requireBpsTargetIfDeclared(
        ConfigLib.readDeploymentOrEmpty(lane.sourceAlias), lane.versionTag, string.concat("lane ", lane.laneName)
      );
    }
  }

  /// @notice Checks the operator file at `path` against the chain's deployment record,
  ///         or against an empty record when the chain has none yet. The record is read
  ///         only when an entry declares `requireAllTokensPriced` or `pricedTokens`.
  function checkOperator(
    string calldata path,
    string calldata aliasName
  ) external view {
    BpsConfigLib.VerifierBpsPolicy[] memory policies = BpsConfigLib.readVerifierPoliciesByPath(path);
    for (uint256 i = 0; i < policies.length; ++i) {
      if (policies[i].requireAllTokensPriced || policies[i].pricedTokens.length != 0) {
        _checkPolicies(policies, ConfigLib.readDeploymentOrEmpty(aliasName));
        return;
      }
    }
  }

  /// @notice Checks the operator file at `path` against `deployment`.
  function checkOperatorAgainst(
    string calldata path,
    Types.Deployment calldata deployment
  ) external view {
    _checkPolicies(BpsConfigLib.readVerifierPoliciesByPath(path), deployment);
  }

  /// @dev Each verifier entry's `requireAllTokensPriced` and `pricedTokens` (shape
  ///      enforced by the loader), same target rule. Each `pricedTokens` adapter address
  ///      must be in `deployment`, recorded for the same token.
  function _checkPolicies(
    BpsConfigLib.VerifierBpsPolicy[] memory policies,
    Types.Deployment memory deployment
  ) private pure {
    for (uint256 i = 0; i < policies.length; ++i) {
      if (policies[i].requireAllTokensPriced) {
        BpsConfigLib.requireBpsTargetIfDeclared(deployment, policies[i].versionTag, "requireAllTokensPriced");
      }
      if (policies[i].pricedTokens.length != 0) {
        BpsConfigLib.requireBpsTargetIfDeclared(deployment, policies[i].versionTag, "pricedTokens");
        BpsConfigLib.requireRecordedAdapters(deployment, policies[i].pricedTokens);
      }
    }
  }
}

contract ValidateConfig is Script {
  error ValidationFailed(uint256 failures);

  ConfigLoader private s_loader;
  BpsConfigLoader private s_bpsLoader;

  // Mirrors ConfigLib's private dir layout.
  string private constant CHAINS_DIR = "config/chains/";
  string private constant LANES_DIR = "config/operator/lanes/";
  string private constant OPERATOR_DIR = "config/operator/chains/";
  string private constant DEPLOYMENTS_DIR = "config/deployments/";

  uint256 private s_checked;
  uint256 private s_failures;
  // Set once config/operator.json parses; the deployments check compares recorded salts to it.
  bool private s_haveSalt;
  bytes32 private s_resolverSalt;
  // ALLOW_ZERO_FEE_AGGREGATOR: the same waiver SetDynamicConfig / SetFeeAggregator honour.
  bool private s_allowZeroFeeAggregator;

  function run() external {
    console2.log(
      "[ValidateConfig] parsing every real file under config/ (templates, examples, zz-scratch fixtures skipped)"
    );
    s_loader = new ConfigLoader();
    vm.allowCheatcodes(address(s_loader));
    s_allowZeroFeeAggregator = vm.envOr("ALLOW_ZERO_FEE_AGGREGATOR", false);
    s_bpsLoader = new BpsConfigLoader();
    vm.allowCheatcodes(address(s_bpsLoader));

    _checkOperatorFile();
    _checkChains();
    _checkOperator(_realJsonFiles(OPERATOR_DIR));
    _checkLanes();
    _checkDeployments();
    _checkInvariants();

    console2.log("[ValidateConfig] files checked:", s_checked);
    if (s_failures > 0) {
      console2.log("DRIFT_DETECTED config validation failures:", s_failures);
      revert ValidationFailed(s_failures);
    }
    console2.log("[ValidateConfig] OK");
  }

  // ---------------------------------------------------------------------------
  //  layers
  // ---------------------------------------------------------------------------

  function _checkOperatorFile() private {
    string memory rel = "config/operator.json";
    if (!vm.exists(rel)) {
      _fail(rel, "missing - run: make seed-operator-config");
      return;
    }
    try s_loader.loadOperatorFile() returns (uint256 n, bytes32 salt) {
      s_haveSalt = true;
      s_resolverSalt = salt;
      // An empty catalog cannot serve any lane: requireKnownTag rejects every tag.
      if (n == 0) {
        _fail(rel, "no versionTags catalogued - add the tag each lane pins, e.g. 0x00010001");
      } else {
        _pass(rel, string.concat(vm.toString(n), " tags"));
      }
    } catch Error(string memory reason) {
      _fail(rel, reason);
    } catch {
      _fail(rel, "malformed");
    }
  }

  function _checkChains() private {
    string[] memory paths = _realJsonFiles(CHAINS_DIR);

    for (uint256 i = 0; i < paths.length; ++i) {
      string memory aliasName = _basename(paths[i]);
      string memory rel = string.concat(CHAINS_DIR, aliasName, ".json");
      try s_loader.loadChain(paths[i]) returns (Types.ChainConfig memory chainConfig) {
        if (!_eq(chainConfig.aliasName, aliasName)) {
          _fail(rel, string.concat("declares alias '", chainConfig.aliasName, "' (must equal the filename)"));
          continue;
        }
        if (chainConfig.chainId == 0) {
          _fail(rel, string.concat("chainId is zero - run: make sync-chain CHAIN=", aliasName));
          continue;
        }
        string memory zeroes = s_loader.zeroCoreAddresses(chainConfig);
        if (bytes(zeroes).length != 0) {
          _fail(
            rel,
            string.concat(
              "zero address: ",
              zeroes,
              " - for router or rmn run: make sync-chain CHAIN=",
              aliasName,
              "; delete a zero feeTokens entry by hand, the sync keeps it"
            )
          );
          continue;
        }
        _pass(rel, "");
      } catch Error(string memory reason) {
        _fail(rel, reason);
      } catch {
        _fail(rel, "malformed");
      }
    }
  }

  /// @notice The operator-file check alone, on the files the caller supplies, with the
  ///         zero-feeAggregator waiver on or off.
  /// @dev Reverts `ValidationFailed` like `run()` when any file fails.
  function checkOperator(
    string[] memory paths,
    bool allowZeroFeeAggregator
  ) external {
    s_loader = new ConfigLoader();
    vm.allowCheatcodes(address(s_loader));
    s_bpsLoader = new BpsConfigLoader();
    vm.allowCheatcodes(address(s_bpsLoader));
    s_allowZeroFeeAggregator = allowZeroFeeAggregator;
    _checkOperator(paths);
    if (s_failures > 0) revert ValidationFailed(s_failures);
  }

  function _checkOperator(
    string[] memory paths
  ) private {
    for (uint256 i = 0; i < paths.length; ++i) {
      string memory aliasName = _basename(paths[i]);
      string memory rel = string.concat(OPERATOR_DIR, aliasName, ".json");
      try s_loader.loadOperator(paths[i]) returns (string memory declared, string memory zeroFeeAggregators) {
        if (!_eq(declared, aliasName)) {
          _fail(rel, string.concat("declares alias '", declared, "' (must equal the filename)"));
        } else if (bytes(zeroFeeAggregators).length != 0 && !s_allowZeroFeeAggregator) {
          _fail(
            rel,
            string.concat(
              "zero ",
              zeroFeeAggregators,
              " - fee withdrawals would revert and strand fees; set it (or ALLOW_ZERO_FEE_AGGREGATOR=true)"
            )
          );
        } else if (bytes(zeroFeeAggregators).length != 0) {
          _pass(rel, string.concat("WARN zero ", zeroFeeAggregators, ", waived by ALLOW_ZERO_FEE_AGGREGATOR"));
          _checkOperatorBps(rel, paths[i], aliasName);
        } else {
          _pass(rel, "");
          _checkOperatorBps(rel, paths[i], aliasName);
        }
      } catch Error(string memory reason) {
        _fail(rel, reason);
      } catch {
        _fail(rel, "malformed");
      }
    }
  }

  function _checkLanes() private {
    string[] memory paths = ConfigLib.listLanes();
    Types.LaneConfig[] memory parsed = new Types.LaneConfig[](paths.length);
    uint256 parsedCount = 0;

    for (uint256 i = 0; i < paths.length; ++i) {
      string memory laneName = _basename(paths[i]);
      string memory rel = string.concat(LANES_DIR, laneName, ".json");
      try s_loader.loadLane(paths[i]) returns (Types.LaneConfig memory lane) {
        if (!_eq(lane.name, laneName)) {
          _fail(rel, string.concat("declares name '", lane.name, "' (must equal the filename)"));
          continue;
        }
        _pass(rel, "");
        _checkLaneBps(rel, paths[i]);
        _checkLaneEndpoint(rel, lane, lane.source.aliasName, lane.source.chainSelector, "source");
        _checkLaneEndpoint(rel, lane, lane.dest.aliasName, lane.dest.chainSelector, "dest");
        string memory fieldFindings = s_loader.laneFieldFindings(lane);
        if (bytes(fieldFindings).length != 0) _fail(rel, fieldFindings);
        parsed[parsedCount++] = lane;
      } catch Error(string memory reason) {
        _fail(rel, reason);
      } catch {
        _fail(rel, "malformed");
      }
    }

    // Trimmed to what actually parsed, so the cross-lane checks can trust `.length`.
    Types.LaneConfig[] memory lanes = new Types.LaneConfig[](parsedCount);
    for (uint256 i = 0; i < parsedCount; ++i) {
      lanes[i] = parsed[i];
    }

    _checkLanePairs(lanes);
  }

  /// @notice The cross-lane check alone, on lanes the caller supplies.
  /// @dev Reverts `ValidationFailed` like `run()` when any pair fails.
  function checkLanePairs(
    Types.LaneConfig[] memory lanes
  ) external {
    _checkLanePairs(lanes);
    if (s_failures > 0) revert ValidationFailed(s_failures);
  }

  /// @dev A bidirectional lane is TWO files and nothing forces them to agree. Two files
  ///      pair when each one's `source.alias` is the other's `dest.alias`. The tag is a
  ///      cross-chain identity, so a divergence means the files describe different
  ///      topologies. `i < j` reports each pair once; a one-way lane has no reverse.
  ///      Two files for the same direction fail whatever their tags.
  function _checkLanePairs(
    Types.LaneConfig[] memory lanes
  ) private {
    for (uint256 i = 0; i < lanes.length; ++i) {
      for (uint256 j = i + 1; j < lanes.length; ++j) {
        if (ConfigLib.sameDirection(lanes[i], lanes[j])) {
          _fail(
            string.concat(LANES_DIR, lanes[j].name, ".json"),
            string.concat(
              "declares the same direction as ", LANES_DIR, lanes[i].name, ".json - one file per directed lane"
            )
          );
          continue;
        }

        bool isReverse = _eq(lanes[i].source.aliasName, lanes[j].dest.aliasName)
          && _eq(lanes[i].dest.aliasName, lanes[j].source.aliasName);
        if (!isReverse) continue;

        string memory rel = string.concat(LANES_DIR, lanes[i].name, ".json");
        if (lanes[i].versionTag != lanes[j].versionTag) {
          _fail(
            rel,
            string.concat(
              "versionTag ",
              ConfigLib.tagToString(lanes[i].versionTag),
              " but reverse lane ",
              lanes[j].name,
              " pins ",
              ConfigLib.tagToString(lanes[j].versionTag),
              " - a lane pair shares one tag"
            )
          );
        }
        if (
          lanes[i].source.chainSelector != lanes[j].dest.chainSelector
            || lanes[i].dest.chainSelector != lanes[j].source.chainSelector
        ) {
          _fail(rel, string.concat("chain selectors do not mirror reverse lane ", lanes[j].name));
        }
      }
    }
  }

  /// @dev Per endpoint: the chain file must exist and agree on the selector, and the
  ///      operator file must carry a verifiers[] entry for the lane's tag — DeployVerifier
  ///      refuses without one, so a gap here fails the ceremony later anyway. The source
  ///      must also declare the committee every destination applies for this lane, and an
  ///      explicit non-zero lane router must equal the source chain file's router.
  function _checkLaneEndpoint(
    string memory lanePath,
    Types.LaneConfig memory lane,
    string memory aliasName,
    uint64 laneSelector,
    string memory side
  ) private {
    string memory chainPath = string.concat(CHAINS_DIR, aliasName, ".json");
    if (!vm.exists(chainPath)) {
      _fail(
        lanePath,
        string.concat(
          side, " chain has no config - run: make add-chain CHAIN=", aliasName, " SELECTOR=", vm.toString(laneSelector)
        )
      );
      return;
    }
    // Through the seam: a malformed chain or operator file is reported by its own layer,
    // and must not abort the run here before the remaining lanes and deployments.
    // zeroed explicitly: the catch returns before any of them is read
    uint64 selector = 0;
    bool hasTag = false;
    uint8 threshold = 0;
    try s_loader.laneEndpoint(aliasName, lane.versionTag) returns (uint64 sel, bool has, uint8 minSigs) {
      (selector, hasTag, threshold) = (sel, has, minSigs);
    } catch {
      _fail(
        lanePath,
        string.concat(
          side,
          " endpoint not checked - config/chains/",
          aliasName,
          ".json or config/operator/chains/",
          aliasName,
          ".json does not parse (see its own line)"
        )
      );
      return;
    }
    if (selector != laneSelector) {
      _fail(
        lanePath,
        string.concat(side, " selector does not match ", chainPath, " - the chain file is API-synced; fix the lane")
      );
    }
    // The chain file parsed above, so this read cannot revert.
    if (_eq(side, "source")) _checkLaneRouter(lanePath, lane, ConfigLib.readChainOrEmpty(aliasName));
    if (!hasTag) {
      _fail(
        lanePath,
        string.concat(
          "operator/chains/",
          aliasName,
          ".json has no verifiers[] entry for tag ",
          ConfigLib.tagToString(lane.versionTag),
          " - add one; deploy-verifier refuses without it"
        )
      );
    }
    if (_eq(side, "source") && hasTag && threshold == 0) {
      _fail(
        lanePath,
        string.concat(
          "operator/chains/",
          aliasName,
          ".json declares no committee for tag ",
          ConfigLib.tagToString(lane.versionTag),
          " - signatureConfig signs messages leaving this chain; every destination applies it"
        )
      );
    }
  }

  /// @notice One endpoint's checks alone, on a lane the caller supplies: the lane's source
  ///         endpoint when `side` is "source", its dest endpoint otherwise.
  /// @dev Reverts `ValidationFailed` like `run()` when any check fails.
  function checkLaneEndpoint(
    Types.LaneConfig memory lane,
    string memory side
  ) external {
    s_loader = new ConfigLoader();
    vm.allowCheatcodes(address(s_loader));
    string memory lanePath = string.concat(LANES_DIR, lane.name, ".json");
    if (_eq(side, "source")) {
      _checkLaneEndpoint(lanePath, lane, lane.source.aliasName, lane.source.chainSelector, side);
    } else {
      _checkLaneEndpoint(lanePath, lane, lane.dest.aliasName, lane.dest.chainSelector, side);
    }
    if (s_failures > 0) revert ValidationFailed(s_failures);
  }

  function _checkLaneRouter(
    string memory lanePath,
    Types.LaneConfig memory lane,
    Types.ChainConfig memory sourceChain
  ) private {
    string memory routerError = ConfigLib.laneRouterError(lane, sourceChain);
    if (bytes(routerError).length != 0) _fail(lanePath, routerError);
  }

  /// @dev Bps-only keys, reported against the same file. Silent when the file has none.
  function _checkLaneBps(
    string memory rel,
    string memory path
  ) private {
    try s_bpsLoader.checkLane(path) returns (bool) {}
    catch Error(string memory reason) {
      _fail(rel, reason);
    } catch {
      _fail(rel, "bpsFeeConfig malformed");
    }
  }

  function _checkOperatorBps(
    string memory rel,
    string memory path,
    string memory aliasName
  ) private {
    try s_bpsLoader.checkOperator(path, aliasName) {}
    catch Error(string memory reason) {
      _fail(rel, reason);
    } catch {
      _fail(rel, "requireAllTokensPriced or pricedTokens malformed");
    }
  }

  function _checkDeployments() private {
    string[] memory paths = _realJsonFiles(DEPLOYMENTS_DIR);
    for (uint256 i = 0; i < paths.length; ++i) {
      string memory aliasName = _basename(paths[i]);
      string memory rel = string.concat(DEPLOYMENTS_DIR, aliasName, ".json");
      try s_loader.loadDeployment(paths[i]) returns (Types.Deployment memory deployment) {
        if (!_eq(deployment.aliasName, aliasName)) {
          _fail(rel, string.concat("declares alias '", deployment.aliasName, "' (must equal the filename)"));
        } else if (s_haveSalt && deployment.resolver != address(0) && deployment.resolverParams.salt != s_resolverSalt)
        {
          _fail(rel, "recorded resolver salt differs from config/operator.json resolverSalt");
        } else {
          _pass(rel, "");
        }
      } catch Error(string memory reason) {
        _fail(rel, reason);
      } catch {
        _fail(rel, "malformed");
      }
    }
  }

  // ---------------------------------------------------------------------------
  //  cross-file invariants the contracts or later scripts enforce
  // ---------------------------------------------------------------------------

  /// @dev Files that do not parse were reported by their own layer and are skipped here.
  function _checkInvariants() private {
    bool allowWeakCommittee = vm.envOr("ALLOW_WEAK_COMMITTEE", false);

    // ---- operator files: catalogued tags, committee rules ----
    string[] memory operatorPaths = _realJsonFiles(OPERATOR_DIR);
    for (uint256 i = 0; i < operatorPaths.length; ++i) {
      string memory rel = string.concat(OPERATOR_DIR, _basename(operatorPaths[i]), ".json");
      try s_loader.loadOperatorRules(operatorPaths[i], allowWeakCommittee) returns (string memory findings) {
        if (bytes(findings).length != 0) _fail(rel, findings);
      } catch {}
    }

    // ---- chain files: no two share a chainId or selector ----
    string[] memory chainPaths = _realJsonFiles(CHAINS_DIR);
    Types.ChainConfig[] memory chains = new Types.ChainConfig[](chainPaths.length);
    uint256 n = 0;
    for (uint256 i = 0; i < chainPaths.length; ++i) {
      try s_loader.loadChain(chainPaths[i]) returns (Types.ChainConfig memory chainConfig) {
        chains[n++] = chainConfig;
      } catch {}
    }
    _checkChainIdentities(_trimChains(chains, n));

    // ---- deployment records: resolver parity, rmn vs chain file ----
    string[] memory deploymentPaths = _realJsonFiles(DEPLOYMENTS_DIR);
    Types.Deployment[] memory deployments = new Types.Deployment[](deploymentPaths.length);
    n = 0;
    for (uint256 i = 0; i < deploymentPaths.length; ++i) {
      try s_loader.loadDeployment(deploymentPaths[i]) returns (Types.Deployment memory deployment) {
        deployments[n++] = deployment;
        _checkRecordedRmn(deployment);
      } catch {}
    }
    Types.Deployment[] memory parsed = new Types.Deployment[](n);
    for (uint256 i = 0; i < n; ++i) {
      parsed[i] = deployments[i];
    }
    _checkResolverParity(parsed);
  }

  /// @notice The chain-identity check alone, on chains the caller supplies.
  /// @dev Reverts `ValidationFailed` like `run()` when any chain fails.
  function checkChainIdentities(
    Types.ChainConfig[] memory chains
  ) external {
    _checkChainIdentities(chains);
    if (s_failures > 0) revert ValidationFailed(s_failures);
  }

  /// @dev Two files naming one chain split its config: scripts pick one by alias and the
  ///      other silently stops describing anything.
  function _checkChainIdentities(
    Types.ChainConfig[] memory chains
  ) private {
    for (uint256 i = 0; i < chains.length; ++i) {
      for (uint256 j = i + 1; j < chains.length; ++j) {
        string memory rel = string.concat(CHAINS_DIR, chains[j].aliasName, ".json");
        string memory other = string.concat(CHAINS_DIR, chains[i].aliasName, ".json");
        if (chains[i].chainId == chains[j].chainId) {
          _fail(rel, string.concat("chainId ", vm.toString(chains[j].chainId), " is also declared by ", other));
        }
        if (chains[i].chainSelector == chains[j].chainSelector) {
          _fail(
            rel, string.concat("chainSelector ", vm.toString(chains[j].chainSelector), " is also declared by ", other)
          );
        }
      }
    }
  }

  /// @notice The resolver-parity check alone, on records the caller supplies.
  /// @dev Reverts `ValidationFailed` like `run()` when any record fails.
  function checkResolverParity(
    Types.Deployment[] memory deployments
  ) external {
    _checkResolverParity(deployments);
    if (s_failures > 0) revert ValidationFailed(s_failures);
  }

  /// @dev The resolver is the fleet's one cross-chain address: every chain that records
  ///      one must record the same. Compared against the first record that has one.
  function _checkResolverParity(
    Types.Deployment[] memory deployments
  ) private {
    uint256 first = deployments.length;
    for (uint256 i = 0; i < deployments.length; ++i) {
      if (deployments[i].resolver == address(0)) continue;
      if (first == deployments.length) {
        first = i;
        continue;
      }
      if (deployments[i].resolver == deployments[first].resolver) continue;
      _fail(
        string.concat(DEPLOYMENTS_DIR, deployments[i].aliasName, ".json"),
        string.concat(
          "resolver ",
          vm.toString(deployments[i].resolver),
          " differs from ",
          vm.toString(deployments[first].resolver),
          " in ",
          DEPLOYMENTS_DIR,
          deployments[first].aliasName,
          ".json - the resolver must be at one address on every chain"
        )
      );
    }
  }

  function _checkRecordedRmn(
    Types.Deployment memory deployment
  ) private {
    if (deployment.verifiers.length == 0) return;
    string memory chainFile = string.concat(CHAINS_DIR, deployment.aliasName, ".json");
    if (!vm.exists(chainFile)) return; // reported by the lane / chain layers
    try s_loader.loadChain(chainFile) returns (Types.ChainConfig memory chainConfig) {
      string memory findings = s_loader.rmnFindings(deployment, chainConfig.rmn);
      if (bytes(findings).length != 0) {
        _fail(string.concat(DEPLOYMENTS_DIR, deployment.aliasName, ".json"), findings);
      }
    } catch {}
  }

  function _trimChains(
    Types.ChainConfig[] memory buf,
    uint256 n
  ) private pure returns (Types.ChainConfig[] memory out) {
    out = new Types.ChainConfig[](n);
    for (uint256 i = 0; i < n; ++i) {
      out[i] = buf[i];
    }
  }

  // ---------------------------------------------------------------------------
  //  reporting + path helpers
  // ---------------------------------------------------------------------------

  function _pass(
    string memory path,
    string memory note
  ) private {
    ++s_checked;
    console2.log(string.concat("  [PASS] ", path, bytes(note).length == 0 ? "" : string.concat(" (", note, ")")));
  }

  function _fail(
    string memory path,
    string memory reason
  ) private {
    ++s_checked;
    ++s_failures;
    console2.log(string.concat("  [FAIL] ", path, ": ", reason));
  }

  /// @dev Real config files only: `.json`, not templates, not examples, not test
  ///      fixtures (`zz-scratch-` is the repo-wide fixture marker, cf. deployments-report.sh).
  function _realJsonFiles(
    string memory dir
  ) private view returns (string[] memory paths) {
    if (!vm.exists(dir)) return new string[](0);
    return ConfigLib.listRealJsonFiles(dir);
  }

  /// @dev `vm.readDir` returns absolute paths, so split on the last '/' rather than
  ///      stripping a relative prefix; then drop the ".json" suffix.
  function _basename(
    string memory path
  ) private pure returns (string memory) {
    bytes memory p = bytes(path);
    uint256 start = 0;
    for (uint256 i = 0; i < p.length; ++i) {
      if (p[i] == "/") start = i + 1;
    }
    bytes memory out = new bytes(p.length - start - 5);
    for (uint256 i = 0; i < out.length; ++i) {
      out[i] = p[start + i];
    }
    return string(out);
  }

  function _eq(
    string memory a,
    string memory b
  ) private pure returns (bool) {
    return keccak256(bytes(a)) == keccak256(bytes(b));
  }
}
