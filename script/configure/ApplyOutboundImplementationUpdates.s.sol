// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {BaseScript} from "../../src/lib/BaseScript.sol";
import {ConfigLib} from "../../src/lib/ConfigLib.sol";
import {ResolverMapLib} from "../../src/lib/ResolverMapLib.sol";
import {Types} from "../../src/lib/Types.sol";
import {CommitteeVerifier} from "@chainlink/contracts-ccip/contracts/ccvs/CommitteeVerifier.sol";
import {VersionedVerifierResolver} from "@chainlink/contracts-ccip/contracts/ccvs/VersionedVerifierResolver.sol";
import {BaseVerifier} from "@chainlink/contracts-ccip/contracts/ccvs/components/BaseVerifier.sol";
import {console2} from "forge-std/console2.sol";

/// @title ApplyOutboundImplementationUpdates
/// @notice Points each destination chain
///         selector at the verifier serving that lane's `versionTag` — the outbound map
///         is COMPILED FROM LANES, so a lane's tag is its outbound entry. Batched per
///         chain: ONE call covers every outbound lane originating on this chain, and
///         destinations already matching on-chain are left out of it — so --rpc-url is
///         required in BOTH output modes.
///
/// @dev Removals: a destination the resolver maps that no lane from this chain declares is
///      typically a retired lane's. Clearing it is OPT-IN: with
///      REMOVE_UNDECLARED_OUTBOUND_IMPLEMENTATIONS=true the run stages
///      `{destChainSelector, address(0)}` in the same call; without it the run only WARNs.
///
/// Usage:
///   OUTPUT_MODE=SAFE forge script script/configure/ApplyOutboundImplementationUpdates.s.sol \
///     --sig "run(string)" sepolia --rpc-url $SEPOLIA_RPC_URL
///   (EOA path: OUTPUT_MODE=EOA + --broadcast --aws)
contract ApplyOutboundImplementationUpdates is BaseScript {
  /// @notice Stages the removal of undeclared destinations. `run()` sets it from
  ///         REMOVE_UNDECLARED_OUTBOUND_IMPLEMENTATIONS; callers and tests set it directly.
  bool public removeUndeclared;

  /// @notice Sets the removal opt-in directly, for tests and callers that never reach `run()`.
  function setRemoveUndeclared(
    bool enabled
  ) external {
    removeUndeclared = enabled;
  }

  /// @notice Single source of truth for the applyOutboundImplementationUpdates calldata.
  function callFor(
    address resolver,
    VersionedVerifierResolver.OutboundImplementationArgs[] memory args
  ) public pure returns (Call memory call) {
    call = Call({
      to: resolver, value: 0, data: abi.encodeCall(VersionedVerifierResolver.applyOutboundImplementationUpdates, (args))
    });
  }

  function run(
    string calldata chainAlias
  ) external {
    _initOutput(chainAlias);
    removeUndeclared = vm.envOr("REMOVE_UNDECLARED_OUTBOUND_IMPLEMENTATIONS", false);
    _run(chainAlias, ConfigLib.readDeployment(chainAlias), ConfigLib.readLanes());
  }

  /// @dev run() past output selection, with its config reads as parameters so a test can
  ///      drive it without the env or `config/`. Every path ends in the one `_flush`.
  function _run(
    string memory chainAlias,
    Types.Deployment memory deployment,
    Types.LaneConfig[] memory lanes
  ) internal {
    // The diff below reads the resolver, so an unreachable one must fail here with a
    // legible reason rather than as a bare revert inside the first getter call.
    _assertReachable(deployment.resolver, "resolver");

    console2.log("[ApplyOutboundImplementationUpdates] chain:", chainAlias);
    console2.log("  target resolver:", deployment.resolver);

    // Collect every outbound lane whose SOURCE is this chain; map its dest selector to
    // the local verifier serving the lane's versionTag. Destinations already mapped to
    // it are left out, so re-running after adding a lane stages only the lane that changed.
    (VersionedVerifierResolver.OutboundImplementationArgs[] memory args, uint256 matched) =
      argsFor(lanes, chainAlias, deployment);
    VersionedVerifierResolver.OutboundImplementationArgs[] memory removals = removalsFor(lanes, chainAlias, deployment);

    if (args.length == 0 && removals.length == 0 && matched == 0) {
      console2.log("  nothing to do: no outbound lanes for", chainAlias);
    } else if (args.length == 0 && removals.length == 0) {
      console2.log("  nothing to do: every outbound destination is already current:", matched);
    } else {
      console2.log("  staging destinations:", args.length, "of", matched);
      console2.log("  staging removals:", removals.length);
      _stage(callFor(deployment.resolver, _withRemovals(args, removals)));
    }

    // Reached with nothing staged too, so a stale batch from an earlier run is removed.
    _flush("apply-outbound-implementations");
  }

  /// @notice True when the config already matches on-chain: the resolver routes this
  ///         destination to `verifier`, so staging it again would write the same value.
  function isCurrent(
    address resolver,
    uint64 destChainSelector,
    address verifier
  ) public view returns (bool) {
    // The second parameter is unused extraArgs on the interface.
    return VersionedVerifierResolver(resolver).getOutboundImplementation(destChainSelector, "") == verifier;
  }

  /// @notice Reverts when the lane file records a pause (router 0x0) but `verifier`, the
  ///         one this run would route the destination to, still has a live router for it:
  ///         the cutover would reopen the lane. Typical mid-rotation, when the new verifier
  ///         has another owner and `make pause-lane` paused only the routed one.
  function requireNotReopening(
    Types.LaneConfig memory lane,
    address verifier
  ) public view {
    // No code: sends routed there revert anyway, so they cannot reopen the lane.
    if (lane.remote.router != address(0) || verifier.code.length == 0) return;
    (
      BaseVerifier.RemoteChainConfigArgs memory remote,
      // the allowlist is not this check's business
      // forge-lint: disable-next-line(unused-return)
    ) = CommitteeVerifier(verifier).getRemoteChainConfig(lane.dest.chainSelector);
    require(
      address(remote.router) == address(0),
      string.concat(
        "ApplyOutboundImplementationUpdates: lane ",
        lane.name,
        " is paused (router 0x0 in its lane file), but verifier ",
        vm.toString(verifier),
        " still has a live router for its destination - routing to it would reopen the lane; run make pause-lane LANE=",
        lane.name,
        " PAUSE_TARGET=declared first, as that verifier's owner"
      )
    );
  }

  /// @notice The args a run would stage: one entry per lane whose SOURCE is `chainAlias`,
  ///         minus the destinations the resolver already routes to that lane's verifier.
  /// @dev No versionTag filter, unlike the verifier-scoped scripts: the resolver maps a
  ///      destination to whichever verifier serves that lane's tag, so one call spans tags.
  /// @return args The entries to send, in lane order. Its length IS the staged count.
  /// @return matched Lanes with this chain as source, current or not. The two counts
  ///         differ once some are applied, and only `matched == 0` is a config error.
  function argsFor(
    Types.LaneConfig[] memory lanes,
    string memory chainAlias,
    Types.Deployment memory deployment
  ) public view returns (VersionedVerifierResolver.OutboundImplementationArgs[] memory args, uint256 matched) {
    ResolverMapLib.OutboundEntry[] memory entries = ResolverMapLib.outbound(deployment, lanes, chainAlias);
    // Sized to the upper bound, trimmed to the staged count below.
    args = new VersionedVerifierResolver.OutboundImplementationArgs[](entries.length);
    uint256 staged = 0;

    for (uint256 i = 0; i < entries.length; ++i) {
      ResolverMapLib.OutboundEntry memory entry = entries[i];
      if (!entry.declared) continue;
      ++matched;
      require(entry.destChainSelector != 0, "ApplyOutboundImplementationUpdates: destChainSelector cannot be zero");

      address verifier = ConfigLib.liveVerifierByTag(deployment, entry.versionTag);
      if (entry.actual == verifier) {
        console2.log("  lane UNCHANGED:", entry.lane);
        continue;
      }

      requireNotReopening(_laneTo(lanes, chainAlias, entry.destChainSelector), verifier);
      console2.log("  lane STAGED:", entry.lane);
      console2.log("    versionTag / verifier:", ConfigLib.tagToString(entry.versionTag), verifier);
      args[staged++] = VersionedVerifierResolver.OutboundImplementationArgs({
        destChainSelector: entry.destChainSelector, verifier: verifier
      });
    }

    // Drop the unused tail: a memory array's first word is its length, and `staged` only
    // ever shrinks it. The zero-filled tail would map destination selector 0.
    // solhint-disable-next-line no-inline-assembly
    assembly {
      mstore(args, staged)
    }
  }

  /// @notice The removals a run would stage: every destination the resolver maps that no
  ///         lane whose SOURCE is `chainAlias` declares when `removeUndeclared` is set,
  ///         otherwise none, with a WARN per destination. Each removal is a
  ///         `{destChainSelector, address(0)}` entry.
  function removalsFor(
    Types.LaneConfig[] memory lanes,
    string memory chainAlias,
    Types.Deployment memory deployment
  ) public view returns (VersionedVerifierResolver.OutboundImplementationArgs[] memory removals) {
    ResolverMapLib.OutboundEntry[] memory entries = ResolverMapLib.outbound(deployment, lanes, chainAlias);
    removals = new VersionedVerifierResolver.OutboundImplementationArgs[](entries.length);
    uint256 staged = 0;
    uint256 left = 0;

    for (uint256 i = 0; i < entries.length; ++i) {
      if (entries[i].declared) continue;
      if (removeUndeclared) {
        console2.log("  destination REMOVAL STAGED (no lane declares it):", entries[i].destChainSelector);
        removals[staged++] = VersionedVerifierResolver.OutboundImplementationArgs({
          destChainSelector: entries[i].destChainSelector, verifier: address(0)
        });
      } else {
        console2.log(
          "  WARN undeclared outbound destination left MAPPED: no lane declares dest selector",
          entries[i].destChainSelector
        );
        ++left;
      }
      console2.log("    verifier:", entries[i].actual);
    }
    if (left > 0) {
      console2.log(
        string.concat(
          "  WARN sends to it still resolve. To clear it: REMOVE_UNDECLARED_OUTBOUND_IMPLEMENTATIONS=true make apply-outbound CHAIN=",
          chainAlias
        )
      );
    }

    // Trim to the staged count; same idiom as `argsFor`.
    // solhint-disable-next-line no-inline-assembly
    assembly {
      mstore(removals, staged)
    }
  }

  /// @dev The lane from `chainAlias` to `destChainSelector`. The lane loader allows one per direction.
  function _laneTo(
    Types.LaneConfig[] memory lanes,
    string memory chainAlias,
    uint64 destChainSelector
  ) private pure returns (Types.LaneConfig memory) {
    for (uint256 i = 0; i < lanes.length; ++i) {
      if (lanes[i].dest.chainSelector != destChainSelector) continue;
      if (_stringsEqual(lanes[i].source.aliasName, chainAlias)) return lanes[i];
    }
    revert("ApplyOutboundImplementationUpdates: no lane for the destination");
  }

  /// @dev `args` followed by `removals`.
  function _withRemovals(
    VersionedVerifierResolver.OutboundImplementationArgs[] memory args,
    VersionedVerifierResolver.OutboundImplementationArgs[] memory removals
  ) private pure returns (VersionedVerifierResolver.OutboundImplementationArgs[] memory all) {
    all = new VersionedVerifierResolver.OutboundImplementationArgs[](args.length + removals.length);
    for (uint256 i = 0; i < args.length; ++i) {
      all[i] = args[i];
    }
    for (uint256 i = 0; i < removals.length; ++i) {
      all[args.length + i] = removals[i];
    }
  }
}
