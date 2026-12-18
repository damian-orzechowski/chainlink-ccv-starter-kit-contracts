// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {BaseScript} from "../../src/lib/BaseScript.sol";
import {ConfigLib} from "../../src/lib/ConfigLib.sol";
import {Types} from "../../src/lib/Types.sol";
import {CommitteeVerifier} from "@chainlink/contracts-ccip/contracts/ccvs/CommitteeVerifier.sol";
import {VersionedVerifierResolver} from "@chainlink/contracts-ccip/contracts/ccvs/VersionedVerifierResolver.sol";
import {IERC20} from "@openzeppelin/contracts@5.3.0/token/ERC20/IERC20.sol";
import {console2} from "forge-std/console2.sol";

/// @title SweepFees
/// @notice Sweeps accrued fee-token balances from every recorded verifier and the
///         resolver to their (distinct) fee aggregators via the permissionless
///         withdrawFeeTokens.
/// @dev Fails per contract and per token, never per chain. A contract is skipped while
///      neither chain nor config/operator/chains/<alias>.json names its aggregator, and
///      skipped with a WARN when it cannot be swept safely: no code at its recorded address,
///      the wrong contract there, no roles entry, or an aggregator the two sides disagree on.
///      A fee token that is zero, codeless or not an ERC20 is skipped with a WARN for every
///      contract. Skipping moves no funds, so one broken entry never blocks the healthy ones,
///      above all the resolver, where OnRamp sends the CCV fees.
///      Reads chain state at build time, so --rpc-url is required even in SAFE mode.
/// @dev Zero-balance tokens are omitted by default; SKIP_ZERO_BALANCES=false stages
///      every configured token, for batches executed long after they are built.
/// @dev A token that reverts on transfer (paused, or the aggregator blacklisted) cannot be
///      seen at build time and reverts the whole batch. Narrow the sweep around it:
///        SWEEP_TARGET=resolver | <versionTag>   only that contract (default: all)
///        SWEEP_TOKENS=<addr>,<addr>             only these configured fee tokens (default: all)
///      A targeted run writes its own batch, sweep-fees-<target>.
contract SweepFees is BaseScript {
  /// @notice Which contracts and tokens one run sweeps. The default (all false / empty)
  ///         is every recorded contract and every configured fee token.
  struct Scope {
    bool onlyResolver;
    bool onlyVerifier;
    bytes4 verifierTag;
    address[] tokens; // empty: every configured fee token
  }

  function run(
    string calldata chainAlias
  ) external {
    _initOutput(chainAlias);
    bool skipZeroBalances = vm.envOr("SKIP_ZERO_BALANCES", true);

    Types.Deployment memory deployment = ConfigLib.readDeployment(chainAlias);
    Types.ChainConfig memory chainConfig = ConfigLib.readChain(chainAlias);
    Types.OperatorConfig memory operator = ConfigLib.readOperator(chainAlias);
    Scope memory scope =
      parseScope(vm.envOr("SWEEP_TARGET", string("")), vm.envOr("SWEEP_TOKENS", ",", new address[](0)));
    _run(chainAlias, deployment, operator, chainConfig.feeTokens, skipZeroBalances, scope);
  }

  /// @notice Parses SWEEP_TARGET: empty for every contract, `resolver`, or a versionTag.
  function parseScope(
    string memory target,
    address[] memory tokens
  ) public pure returns (Scope memory scope) {
    scope.tokens = tokens;
    if (bytes(target).length == 0) return scope;
    if (keccak256(bytes(target)) == keccak256("resolver")) {
      scope.onlyResolver = true;
      return scope;
    }
    require(
      bytes(target).length == 10 && bytes(target)[0] == "0" && bytes(target)[1] == "x",
      string.concat("SweepFees: SWEEP_TARGET must be `resolver` or a 4-byte versionTag like 0x00010001, got ", target)
    );
    scope.onlyVerifier = true;
    // casting to 'bytes4' is safe because the check above admits exactly 4 bytes of hex
    // forge-lint: disable-next-line(unsafe-typecast)
    scope.verifierTag = bytes4(vm.parseBytes(target));
  }

  /// @dev run() past output selection, with its config reads as parameters so a test can
  ///      drive it without the env or `config/`. Every path ends in the one `_flush`.
  function _run(
    string memory chainAlias,
    Types.Deployment memory deployment,
    Types.OperatorConfig memory operator,
    address[] memory feeTokens,
    bool skipZeroBalances
  ) internal {
    Scope memory everything;
    _run(chainAlias, deployment, operator, feeTokens, skipZeroBalances, everything);
  }

  function _run(
    string memory chainAlias,
    Types.Deployment memory deployment,
    Types.OperatorConfig memory operator,
    address[] memory feeTokens,
    bool skipZeroBalances,
    Scope memory scope
  ) internal {
    console2.log("[SweepFees] chain:", chainAlias);
    if (feeTokens.length == 0) {
      console2.log(string.concat("  no feeTokens in config/chains/", chainAlias, ".json; nothing to sweep (no-op)"));
    } else {
      (Call[] memory calls, uint256 problems) =
        buildSweepBatch(deployment, operator, feeTokens, skipZeroBalances, scope);
      if (calls.length == 0) console2.log("  nothing sweepable");
      _stageMany(calls);
      if (problems != 0) {
        console2.log(
          string.concat(
            "[SweepFees] WARN: ",
            vm.toString(problems),
            " contract(s) or fee token(s) skipped as misconfigured (see WARN lines above) - the batch sweeps only"
            " the rest; fix them and sweep again (make drift shows the contract drift)"
          )
        );
      }
    }
    // Reached with nothing staged too, so a stale batch from an earlier run is removed.
    _flush(_batchName(scope));
  }

  /// @dev A targeted run gets its own file, so it neither overwrites nor is mistaken for a
  ///      full sweep. A token filter does not change the name: it narrows a sweep in place.
  function _batchName(
    Scope memory scope
  ) private pure returns (string memory) {
    if (scope.onlyResolver) return "sweep-fees-resolver";
    if (scope.onlyVerifier) return string.concat("sweep-fees-verifier-", ConfigLib.tagToString(scope.verifierTag));
    return "sweep-fees";
  }

  /// @notice Builds the full sweep batch: one withdraw call per contract holding fees.
  ///         Misconfigured contracts and tokens are skipped; see the contract doc.
  function buildSweepBatch(
    Types.Deployment memory deployment,
    Types.OperatorConfig memory operator,
    address[] memory feeTokens,
    bool skipZeroBalances
  ) public view returns (Call[] memory calls) {
    Scope memory everything;
    (calls,) = buildSweepBatch(deployment, operator, feeTokens, skipZeroBalances, everything);
  }

  /// @notice Builds the sweep batch for `scope`: one withdraw call per verifier holding
  ///         fees, plus one for the resolver. Each contract is gated independently, so
  ///         one being skipped - not in use, nothing held, misconfigured - never blocks
  ///         the others.
  /// @return calls    The withdraw calls, verifiers in record order, then the resolver.
  /// @return problems How many contracts and fee tokens were skipped as misconfigured.
  function buildSweepBatch(
    Types.Deployment memory deployment,
    Types.OperatorConfig memory operator,
    address[] memory feeTokens,
    bool skipZeroBalances,
    Scope memory scope
  ) public view returns (Call[] memory calls, uint256 problems) {
    address[] memory tokens;
    (tokens, problems) = _tokensInScope(feeTokens, scope.tokens);
    if (scope.onlyVerifier) _requireRecorded(deployment, scope.verifierTag);

    Call[] memory buf = new Call[](deployment.verifiers.length + 1);
    uint256 n = 0;

    // ---- every recorded verifier, each against ITS roles entry ----
    for (uint256 i = 0; i < deployment.verifiers.length && !scope.onlyResolver; ++i) {
      Types.VerifierDeployment memory entry = deployment.verifiers[i];
      if (scope.onlyVerifier && entry.versionTag != scope.verifierTag) continue;
      string memory label = string.concat("verifier ", ConfigLib.tagToString(entry.versionTag));
      (bool hasRoles, address intended) = _intendedVerifierAggregator(operator, entry.versionTag);
      if (!hasRoles) {
        problems += _warnSkip(
          label,
          string.concat(
            "no verifiers entry for its versionTag in config/operator/chains/",
            operator.aliasName,
            ".json, so its feeAggregator cannot be checked"
          )
        );
        continue;
      }
      (bool staged, Call memory call, uint256 problem) =
        _contractSweep(label, entry.addr, false, intended, tokens, skipZeroBalances);
      problems += problem;
      if (staged) buf[n++] = call;
    }

    // ---- resolver ----
    if (scope.onlyVerifier) {
      // not in scope
    } else if (deployment.resolver == address(0)) {
      console2.log("  SKIP resolver: not recorded in config/deployments");
    } else {
      (bool staged, Call memory call, uint256 problem) = _contractSweep(
        "resolver", deployment.resolver, true, operator.resolver.roles.feeAggregator, tokens, skipZeroBalances
      );
      problems += problem;
      if (staged) buf[n++] = call;
    }

    calls = new Call[](n);
    for (uint256 i = 0; i < n; ++i) {
      calls[i] = buf[i];
    }
  }

  /// @dev One contract's withdraw call, if it is sweepable and holds anything.
  function _contractSweep(
    string memory label,
    address target,
    bool isResolver,
    address intended,
    address[] memory tokens,
    bool skipZeroBalances
  ) private view returns (bool staged, Call memory call, uint256 problems) {
    bool sweep;
    (sweep, problems) = _sweepable(label, target, isResolver, intended);
    if (!sweep) return (staged, call, problems);
    (address[] memory held, uint256 broken) = _heldTokens(label, target, tokens, skipZeroBalances);
    problems += broken;
    staged = held.length != 0;
    if (staged) {
      call = buildWithdrawCall(target, held);
    } else {
      console2.log(string.concat("  SKIP ", label, ": no fee-token balance"));
    }
  }

  /// @dev Whether `target` can be swept: it has code, its getter answers, and chain and
  ///      config agree on a non-zero aggregator. Logs why when it cannot; `problem` is 1
  ///      for a misconfiguration, 0 for a contract that is simply not in use.
  function _sweepable(
    string memory label,
    address target,
    bool isResolver,
    address intended
  ) private view returns (bool sweep, uint256 problem) {
    (address aggregator, string memory why) = _aggregatorOf(target, isResolver);
    if (bytes(why).length != 0) return (sweep, _warnSkip(label, why));
    if (aggregator != intended) return (sweep, _warnSkip(label, _aggregatorMismatch(aggregator, intended)));
    sweep = aggregator != address(0);
    if (!sweep) {
      console2.log(
        string.concat(
          "  SKIP ", label, ": not in use (no feeAggregator on-chain or in config/operator/chains/<alias>.json)"
        )
      );
    }
  }

  function _warnSkip(
    string memory label,
    string memory why
  ) private pure returns (uint256) {
    console2.log(string.concat("  WARN SKIP ", label, ": ", why));
    return 1;
  }

  /// @dev Chain and config/operator/chains/<alias>.json must agree on the aggregator.
  ///      Matching zeros mean not in use (a plain skip); any other disagreement is drift.
  function _aggregatorMismatch(
    address onchainAggregator,
    address intendedAggregator
  ) private pure returns (string memory) {
    if (intendedAggregator == address(0)) {
      return "feeAggregator is not declared in config/operator/chains/<alias>.json - declare it before sweeping";
    }
    return string.concat(
      "feeAggregator on-chain ",
      vm.toString(onchainAggregator),
      " does not match config/operator/chains/<alias>.json ",
      vm.toString(intendedAggregator)
    );
  }

  function _intendedVerifierAggregator(
    Types.OperatorConfig memory operator,
    bytes4 tag
  ) private pure returns (bool found, address aggregator) {
    for (uint256 i = 0; i < operator.verifiers.length; ++i) {
      found = operator.verifiers[i].versionTag == tag;
      if (found) return (found, operator.verifiers[i].roles.feeAggregator);
    }
  }

  function _requireRecorded(
    Types.Deployment memory deployment,
    bytes4 tag
  ) private pure {
    for (uint256 i = 0; i < deployment.verifiers.length; ++i) {
      if (deployment.verifiers[i].versionTag == tag) return;
    }
    revert(string.concat("SweepFees: SWEEP_TARGET ", ConfigLib.tagToString(tag), " is not a recorded verifier"));
  }

  /// @notice The withdraw calldata for one contract's sweep.
  /// @dev CommitteeVerifier and VersionedVerifierResolver declare the identical
  ///      withdrawFeeTokens(address[]), so one encoding serves both targets.
  function buildWithdrawCall(
    address target,
    address[] memory feeTokens
  ) public pure returns (Call memory call) {
    return Call({to: target, value: 0, data: abi.encodeCall(CommitteeVerifier.withdrawFeeTokens, (feeTokens))});
  }

  /// @notice Reads the on-chain fee aggregator of both contracts; reverts on a deployed
  ///         contract whose getter reverts (the wrong contract at that address).
  function readAggregators(
    address verifier,
    address resolver
  ) public view returns (address verifierAggregator, address resolverAggregator) {
    string memory why;
    if (verifier.code.length != 0) {
      (verifierAggregator, why) = _aggregatorOf(verifier, false);
      require(bytes(why).length == 0, string.concat("SweepFees: verifier ", why));
    }
    if (resolver.code.length != 0) {
      (resolverAggregator, why) = _aggregatorOf(resolver, true);
      require(bytes(why).length == 0, string.concat("SweepFees: resolver ", why));
    }
  }

  /// @dev `why` is empty when the aggregator was read, else why it could not be.
  ///      Read with a plain staticcall and checked by hand, not with try/catch: a call to
  ///      a codeless address, or to a contract whose fallback returns nothing or too little,
  ///      "succeeds", and decoding its result then reverts in this frame, where try/catch
  ///      cannot catch it. A deployed contract that does not answer is the wrong contract,
  ///      not an unset aggregator, so it is reported rather than read as zero.
  function _aggregatorOf(
    address target,
    bool isResolver
  ) private view returns (address aggregator, string memory why) {
    if (target.code.length == 0) {
      return (aggregator, string.concat("no code at ", vm.toString(target), " - stale or wrong-chain record"));
    }
    bool ok;
    if (isResolver) {
      // getFeeAggregator() returns one address: one word.
      (ok, aggregator) = _readAddress(target, abi.encodeCall(VersionedVerifierResolver.getFeeAggregator, ()), 32);
      if (!ok) why = "getFeeAggregator() did not answer - not a VersionedVerifierResolver at this address?";
      return (aggregator, why);
    }
    // getDynamicConfig() returns (feeAggregator, allowlistAdmin): two words, aggregator first.
    (ok, aggregator) = _readAddress(target, abi.encodeCall(CommitteeVerifier.getDynamicConfig, ()), 64);
    if (!ok) why = "getDynamicConfig() did not answer - not a CommitteeVerifier at this address?";
  }

  /// @dev Staticcalls `target` with `data`. `ok` only when the call succeeded, returned
  ///      exactly `size` bytes, and its first word is a clean address, which is returned.
  function _readAddress(
    address target,
    bytes memory data,
    uint256 size
  ) private view returns (bool ok, address value) {
    (bool success, bytes memory ret) = target.staticcall(data);
    if (!success || ret.length != size) return (ok, value);
    // takes the first word on purpose: `ret` was checked to hold exactly `size` >= 32 bytes
    // forge-lint: disable-next-line(unsafe-typecast)
    uint256 word = uint256(bytes32(ret));
    ok = word >> 160 == 0;
    // casting to 'uint160' is safe because the upper 96 bits were checked to be zero
    // forge-lint: disable-next-line(unsafe-typecast)
    if (ok) value = address(uint160(word));
  }

  /// @notice The configured fee tokens `target` can be swept of: those it holds, or all
  ///         of them when skipZeroBalances is false. A broken entry - zero, codeless, or
  ///         not an ERC20 - is skipped with a WARN, not read as an empty balance.
  function sweepableTokens(
    address target,
    address[] memory feeTokens,
    bool skipZeroBalances
  ) public view returns (address[] memory kept) {
    (address[] memory valid,) = _validTokens(feeTokens);
    (kept,) = _heldTokens("contract", target, valid, skipZeroBalances);
  }

  /// @dev The configured fee tokens the run covers: every valid one, or the SWEEP_TOKENS
  ///      subset, each of which must be configured (a typo must not read as "nothing held").
  function _tokensInScope(
    address[] memory feeTokens,
    address[] memory only
  ) private view returns (address[] memory tokens, uint256 problems) {
    if (only.length == 0) return _validTokens(feeTokens);
    for (uint256 i = 0; i < only.length; ++i) {
      bool configured = false;
      for (uint256 j = 0; j < feeTokens.length && !configured; ++j) {
        configured = feeTokens[j] == only[i];
      }
      require(
        configured,
        string.concat("SweepFees: SWEEP_TOKENS entry ", vm.toString(only[i]), " is not in config/chains feeTokens")
      );
    }
    return _validTokens(only);
  }

  /// @dev Drops, with a WARN, entries that are zero or have no code.
  function _validTokens(
    address[] memory feeTokens
  ) private view returns (address[] memory valid, uint256 problems) {
    address[] memory buf = new address[](feeTokens.length);
    uint256 n = 0;
    for (uint256 i = 0; i < feeTokens.length; ++i) {
      address token = feeTokens[i];
      if (token == address(0)) {
        problems += _warnSkip(
          string.concat("feeTokens[", vm.toString(i), "]"),
          "the zero address in config/chains - fix or remove the entry"
        );
      } else if (token.code.length == 0) {
        problems += _warnSkip(
          string.concat("fee token ", vm.toString(token)),
          "no code - wrong address in config/chains, or wrong --rpc-url?"
        );
      } else {
        buf[n++] = token;
      }
    }
    valid = _truncate(buf, n);
  }

  /// @dev The tokens `target` holds (or all, when !skipZeroBalances). A token whose
  ///      balanceOf reverts or does not return exactly one word is not an ERC20: skipped
  ///      with a WARN. Read with a plain staticcall for the reason given at `_aggregatorOf`.
  function _heldTokens(
    string memory label,
    address target,
    address[] memory tokens,
    bool skipZeroBalances
  ) private view returns (address[] memory held, uint256 problems) {
    address[] memory buf = new address[](tokens.length);
    uint256 n = 0;
    for (uint256 i = 0; i < tokens.length; ++i) {
      (bool ok, bytes memory ret) = tokens[i].staticcall(abi.encodeCall(IERC20.balanceOf, (target)));
      if (!ok || ret.length != 32) {
        problems += _warnSkip(
          string.concat("fee token ", vm.toString(tokens[i]), " for ", label),
          "balanceOf did not return one word - not an ERC20?"
        );
        continue;
      }
      // `ret` was checked to be exactly one word: the balance
      // forge-lint: disable-next-line(unsafe-typecast)
      if (!skipZeroBalances || uint256(bytes32(ret)) > 0) buf[n++] = tokens[i];
    }
    held = _truncate(buf, n);
  }

  function _truncate(
    address[] memory buf,
    uint256 n
  ) private pure returns (address[] memory out) {
    out = new address[](n);
    for (uint256 i = 0; i < n; ++i) {
      out[i] = buf[i];
    }
  }
}
