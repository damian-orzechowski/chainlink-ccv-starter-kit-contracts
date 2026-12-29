// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {BaseScript} from "../../src/lib/BaseScript.sol";
import {ConfigLib} from "../../src/lib/ConfigLib.sol";
import {ResolverMapLib} from "../../src/lib/ResolverMapLib.sol";
import {Types} from "../../src/lib/Types.sol";
import {VersionedVerifierResolver} from "@chainlink/contracts-ccip/contracts/ccvs/VersionedVerifierResolver.sol";
import {console2} from "forge-std/console2.sol";

/// @title ApplyInboundImplementationUpdates
/// @notice Maps each verifier `versionTag` to the LOCAL verifier deployed for it, on the
///         resolver's inbound map. The tag set is the `verifiers[]` entries of the chain's
///         operator file; each tag's verifier comes from the deployment record.
///         Batched per chain, and tags already matching on-chain are left out — so
///         --rpc-url is required in BOTH output modes.
///
/// @dev Refuses to re-point a tag the resolver already maps to a DIFFERENT verifier: the
///      resolver keeps one inbound address per tag and overwrites it, so messages still
///      pending under the old verifier would resolve to the new one and fail verification
///      unless it accepts their signatures. A rotation takes a new tag and leaves the old
///      mapping until its messages drain (docs/src/operations.md). ALLOW_INBOUND_REPLACE=true
///      overrides, for repairing a mapping once nothing is pending under it.
///
/// @dev Removals: a version the resolver maps that no `verifiers[]` entry declares is
///      typically a retired verifier's. Clearing it is OPT-IN: with
///      REMOVE_UNDECLARED_INBOUND_IMPLEMENTATIONS=true the run stages `{version, address(0)}`
///      in the same call; without it the run only WARNs. A version the deployment record
///      still holds is never removed: with the opt-in set, the run reverts.
///
/// Usage:
///   OUTPUT_MODE=SAFE forge script script/configure/ApplyInboundImplementationUpdates.s.sol \
///     --sig "run(string)" sepolia --rpc-url $SEPOLIA_RPC_URL
contract ApplyInboundImplementationUpdates is BaseScript {
  /// @notice Stages the removal of undeclared versions. `run()` sets it from
  ///         REMOVE_UNDECLARED_INBOUND_IMPLEMENTATIONS; callers and tests set it directly.
  bool public removeUndeclared;

  /// @notice Sets the removal opt-in directly, for tests and callers that never reach `run()`.
  function setRemoveUndeclared(
    bool enabled
  ) external {
    removeUndeclared = enabled;
  }

  /// @notice Single source of truth for the applyInboundImplementationUpdates calldata.
  function callFor(
    address resolver,
    VersionedVerifierResolver.InboundImplementationArgs[] memory args
  ) public pure returns (Call memory call) {
    call = Call({
      to: resolver, value: 0, data: abi.encodeCall(VersionedVerifierResolver.applyInboundImplementationUpdates, (args))
    });
  }

  /// @notice Build a single (version -> verifier) mapping entry.
  function toInboundArgs(
    bytes4 version,
    address verifier
  ) public pure returns (VersionedVerifierResolver.InboundImplementationArgs[] memory args) {
    args = new VersionedVerifierResolver.InboundImplementationArgs[](1);
    args[0] = VersionedVerifierResolver.InboundImplementationArgs({version: version, verifier: verifier});
  }

  /// @notice True when the resolver already routes this version to `verifier`.
  function isCurrent(
    address resolver,
    bytes4 version,
    address verifier
  ) public view returns (bool) {
    return VersionedVerifierResolver(resolver).getInboundImplementation(abi.encodePacked(version)) == verifier;
  }

  function run(
    string calldata chainAlias
  ) external {
    _initOutput(chainAlias);
    removeUndeclared = vm.envOr("REMOVE_UNDECLARED_INBOUND_IMPLEMENTATIONS", false);
    _run(
      chainAlias,
      ConfigLib.readDeployment(chainAlias),
      ConfigLib.readOperator(chainAlias),
      ConfigLib.readLanes(),
      vm.envOr("ALLOW_INBOUND_REPLACE", false)
    );
  }

  /// @dev run() past output selection, with its config reads as parameters so a test can
  ///      drive it without the env or `config/`. Every path ends in the one `_flush`.
  function _run(
    string memory chainAlias,
    Types.Deployment memory deployment,
    Types.OperatorConfig memory operator,
    Types.LaneConfig[] memory lanes,
    bool allowReplace
  ) internal {
    // The diff below reads the resolver, so an unreachable one must fail here with a
    // legible reason rather than as a bare revert inside the first getter call.
    _assertReachable(deployment.resolver, "resolver");

    console2.log("[ApplyInboundImplementationUpdates] chain:", chainAlias);
    console2.log("  target resolver:", deployment.resolver);

    _requireDestLaneTagsDeclared(lanes, chainAlias, operator);

    (VersionedVerifierResolver.InboundImplementationArgs[] memory args, uint256 declared) =
      argsFor(deployment, operator);
    _checkReplacements(deployment.resolver, args, allowReplace);
    VersionedVerifierResolver.InboundImplementationArgs[] memory removals = removalsFor(deployment, operator);

    if (args.length == 0 && removals.length == 0 && declared == 0) {
      console2.log("  nothing to do: the operator file declares no verifiers for", chainAlias);
    } else if (args.length == 0 && removals.length == 0) {
      console2.log("  nothing to do: every inbound version is already current:", declared);
    } else {
      console2.log("  staging versions:", args.length, "of", declared);
      console2.log("  staging removals:", removals.length);
      _stage(callFor(deployment.resolver, _withRemovals(args, removals)));
    }

    // Reached with nothing staged too, so a stale batch from an earlier run is removed.
    _flush("apply-inbound-implementations");
  }

  /// @notice The upserts a run would stage: one entry per `verifiers[]` tag of the operator
  ///         file, minus the tags the resolver already maps to the recorded verifier.
  /// @dev Reverts when a declared tag has no recorded verifier, or its recorded verifier
  ///      fails the on-chain check (`ConfigLib.liveVerifierByTag`). A tag mapped to another
  ///      verifier is included here; `run()` refuses it without ALLOW_INBOUND_REPLACE.
  /// @return args The entries to send, in operator-file order. Its length IS the staged count.
  /// @return declared How many tags the operator file declares, current or not.
  function argsFor(
    Types.Deployment memory deployment,
    Types.OperatorConfig memory operator
  ) public view returns (VersionedVerifierResolver.InboundImplementationArgs[] memory args, uint256 declared) {
    ResolverMapLib.InboundEntry[] memory entries = ResolverMapLib.inbound(deployment, operator);
    // Sized to the upper bound, trimmed to the staged count below.
    args = new VersionedVerifierResolver.InboundImplementationArgs[](entries.length);
    uint256 staged = 0;

    for (uint256 i = 0; i < entries.length; ++i) {
      if (!entries[i].declared) continue;
      ++declared;

      address verifier = ConfigLib.liveVerifierByTag(deployment, entries[i].version);
      if (entries[i].actual == verifier) {
        console2.log("  version UNCHANGED:", ConfigLib.tagToString(entries[i].version));
        continue;
      }
      console2.log("  version STAGED:", ConfigLib.tagToString(entries[i].version));
      console2.log("    verifier:", verifier);
      args[staged++] =
        VersionedVerifierResolver.InboundImplementationArgs({version: entries[i].version, verifier: verifier});
    }

    // Drop the unused tail: a memory array's first word is its length, and `staged` only
    // ever shrinks it. The zero-filled tail would clear version 0.
    // solhint-disable-next-line no-inline-assembly
    assembly {
      mstore(args, staged)
    }
  }

  /// @notice The removals a run would stage: every version the resolver maps that no
  ///         `verifiers[]` entry declares when `removeUndeclared` is set, otherwise none,
  ///         with a WARN per version. Each removal is a `{version, address(0)}` entry.
  /// @dev Reverts when `removeUndeclared` is set and the deployment record still holds an
  ///      undeclared version.
  function removalsFor(
    Types.Deployment memory deployment,
    Types.OperatorConfig memory operator
  ) public view returns (VersionedVerifierResolver.InboundImplementationArgs[] memory removals) {
    ResolverMapLib.InboundEntry[] memory entries = ResolverMapLib.inbound(deployment, operator);
    removals = new VersionedVerifierResolver.InboundImplementationArgs[](entries.length);
    uint256 staged = 0;
    uint256 left = 0;

    for (uint256 i = 0; i < entries.length; ++i) {
      if (entries[i].declared) continue;
      string memory tag = ConfigLib.tagToString(entries[i].version);
      if (removeUndeclared) {
        require(
          !entries[i].recorded,
          string.concat(
            "ApplyInboundImplementationUpdates: versionTag ",
            tag,
            " has no verifiers[] entry but is still in the deployment record of ",
            deployment.aliasName,
            " - restore the verifiers[] entry, or delete the record entry first if the verifier is retired"
          )
        );
        console2.log("  version REMOVAL STAGED (no verifiers[] entry declares it):", tag);
        removals[staged++] =
          VersionedVerifierResolver.InboundImplementationArgs({version: entries[i].version, verifier: address(0)});
      } else {
        console2.log("  WARN undeclared inbound version left MAPPED: no verifiers[] entry declares", tag);
        ++left;
      }
      console2.log("    verifier:", entries[i].actual);
    }
    if (left > 0) {
      console2.log(
        string.concat(
          "  WARN messages carrying it still resolve. To clear it, delete its deployment record entry if it has one, then run: REMOVE_UNDECLARED_INBOUND_IMPLEMENTATIONS=true make apply-inbound CHAIN=",
          deployment.aliasName
        )
      );
    }

    // Trim to the staged count; same idiom as `argsFor`.
    // solhint-disable-next-line no-inline-assembly
    assembly {
      mstore(removals, staged)
    }
  }

  /// @dev Reverts when a lane whose DEST is this chain pins a versionTag with no
  ///      `verifiers[]` entry in the chain's operator file.
  function _requireDestLaneTagsDeclared(
    Types.LaneConfig[] memory lanes,
    string memory chainAlias,
    Types.OperatorConfig memory operator
  ) private pure {
    for (uint256 i = 0; i < lanes.length; ++i) {
      if (!_stringsEqual(lanes[i].dest.aliasName, chainAlias)) continue;
      require(
        ConfigLib.hasVerifierConfigTag(operator, lanes[i].versionTag),
        string.concat(
          "ApplyInboundImplementationUpdates: lane ",
          lanes[i].name,
          " pins versionTag ",
          ConfigLib.tagToString(lanes[i].versionTag),
          ", which has no verifiers[] entry in config/operator/chains/",
          chainAlias,
          ".json"
        )
      );
    }
  }

  /// @dev Reverts when an upsert re-points a tag the resolver already maps to another
  ///      verifier, unless `allowReplace` (see the contract doc).
  function _checkReplacements(
    address resolver,
    VersionedVerifierResolver.InboundImplementationArgs[] memory args,
    bool allowReplace
  ) private view {
    for (uint256 i = 0; i < args.length; ++i) {
      address current = VersionedVerifierResolver(resolver).getInboundImplementation(abi.encodePacked(args[i].version));
      if (current == address(0)) continue;
      require(
        allowReplace,
        string.concat(
          "ApplyInboundImplementationUpdates: tag ",
          ConfigLib.tagToString(args[i].version),
          " already maps to verifier ",
          vm.toString(current),
          " on the resolver; re-pointing it to ",
          vm.toString(args[i].verifier),
          " sends messages still pending under it to the new verifier - rotate to a new tag,"
          " or set ALLOW_INBOUND_REPLACE=true once nothing is pending under the old one"
        )
      );
      console2.log("  WARN re-pointing a live tag (ALLOW_INBOUND_REPLACE):", ConfigLib.tagToString(args[i].version));
      console2.log("    replaced verifier:", current);
    }
  }

  /// @dev `args` followed by `removals`.
  function _withRemovals(
    VersionedVerifierResolver.InboundImplementationArgs[] memory args,
    VersionedVerifierResolver.InboundImplementationArgs[] memory removals
  ) private pure returns (VersionedVerifierResolver.InboundImplementationArgs[] memory all) {
    all = new VersionedVerifierResolver.InboundImplementationArgs[](args.length + removals.length);
    for (uint256 i = 0; i < args.length; ++i) {
      all[i] = args[i];
    }
    for (uint256 i = 0; i < removals.length; ++i) {
      all[args.length + i] = removals[i];
    }
  }
}
