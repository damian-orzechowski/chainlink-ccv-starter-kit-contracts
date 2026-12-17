// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {BatchPrecondition} from "../safe/BatchPrecondition.sol";
import {ConfigLib} from "./ConfigLib.sol";
import {CommitteeVerifier} from "@chainlink/contracts-ccip/contracts/ccvs/CommitteeVerifier.sol";
import {BaseVerifier} from "@chainlink/contracts-ccip/contracts/ccvs/components/BaseVerifier.sol";
import {Ownable2Step} from "@chainlink/contracts/src/v0.8/shared/access/Ownable2Step.sol";
import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";

/// @title BaseScript
/// @notice Shared base for every config / role-transfer script. Centralises the
///         dual-output concern so no script duplicates it:
///
///           * EOA: each staged call is broadcast immediately.
///           * SAFE: staged calls are buffered and flushed to a Safe
///             Transaction Builder JSON batch under `out/safe/`, key-free
///             (addresses + calldata only), ready for signers to import.
///
///         Select the mode with the `OUTPUT_MODE` env var: exactly `EOA` or `SAFE`,
///         no default — EOA means live broadcasts, so it must be an explicit opt-in.
///
/// @dev Deploy scripts (BootstrapFactory / DeployResolver / DeployVerifier) do
///      NOT use `_stage`: the factory bootstrap is intrinsically EOA-only
///      (fresh deployer at nonce 0) and the initial deploys broadcast directly.
///      The dual-output path is for CONFIGURATION and ROLE-TRANSFER scripts.
///
/// @dev Stale batches. A batch file is bound to its chain and Safe only, so an exported
///      copy stays executable after the state it was built from has changed. A remote
///      chain config is rewritten whole, so a stale copy could restore a router a pause
///      zeroed, or turn an allowlist back off. Every SAFE batch that stages
///      applyRemoteChainConfigUpdates or applyAllowlistUpdates therefore starts with a
///      BatchPrecondition check per (verifier, destination) it touches, pinning that
///      destination's current getRemoteChainConfig. The Safe runs the batch atomically
///      (MultiSend), so once that state changes the whole batch reverts.
abstract contract BaseScript is Script {
  enum OutputMode {
    EOA,
    SAFE
  }

  struct Call {
    address to;
    uint256 value;
    bytes data;
  }

  OutputMode internal outputMode;
  /// @dev Chain alias this run targets; becomes the out/safe/ subdirectory.
  string internal outputChainAlias;
  /// @dev The Safe expected to execute the batch; embedded in the batch JSON so the
  ///      Transaction Builder flags an import into a different Safe.
  address internal outputSafeAddress;
  /// @dev The chain's BatchPrecondition, from the deployment record; see the contract doc.
  address internal batchPrecondition;
  Call[] private _staged;

  /// @notice Call once at the top of `run()`. Verifies the chain config against the
  ///         connected network (ConfigLib.assertChain), then reads OUTPUT_MODE and
  ///         reverts on a missing, empty, or unknown value, no default. SAFE mode also
  ///         requires SAFE_ADDRESS (the executing Safe); EOA mode ignores it with a log.
  /// @param chainAlias The chain this run targets. A Safe batch executes on ONE chain, so
  ///        this scopes the output directory; without it two chains overwrite each other.
  function _initOutput(
    string memory chainAlias
  ) internal {
    ConfigLib.assertChain(chainAlias);
    OutputMode mode = _parseOutputMode(vm.envOr("OUTPUT_MODE", string("")));
    // Read as a string first: a malformed value must not abort an EOA run that ignores it.
    string memory safeRaw = vm.envOr("SAFE_ADDRESS", string(""));
    address safeAddress = address(0);
    if (mode == OutputMode.SAFE) {
      require(bytes(safeRaw).length != 0, "BaseScript: SAFE output needs SAFE_ADDRESS (the executing Safe)");
      safeAddress = vm.parseAddress(safeRaw);
      require(safeAddress != address(0), "BaseScript: SAFE_ADDRESS must not be the zero address");
    } else if (bytes(safeRaw).length != 0) {
      console2.log("[BaseScript] EOA mode: SAFE_ADDRESS is set but ignored");
    }
    _initOutput(mode, chainAlias, safeAddress);
    if (mode == OutputMode.SAFE) _useBatchPrecondition(ConfigLib.readDeploymentOrEmpty(chainAlias).batchPrecondition);
  }

  /// @notice Sets the BatchPrecondition SAFE batches are guarded with. `_initOutput(chainAlias)`
  ///         reads it from the deployment record; explicit-mode callers (tests) set it here.
  function _useBatchPrecondition(
    address precondition
  ) internal {
    batchPrecondition = precondition;
  }

  /// @dev Case-sensitive exact match on purpose: this decides whether calls go on-chain
  ///      immediately, so anything else fails closed instead of guessing.
  function _parseOutputMode(
    string memory modeName
  ) internal pure returns (OutputMode) {
    if (_stringsEqual(modeName, "EOA")) return OutputMode.EOA;
    if (_stringsEqual(modeName, "SAFE")) return OutputMode.SAFE;
    revert(string.concat("BaseScript: OUTPUT_MODE must be exactly EOA or SAFE, got \"", modeName, "\""));
  }

  /// @notice Explicit-mode variant that bypasses env vars. Prefer this in tests
  ///         (env-driven selection mutates process-global state and is order- and
  ///         parallelism-sensitive) and in callers that already know the mode.
  ///         EOA mode has no executing Safe; pass address(0).
  function _initOutput(
    OutputMode mode,
    string memory chainAlias,
    address safeAddress
  ) internal {
    outputMode = mode;
    outputChainAlias = chainAlias;
    outputSafeAddress = safeAddress;
    delete _staged;
    console2.log("[BaseScript] output mode:", outputMode == OutputMode.SAFE ? "SAFE" : "EOA");
  }

  /// @notice Stage a privileged call (value 0). EOA => broadcast now; SAFE => buffer.
  function _stage(
    address to,
    bytes memory data
  ) internal {
    _stage(to, 0, data);
  }

  function _stage(
    address to,
    uint256 value,
    bytes memory data
  ) internal {
    if (outputMode == OutputMode.EOA) {
      vm.broadcast();
      // a generic executor: the destination is caller-supplied by design
      // forge-lint: disable-next-line(arbitrary-send-eth)
      (bool ok, bytes memory returnData) = to.call{value: value}(data);
      if (!ok) _bubbleRevert(returnData);
    } else {
      _staged.push(Call({to: to, value: value, data: data}));
    }
  }

  /// @notice Stage a pre-built Call (as returned by the per-operation `callsFor`
  ///         builders on the individual scripts).
  function _stage(
    Call memory call
  ) internal {
    _stage(call.to, call.value, call.data);
  }

  /// @notice Stage a batch of pre-built Calls, preserving order.
  function _stageMany(
    Call[] memory calls
  ) internal {
    for (uint256 i = 0; i < calls.length; ++i) {
      _stage(calls[i]);
    }
  }

  /// @notice In SAFE mode, write the buffered calls to a Safe Transaction Builder
  ///         batch. One file per batch: the Builder imports one at a time.
  ///         No-op in EOA mode, and no file at all when nothing was staged.
  function _flush(
    string memory name
  ) internal {
    if (outputMode != OutputMode.SAFE) return;
    // Directory name comes from the supplied chain alias, not block.chainid.
    require(bytes(outputChainAlias).length != 0, "BaseScript: SAFE output needs a chain alias");
    string memory dir = string.concat("out/safe/", outputChainAlias);
    string memory file = string.concat(dir, "/", _fileSafe(name), ".json");
    // An empty batch is not signable, and writing one leaves an artifact that reads as
    // output. Any batch already at this path is from an earlier run and no longer
    // reflects config, so remove it rather than leave it to be imported as if fresh.
    if (_staged.length == 0) {
      console2.log("[BaseScript] nothing staged; no Safe batch written:", file);
      if (vm.exists(file)) {
        vm.removeFile(file);
        console2.log("[BaseScript]   removed a stale batch from an earlier run");
      }
      return;
    }
    // Backstop for explicit-mode callers: every batch written must name its executing
    // Safe for the Transaction Builder's import check.
    require(outputSafeAddress != address(0), "BaseScript: SAFE output needs SAFE_ADDRESS (the executing Safe)");

    // Snapshot, then clear _staged before the file-system calls (checks-effects order).
    Call[] memory calls = _withPreconditions();
    string memory json = _buildSafeJson(name, calls);
    uint256 stagedTotal = calls.length;
    delete _staged;

    vm.createDir(dir, true); // idempotent; survives a fresh clone
    vm.writeFile(file, json);
    console2.log("[BaseScript] Safe batch written:", file);
    console2.log("[BaseScript]   transactions:", stagedTotal);
  }

  /// @dev Batch names can embed a target like "verifier:0x00010001", and ':' is not a
  ///      portable filename character — it becomes '-'.
  function _fileSafe(
    string memory name
  ) private pure returns (string memory) {
    bytes memory raw = bytes(name);
    for (uint256 i = 0; i < raw.length; ++i) {
      if (raw[i] == bytes1(0x3A)) raw[i] = bytes1(0x2D); // ':' -> '-'
    }
    return string(raw);
  }

  function stagedCount() internal view returns (uint256) {
    return _staged.length;
  }

  // ---------------------------------------------------------------------------
  //  Stale-batch guard (see the contract doc)
  // ---------------------------------------------------------------------------

  /// @notice The calls a SAFE batch is written with: one BatchPrecondition check per
  ///         distinct (verifier, destination) whose remote chain config a staged call
  ///         rewrites, pinning that config as read now, then the staged calls in order.
  /// @dev When such a call is staged and no BatchPrecondition is deployed, reverts unless
  ///      `_batchPreconditionRequired()` is false, in which case the batch is written as
  ///      staged with a warning.
  function _withPreconditions() internal view returns (Call[] memory calls) {
    uint256 total = 0;
    for (uint256 i = 0; i < _staged.length; ++i) {
      total += _rewrittenDestinations(_staged[i].data).length;
    }
    address[] memory targets = new address[](total);
    uint64[] memory dests = new uint64[](total);
    uint256 unique = 0;
    for (uint256 i = 0; i < _staged.length; ++i) {
      uint64[] memory touched = _rewrittenDestinations(_staged[i].data);
      for (uint256 j = 0; j < touched.length; ++j) {
        bool seen = false;
        for (uint256 k = 0; k < unique && !seen; ++k) {
          seen = targets[k] == _staged[i].to && dests[k] == touched[j];
        }
        if (seen) continue;
        targets[unique] = _staged[i].to;
        dests[unique++] = touched[j];
      }
    }

    if (unique != 0 && (batchPrecondition == address(0) || batchPrecondition.code.length == 0)) {
      require(
        !_batchPreconditionRequired(),
        "BaseScript: this batch rewrites a verifier's remote chain config, and no BatchPrecondition is deployed"
        " to stop a stale copy of it from undoing a later pause - run make deploy-batch-precondition first"
      );
      console2.log(
        "[BaseScript] WARN: no BatchPrecondition deployed - this batch is NOT guarded against going stale;"
        " execute it promptly and delete any copies once it has run (make deploy-batch-precondition)"
      );
      unique = 0;
    }
    calls = new Call[](unique + _staged.length);
    for (uint256 i = 0; i < unique; ++i) {
      bytes memory readCall = abi.encodeCall(BaseVerifier.getRemoteChainConfig, (dests[i]));
      (bool ok, bytes memory current) = targets[i].staticcall(readCall);
      require(ok, string.concat("BaseScript: could not read the remote chain config of ", vm.toString(targets[i])));
      calls[i] = Call({
        to: batchPrecondition,
        value: 0,
        data: abi.encodeCall(BatchPrecondition.requireUnchanged, (targets[i], readCall, keccak256(current)))
      });
      console2.log(
        string.concat(
          "[BaseScript]   precondition: remote chain config of ",
          vm.toString(targets[i]),
          " for dest ",
          vm.toString(dests[i]),
          " must be unchanged when the batch executes"
        )
      );
    }
    for (uint256 i = 0; i < _staged.length; ++i) {
      calls[unique + i] = _staged[i];
    }
  }

  /// @dev Whether a batch that needs a precondition may be written without one. Override
  ///      only for batches that must never be blocked, such as an emergency pause.
  function _batchPreconditionRequired() internal view virtual returns (bool) {
    return true;
  }

  /// @dev The destinations whose remote chain config `data` rewrites: those of an
  ///      applyRemoteChainConfigUpdates or applyAllowlistUpdates call, else none.
  function _rewrittenDestinations(
    bytes memory data
  ) private pure returns (uint64[] memory dests) {
    if (data.length < 4) return dests;
    // takes the first 4 bytes on purpose: the function selector
    // forge-lint: disable-next-line(unsafe-typecast)
    bytes4 selector = bytes4(data);
    if (selector == CommitteeVerifier.applyRemoteChainConfigUpdates.selector) {
      BaseVerifier.RemoteChainConfigArgs[] memory args =
        abi.decode(_argsOf(data), (BaseVerifier.RemoteChainConfigArgs[]));
      dests = new uint64[](args.length);
      for (uint256 i = 0; i < args.length; ++i) {
        dests[i] = args[i].remoteChainSelector;
      }
    } else if (selector == CommitteeVerifier.applyAllowlistUpdates.selector) {
      BaseVerifier.AllowlistConfigArgs[] memory args = abi.decode(_argsOf(data), (BaseVerifier.AllowlistConfigArgs[]));
      dests = new uint64[](args.length);
      for (uint256 i = 0; i < args.length; ++i) {
        dests[i] = args[i].destChainSelector;
      }
    }
  }

  /// @dev `data` without its 4-byte selector.
  function _argsOf(
    bytes memory data
  ) private pure returns (bytes memory args) {
    args = new bytes(data.length - 4);
    for (uint256 i = 0; i < args.length; ++i) {
      args[i] = data[i + 4];
    }
  }

  // ---------------------------------------------------------------------------
  //  SAFE-mode executor preflight
  //
  //  The staged calls are role-gated on-chain, so a batch from any other Safe is
  //  dead on arrival: fail at build time, before signatures are collected. EOA runs
  //  need none of this — forge's pre-broadcast simulation already reverts there.
  // ---------------------------------------------------------------------------

  /// @notice Reverts unless expectedExecutor is the target's current owner.
  function requireExecutorIsCurrentOwner(
    address target,
    address expectedExecutor
  ) public view {
    _requireExecutorHoldsRole(target, expectedExecutor, Ownable2Step(target).owner(), "current owner");
  }

  /// @dev Role-agnostic core: the caller reads the holder, so roles BaseScript has no
  ///      business importing (e.g. CommitteeVerifier's admin) reuse the same assertion.
  function _requireExecutorHoldsRole(
    address target,
    address expectedExecutor,
    address currentHolder,
    string memory rolePhrase
  ) internal pure {
    require(
      expectedExecutor == currentHolder,
      string.concat(
        "BaseScript: SAFE_ADDRESS ",
        vm.toString(expectedExecutor),
        " is not the ",
        rolePhrase,
        " of ",
        vm.toString(target),
        "; the ",
        rolePhrase,
        " is ",
        vm.toString(currentHolder)
      )
    );
  }

  /// @dev Preflights read chain state; against a codeless address the getter would fail
  ///      undecodably instead of pointing at the real problem. Zero is refused too, with
  ///      a config-shaped message: a caller that tolerates unrecorded targets guards first.
  function _assertReachable(
    address target,
    string memory label
  ) internal view {
    require(target != address(0), string.concat("BaseScript: ", label, " is unset - not recorded in config?"));
    require(
      target.code.length != 0,
      string.concat("BaseScript: no code at ", label, " ", vm.toString(target), " - wrong --rpc-url, or none passed?")
    );
  }

  // ---------------------------------------------------------------------------
  //  Safe Transaction Builder JSON (v1.0 schema)
  // ---------------------------------------------------------------------------
  function _buildSafeJson(
    string memory name,
    Call[] memory calls
  ) private view returns (string memory) {
    string memory txs = "";
    for (uint256 i = 0; i < calls.length; ++i) {
      Call memory stagedCall = calls[i];
      string memory one = string.concat(
        '{"to":"',
        vm.toString(stagedCall.to),
        '","value":"',
        vm.toString(stagedCall.value),
        '","data":"',
        vm.toString(stagedCall.data),
        '","contractMethod":null,"contractInputsValues":null}'
      );
      txs = i == 0 ? one : string.concat(txs, ",", one);
    }

    string memory meta = string.concat(
      '"meta":{"name":"', name, '","description":"CCV Starter Kit generated batch","txBuilderVersion":"1.16.5"'
    );
    // The Transaction Builder compares this against the Safe importing the batch and
    // flags a mismatch, so a batch built for the wrong Safe is caught before signing.
    meta = string.concat(meta, ',"createdFromSafeAddress":"', vm.toString(outputSafeAddress), '"}');
    return string.concat(
      '{"version":"1.0","chainId":"', vm.toString(_outputChainId()), '",', meta, ',"transactions":[', txs, "]}"
    );
  }

  /// @dev Safe validates chainId on import. The id comes from the chain config — the
  ///      declared intent, already verified against the connection by assertChain —
  ///      falling back to `block.chainid` only for a scope with no chain file (e.g. tests).
  function _outputChainId() private view returns (uint256 chainId) {
    chainId = ConfigLib.readChainOrEmpty(outputChainAlias).chainId;
    if (chainId == 0) chainId = block.chainid;
  }

  // ---------------------------------------------------------------------------
  //  helpers
  // ---------------------------------------------------------------------------
  function _stringsEqual(
    string memory left,
    string memory right
  ) internal pure returns (bool) {
    return keccak256(bytes(left)) == keccak256(bytes(right));
  }

  function _bubbleRevert(
    bytes memory returnData
  ) private pure {
    if (returnData.length > 0) {
      // solhint-disable-next-line no-inline-assembly
      assembly {
        revert(add(returnData, 0x20), mload(returnData))
      }
    }
    revert("BaseScript: staged call reverted");
  }
}
