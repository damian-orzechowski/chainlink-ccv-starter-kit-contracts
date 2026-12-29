// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ConfigLib} from "./ConfigLib.sol";
import {Types} from "./Types.sol";
import {VersionedVerifierResolver} from "@chainlink/contracts-ccip/contracts/ccvs/VersionedVerifierResolver.sol";

/// @title ResolverMapLib
/// @notice The resolver's inbound and outbound maps as config declares them, next to what
///         the resolver holds. Shared by ApplyInboundImplementationUpdates,
///         ApplyOutboundImplementationUpdates (which stage the differences) and DriftCheck
///         (which reports them).
/// @dev Inbound is declared by the `verifiers[]` entries of `config/operator/chains/<alias>.json`,
///      outbound by the lanes whose source is the chain. The deployment record supplies the
///      verifier address for a tag. Nothing here reverts on a tag without a recorded
///      verifier, or checks a recorded verifier on-chain: the callers decide.
library ResolverMapLib {
  /// @dev One versionTag: either declared in the operator file, or held by the resolver
  ///      without being declared.
  struct InboundEntry {
    bytes4 version;
    bool declared; // the operator file has a verifiers[] entry for this tag
    bool recorded; // the deployment record has a verifier for this tag
    address expected; // the recorded verifier of a declared tag; zero otherwise
    address actual; // the resolver's inbound implementation; zero when it has none
  }

  /// @dev One destination: either declared by a lane from this chain, or held by the
  ///      resolver without a lane declaring it.
  struct OutboundEntry {
    uint64 destChainSelector;
    bool declared; // a lane from this chain has this destination
    string lane; // that lane's name; empty when not declared
    bytes4 versionTag; // that lane's tag; zero when not declared
    bool recorded; // the deployment record has a verifier for the lane's tag
    address expected; // the recorded verifier of the lane's tag; zero otherwise
    address actual; // the resolver's outbound implementation; zero when it has none
  }

  /// @notice The inbound map of `deployment.resolver`: one entry per `operator.verifiers[]`
  ///         tag, in file order, then one per on-chain version no entry declares.
  function inbound(
    Types.Deployment memory deployment,
    Types.OperatorConfig memory operator
  ) internal view returns (InboundEntry[] memory entries) {
    VersionedVerifierResolver.InboundImplementationArgs[] memory onChain =
      VersionedVerifierResolver(deployment.resolver).getAllInboundImplementations();

    entries = new InboundEntry[](operator.verifiers.length + onChain.length);
    uint256 count = 0;

    for (uint256 i = 0; i < operator.verifiers.length; ++i) {
      bytes4 tag = operator.verifiers[i].versionTag;
      InboundEntry memory entry;
      entry.version = tag;
      entry.declared = true;
      entry.recorded = ConfigLib.hasVerifierTag(deployment, tag);
      if (entry.recorded) entry.expected = ConfigLib.verifierByTag(deployment, tag);
      for (uint256 j = 0; j < onChain.length; ++j) {
        if (onChain[j].version == tag) entry.actual = onChain[j].verifier;
      }
      entries[count++] = entry;
    }

    for (uint256 i = 0; i < onChain.length; ++i) {
      if (ConfigLib.hasVerifierConfigTag(operator, onChain[i].version)) continue;
      InboundEntry memory entry;
      entry.version = onChain[i].version;
      entry.recorded = ConfigLib.hasVerifierTag(deployment, onChain[i].version);
      entry.actual = onChain[i].verifier;
      entries[count++] = entry;
    }

    // Trim to the entry count: a memory array's first word is its length.
    // solhint-disable-next-line no-inline-assembly
    assembly {
      mstore(entries, count)
    }
  }

  /// @notice The outbound map of `deployment.resolver`: one entry per lane whose source is
  ///         `chainAlias`, in lane order, then one per on-chain destination no such lane has.
  function outbound(
    Types.Deployment memory deployment,
    Types.LaneConfig[] memory lanes,
    string memory chainAlias
  ) internal view returns (OutboundEntry[] memory entries) {
    VersionedVerifierResolver.OutboundImplementationArgs[] memory onChain =
      VersionedVerifierResolver(deployment.resolver).getAllOutboundImplementations();

    entries = new OutboundEntry[](lanes.length + onChain.length);
    uint256 count = 0;

    for (uint256 i = 0; i < lanes.length; ++i) {
      Types.LaneConfig memory lane = lanes[i];
      if (!_stringsEqual(lane.source.aliasName, chainAlias)) continue;
      OutboundEntry memory entry;
      entry.destChainSelector = lane.dest.chainSelector;
      entry.declared = true;
      entry.lane = lane.name;
      entry.versionTag = lane.versionTag;
      entry.recorded = ConfigLib.hasVerifierTag(deployment, lane.versionTag);
      if (entry.recorded) entry.expected = ConfigLib.verifierByTag(deployment, lane.versionTag);
      for (uint256 j = 0; j < onChain.length; ++j) {
        if (onChain[j].destChainSelector == lane.dest.chainSelector) entry.actual = onChain[j].verifier;
      }
      entries[count++] = entry;
    }

    uint256 declaredCount = count;
    for (uint256 i = 0; i < onChain.length; ++i) {
      bool declared = false;
      for (uint256 j = 0; j < declaredCount; ++j) {
        if (entries[j].destChainSelector == onChain[i].destChainSelector) declared = true;
      }
      if (declared) continue;
      OutboundEntry memory entry;
      entry.destChainSelector = onChain[i].destChainSelector;
      entry.actual = onChain[i].verifier;
      entries[count++] = entry;
    }

    // Trim to the entry count: a memory array's first word is its length.
    // solhint-disable-next-line no-inline-assembly
    assembly {
      mstore(entries, count)
    }
  }

  function _stringsEqual(
    string memory left,
    string memory right
  ) private pure returns (bool) {
    return keccak256(bytes(left)) == keccak256(bytes(right));
  }
}
