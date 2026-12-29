// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ConfigLib} from "../../src/lib/ConfigLib.sol";
import {Types} from "../../src/lib/Types.sol";
import {Test} from "forge-std/Test.sol";

/// @dev Library internals revert in the caller's frame, so expectRevert needs this
///      external-call indirection.
contract ChainAssertHarness {
  function assertChain(
    string calldata aliasName
  ) external view {
    ConfigLib.assertChain(aliasName);
  }

  function assertChainMatches(
    Types.ChainConfig calldata chainConfig,
    string calldata aliasName
  ) external view {
    ConfigLib.assertChainMatches(chainConfig, aliasName);
  }
}

/// @dev External seam for the lane readers, so their reverts land one call deeper than the test.
contract LaneReadHarness {
  function readLane(
    string calldata laneName
  ) external view returns (Types.LaneConfig memory) {
    return ConfigLib.readLane(laneName);
  }

  function readLaneUnchecked(
    string calldata laneName
  ) external view returns (Types.LaneConfig memory) {
    return ConfigLib.readLaneUnchecked(laneName);
  }

  function readLanesByPaths(
    string[] calldata paths
  ) external view returns (Types.LaneConfig[] memory) {
    return ConfigLib.readLanesByPaths(paths);
  }
}

/// @notice Unit tests for the config-as-data loader. Uses the shipped example files
///         directly (path-based) so it does not depend on operator-specific configs.
contract ConfigLibTest is Test {
  string internal constant LANE_EXAMPLE = "config/operator/lanes/sepolia-to-base_sepolia.example.json";

  function test_readLaneByPath_parsesExample() public view {
    Types.LaneConfig memory lane = ConfigLib.readLaneByPath(LANE_EXAMPLE);

    assertEq(lane.name, "sepolia-to-base_sepolia");
    assertEq(lane.source.aliasName, "sepolia");
    assertEq(lane.source.chainSelector, 16015286601757825753);
    assertEq(lane.dest.aliasName, "base_sepolia");
    assertEq(lane.dest.chainSelector, 10344971235874465080);
    assertEq(lane.versionTag, bytes4(0x00010001), "mandatory versionTag parsed");
  }

  /// @dev The join the loader makes on a lane's behalf: the lane pins a tag, and the
  ///      committee for it comes from the SOURCE chain's operator file. Nothing about the
  ///      signer set is readable from the lane file, which is what stops two
  ///      destinations of one source from disagreeing.
  function test_committeeForExampleLane_comesFromTheSourceOperatorFile() public view {
    Types.LaneConfig memory lane = ConfigLib.readLaneByPath(LANE_EXAMPLE);
    assertEq(lane.source.aliasName, "sepolia", "the example operator file is this lane's source");

    Types.SignatureConfig memory committee =
    ConfigLib.verifierConfigByTag(ConfigLib.readOperatorByPath(ROLES_EXAMPLE), lane.versionTag).signatureConfig;

    assertEq(committee.threshold, 7, "threshold read from the source's operator file");
    assertEq(committee.signers.length, 10, "committee read from the source's operator file");
  }

  /// @dev One entry per verifier tag, carrying everything that verifier is declared
  ///      with. The committee must respect "threshold < signers, threshold > 2/3".
  function test_readOperatorByPath_parsesVerifierEntry() public view {
    Types.OperatorConfig memory operator = ConfigLib.readOperatorByPath(ROLES_EXAMPLE);
    assertEq(operator.verifiers.length, 1, "one entry per verifier tag");

    Types.VerifierConfig memory v = ConfigLib.verifierConfigByTag(operator, bytes4(0x00010001));
    assertEq(v.storageLocations.length, 1, "where this verifier's signers publish");
    assertFalse(v.allowedFinality.allowSafeTag, "example allows full finality only");
    assertEq(v.signatureConfig.threshold, 7);
    assertEq(v.signatureConfig.signers.length, 10);
    assertLt(v.signatureConfig.threshold, v.signatureConfig.signers.length); // not N-of-N
    assertGt(uint256(v.signatureConfig.threshold) * 3, v.signatureConfig.signers.length * 2); // > 2/3
    assertEq(v.roles.owner, address(0x2000000000000000000000000000000000000001), "role holders travel with it");
  }

  function test_verifierConfigByTag_revertsOnUndeclaredTag() public {
    Types.OperatorConfig memory operator = ConfigLib.readOperatorByPath(ROLES_EXAMPLE);
    try this.callVerifierConfigByTag(operator, 0x00010002) {
      fail();
    } catch Error(string memory reason) {
      assertTrue(vm.contains(reason, "no verifiers entry for versionTag 0x00010002"), reason);
    }
  }

  /// @dev External wrapper: library internals inline, and the revert must happen in a CALL.
  function callVerifierConfigByTag(
    Types.OperatorConfig memory operator,
    bytes4 tag
  ) external pure returns (Types.VerifierConfig memory) {
    return ConfigLib.verifierConfigByTag(operator, tag);
  }

  /// @dev The versionTag is mandatory: a lane without one must fail with a message that
  ///      shows the expected key, not a bare "key not found".
  function test_readLaneByPath_revertsWhenVersionTagMissing() public {
    _expectLaneRevert("missing-tag", _laneJsonWithVersionTagLine(""), "has no versionTag");
  }

  function test_readLaneByPath_revertsOnZeroVersionTag() public {
    _expectLaneRevert("zero-tag", _laneJsonWithVersionTagLine("\"versionTag\": \"0x00000000\","), "is malformed");
  }

  /// @dev Tags are cross-chain identities, so lanes may only pin tags enumerated in the
  ///      repo-wide catalog — a typo here would otherwise name a verifier that exists nowhere.
  function test_readLaneByPath_revertsOnUncatalogedVersionTag() public {
    _expectLaneRevert(
      "unknown-tag", _laneJsonWithVersionTagLine("\"versionTag\": \"0xdeadbeef\","), "not catalogued in"
    );
  }

  function test_readVersionTags_parsesTheCommittedCatalog() public view {
    bytes4[] memory tags = ConfigLib.readVersionTags();
    bool found = false;
    for (uint256 i = 0; i < tags.length; ++i) {
      if (tags[i] == bytes4(0x00010001)) found = true;
    }
    assertTrue(found, "the current versionTag is catalogued");
  }

  function test_requireKnownTag_acceptsCataloguedTag() public view {
    ConfigLib.requireKnownTag(bytes4(0x00010001), "test");
  }

  function test_requireKnownTag_revertsOnUnknownTag() public {
    try this.callRequireKnownTag(0xdeadbeef) {
      fail();
    } catch Error(string memory reason) {
      assertTrue(vm.contains(reason, "not catalogued in config/operator.json"), reason);
    }
  }

  /// @dev External wrapper: library internals inline, and the revert must happen in a CALL.
  function callRequireKnownTag(
    bytes4 tag
  ) external view {
    ConfigLib.requireKnownTag(tag, "test");
  }

  function test_readLaneByPath_revertsOnDuplicateAllowedSender() public {
    _expectLaneRevert(
      "dup-sender",
      _laneJsonWithAllowlist(
        '"allowedSenders":["0x3000000000000000000000000000000000000001","0x3000000000000000000000000000000000000001"]'
      ),
      "duplicate address 0x3000000000000000000000000000000000000001 in .allowlist.allowedSenders"
    );
  }

  function test_readLaneByPath_revertsOnSendersWithAllowlistDisabled() public {
    _expectLaneRevert(
      "senders-disabled",
      _laneJsonWithAllowlist(false, '"allowedSenders":["0x3000000000000000000000000000000000000001"]'),
      "ConfigLib: allowedSenders requires allowlistEnabled=true in out/governance/lane-senders-disabled.local.json"
    );
  }

  function test_readLaneByPath_revertsOnZeroAllowedSender() public {
    _expectLaneRevert(
      "zero-sender",
      _laneJsonWithAllowlist('"allowedSenders":["0x0000000000000000000000000000000000000000"]'),
      "zero address in .allowlist.allowedSenders"
    );
  }

  function test_readLaneByPath_acceptsAllowlistDisabledWithNoSenders() public {
    string memory path = "out/governance/lane-disabled-empty.local.json";
    vm.createDir("out/governance", true);
    vm.writeFile(path, _laneJsonWithAllowlist(false, '"allowedSenders":[]'));
    Types.LaneConfig memory lane = this.callReadLane(path);
    vm.removeFile(path);
    assertFalse(lane.allowlist.allowlistEnabled);
    assertEq(lane.allowlist.allowedSenders.length, 0);
  }

  function test_allowlistError_listsEveryBrokenRule() public pure {
    Types.AllowlistConfig memory allowlist;
    allowlist.allowedSenders = new address[](3);
    allowlist.allowedSenders[0] = address(0xA1);
    allowlist.allowedSenders[2] = address(0xA1);
    assertEq(
      ConfigLib.allowlistError(allowlist),
      string.concat(
        "allowedSenders requires allowlistEnabled=true; ",
        "duplicate address 0x00000000000000000000000000000000000000A1 in .allowlist.allowedSenders; ",
        "zero address in .allowlist.allowedSenders"
      )
    );
  }

  function test_allowlistError_emptyForAValidAllowlist() public pure {
    Types.AllowlistConfig memory allowlist;
    allowlist.allowlistEnabled = true;
    allowlist.allowedSenders = new address[](1);
    allowlist.allowedSenders[0] = address(0xA1);
    assertEq(ConfigLib.allowlistError(allowlist), "");
  }

  function _laneJsonWithAllowlist(
    string memory allowedSendersLine
  ) private pure returns (string memory) {
    return _laneJsonWithAllowlist(true, allowedSendersLine);
  }

  function _laneJsonWithAllowlist(
    bool allowlistEnabled,
    string memory allowedSendersLine
  ) private pure returns (string memory) {
    return string.concat(
      '{"name":"tmp-lane",',
      '"source":{"alias":"a","chainSelector":"1"},',
      '"dest":{"alias":"b","chainSelector":"2"},',
      '"versionTag":"0x00010001",',
      '"remoteChainConfig":{"router":"0x0000000000000000000000000000000000000000",',
      '"feeUSDCents":0,"gasForVerification":200000,"payloadSizeBytes":0},',
      '"allowlist":{"allowlistEnabled":',
      allowlistEnabled ? "true," : "false,",
      allowedSendersLine,
      "}}"
    );
  }

  function _laneJsonWithVersionTagLine(
    string memory versionTagLine
  ) private pure returns (string memory) {
    return string.concat(
      '{"name":"tmp-lane",',
      '"source":{"alias":"a","chainSelector":"1"},',
      '"dest":{"alias":"b","chainSelector":"2"},',
      versionTagLine,
      '"allowlist":{"allowlistEnabled":false,"allowedSenders":[]}}'
    );
  }

  /// @dev Forge runs tests concurrently against a shared filesystem, so each test
  ///      writing a fixture file must use its OWN path.
  function _expectLaneRevert(
    string memory caseName,
    string memory json,
    string memory reasonFragment
  ) private {
    string memory path = string.concat("out/governance/lane-", caseName, ".local.json");
    vm.createDir("out/governance", true);
    vm.writeFile(path, json);
    try this.callReadLane(path) {
      fail();
    } catch Error(string memory reason) {
      assertTrue(vm.contains(reason, reasonFragment), string.concat("reason names the problem: ", reason));
    }
    vm.removeFile(path);
  }

  /// @dev External wrapper: library internals inline, and the revert must happen in a CALL.
  function callReadLane(
    string calldata path
  ) external view returns (Types.LaneConfig memory) {
    return ConfigLib.readLaneByPath(path);
  }

  function test_lanesForChain_keepsTheLanesNamingTheAliasAtEitherEnd() public {
    string[] memory paths = new string[](3);
    paths[0] = _writeLaneFixture("for-chain-a-b", _laneEndpointsJson("a", "b"));
    paths[1] = _writeLaneFixture("for-chain-c-d", _laneEndpointsJson("c", "d"));
    paths[2] = _writeLaneFixture("for-chain-d-a", _laneEndpointsJson("d", "a"));

    string[] memory forChain = ConfigLib.lanesForChain(paths, "a", 1);
    assertEq(forChain.length, 2, "a is the source of one lane and the dest of another");
    assertEq(forChain[0], paths[0], "source end, input order kept");
    assertEq(forChain[1], paths[2], "dest end");
    assertEq(ConfigLib.lanesForChain(paths, "e", 5).length, 0, "no lane names e");

    _removeLaneFixtures(paths);
  }

  function test_lanesForChain_skipsAnotherChainsLaneThatDoesNotLoad() public {
    string[] memory paths = new string[](1);
    paths[0] = _writeLaneFixture(
      "for-chain-unloadable",
      '{"source":{"alias":"c","chainSelector":"not a number"},"dest":{"alias":"d","chainSelector":{"x":1}}}'
    );

    try this.callReadLane(paths[0]) {
      fail();
    } catch {}
    assertEq(ConfigLib.lanesForChain(paths, "a", 1).length, 0, "not read past its aliases and chain selectors");

    _removeLaneFixtures(paths);
  }

  function test_lanesForChain_keepsALaneNamingTheChainBySelectorOnly() public {
    string[] memory paths = new string[](3);
    paths[0] = _writeLaneFixture(
      "for-chain-selector-source",
      '{"source":{"alias":"c","chainSelector":"16015286601757825753"},"dest":{"alias":"d","chainSelector":"2"}}'
    );
    paths[1] = _writeLaneFixture(
      "for-chain-selector-dest",
      '{"source":{"alias":"d","chainSelector":"2"},"dest":{"alias":"c","chainSelector":16015286601757825753}}'
    );
    paths[2] = _writeLaneFixture(
      "for-chain-selector-other",
      '{"source":{"alias":"c","chainSelector":"3"},"dest":{"alias":"d","chainSelector":"2"}}'
    );

    string[] memory forChain = ConfigLib.lanesForChain(paths, "a", 16_015_286_601_757_825_753);
    assertEq(forChain.length, 2, "a's selector at the source of one lane and the dest of another");
    assertEq(forChain[0], paths[0], "source selector, as a string");
    assertEq(forChain[1], paths[1], "dest selector, as a number");

    _removeLaneFixtures(paths);
  }

  /// @dev The pair `checkLaneDirections` reports: a file that names two other aliases but this
  ///      chain's selectors declares the same direction as this chain's own lane.
  function test_lanesForChain_keepsBothFilesOfADuplicateDirection() public {
    string[] memory paths = new string[](2);
    paths[0] = _writeLaneFixture(
      "for-chain-dup-own", '{"source":{"alias":"a","chainSelector":"1"},"dest":{"alias":"b","chainSelector":"2"}}'
    );
    paths[1] = _writeLaneFixture(
      "for-chain-dup-copy", '{"source":{"alias":"x","chainSelector":"1"},"dest":{"alias":"y","chainSelector":"2"}}'
    );

    assertEq(ConfigLib.lanesForChain(paths, "a", 1).length, 2, "source chain sees both files");
    assertEq(ConfigLib.lanesForChain(paths, "b", 2).length, 2, "dest chain sees both files");

    _removeLaneFixtures(paths);
  }

  function test_lanesForChain_revertsOnALaneWithoutAnAlias() public {
    string[] memory paths = new string[](1);
    paths[0] = _writeLaneFixture("for-chain-no-alias", '{"source":{},"dest":{"alias":"d"}}');

    try this.callLanesForChain(paths, "a", 1) {
      fail();
    } catch Error(string memory reason) {
      assertEq(reason, string.concat("ConfigLib: ", paths[0], " has no source.alias or no dest.alias"));
    }

    _removeLaneFixtures(paths);
  }

  /// @dev External wrapper: library internals inline, and the revert must happen in a CALL.
  function callLanesForChain(
    string[] calldata paths,
    string calldata aliasName,
    uint64 chainSelector
  ) external view returns (string[] memory) {
    return ConfigLib.lanesForChain(paths, aliasName, chainSelector);
  }

  function _laneEndpointsJson(
    string memory sourceAlias,
    string memory destAlias
  ) private pure returns (string memory) {
    return string.concat('{"source":{"alias":"', sourceAlias, '"},"dest":{"alias":"', destAlias, '"}}');
  }

  /// @dev Own fixture path per case: forge runs tests concurrently on a shared filesystem.
  function _writeLaneFixture(
    string memory caseName,
    string memory json
  ) private returns (string memory path) {
    path = string.concat("out/governance/lane-", caseName, ".local.json");
    vm.createDir("out/governance", true);
    vm.writeFile(path, json);
  }

  function _removeLaneFixtures(
    string[] memory paths
  ) private {
    for (uint256 i = 0; i < paths.length; ++i) {
      vm.removeFile(paths[i]);
    }
  }

  function test_listLanes_skipsTemplatesAndExamples() public view {
    // Every listed path must be a .json and must NOT be a template or example,
    // regardless of how many real lane files exist locally.
    string[] memory lanes = ConfigLib.listLanes();
    for (uint256 i = 0; i < lanes.length; ++i) {
      string memory name = _fileName(lanes[i]);
      assertTrue(_endsWith(name, ".json"), "listed file must end in .json");
      assertFalse(_startsWith(name, "_template"), "must skip _template files");
      assertFalse(_endsWith(name, ".example.json"), "must skip .example.json files");
      assertFalse(_startsWith(name, "zz-scratch-"), "must skip zz-scratch fixtures");
    }
  }

  // ---------------------------------------------------------------------------
  //  real config files: decided by the file name, not the folders above it
  // ---------------------------------------------------------------------------

  /// @dev A folder whose name holds `zz-scratch-`, `_template` and `.example.`.
  string internal constant MARKER_FOLDER = "zz-scratch-l27_template.example.dir";
  string internal constant MARKER_DIR = "out/governance/zz-scratch-l27_template.example.dir/";

  function test_isRealConfigFile_ignoresFolderNames() public pure {
    assertTrue(ConfigLib.isRealConfigFile("/work/kit_template/config/operator/lanes/sepolia-to-base_sepolia.json"));
    assertTrue(ConfigLib.isRealConfigFile("/work/kit.example.v2/config/operator/lanes/sepolia-to-base_sepolia.json"));
    assertTrue(ConfigLib.isRealConfigFile("/work/zz-scratch-kit/config/operator/lanes/sepolia-to-base_sepolia.json"));
    assertTrue(ConfigLib.isRealConfigFile("/_template/zz-scratch-kit/sepolia.example.json/sepolia.json"));
  }

  function test_isRealConfigFile_skipsTemplateExampleAndFixture() public pure {
    assertFalse(ConfigLib.isRealConfigFile("/work/kit/config/operator/lanes/_template.json"));
    assertFalse(ConfigLib.isRealConfigFile("/work/kit/config/operator/lanes/sepolia-to-base_sepolia.example.json"));
    assertFalse(ConfigLib.isRealConfigFile("/work/kit/config/chains/zz-scratch-ownership-factory.json"));
  }

  /// @dev `_template` and `zz-scratch-` match at the start of the name, `.example.json` at its end.
  function test_isRealConfigFile_keepsAMarkerElsewhereInTheName() public pure {
    assertTrue(ConfigLib.isRealConfigFile("config/operator/lanes/sepolia-to-my_template_net.json"));
    assertTrue(ConfigLib.isRealConfigFile("config/chains/my-zz-scratch-net.json"));
    assertTrue(ConfigLib.isRealConfigFile("config/chains/my.example.net.json"));
  }

  function test_isRealConfigFile_skipsNonJson() public pure {
    assertFalse(ConfigLib.isRealConfigFile("config/operator/lanes/README.md"));
    assertFalse(ConfigLib.isRealConfigFile("config/operator/lanes/sepolia.json.bak"));
    assertFalse(ConfigLib.isRealConfigFile("config/operator/lanes/"));
    assertFalse(ConfigLib.isRealConfigFile(""));
  }

  function test_isRealConfigFile_pathWithoutFolderIsJudgedAsTheName() public pure {
    assertTrue(ConfigLib.isRealConfigFile("sepolia.json"));
    assertFalse(ConfigLib.isRealConfigFile("_template.json"));
    assertFalse(ConfigLib.isRealConfigFile("sepolia.example.json"));
    assertFalse(ConfigLib.isRealConfigFile("zz-scratch-sepolia.json"));
  }

  /// @dev Lists a real directory, so the paths are the ones `vm.readDir` returns.
  function test_listRealJsonFiles_inMarkerNamedFolder_returnsTheRealFile() public {
    vm.createDir(MARKER_DIR, true);
    vm.writeFile(string.concat(MARKER_DIR, "_template.json"), "{}");
    vm.writeFile(string.concat(MARKER_DIR, "a-to-b.example.json"), "{}");
    vm.writeFile(string.concat(MARKER_DIR, "zz-scratch-x.json"), "{}");
    vm.writeFile(string.concat(MARKER_DIR, "notes.txt"), "");
    vm.writeFile(string.concat(MARKER_DIR, "a-to-b.json"), "{}");

    string[] memory paths = ConfigLib.listRealJsonFiles(MARKER_DIR);

    assertEq(paths.length, 1, "exactly the one real file");
    assertTrue(vm.contains(paths[0], MARKER_FOLDER), "the listed path holds the folder name");
    assertEq(_fileName(paths[0]), "a-to-b.json");

    vm.removeDir(MARKER_DIR, true);
  }

  // ---------------------------------------------------------------------------
  //  roles: factory.allowlist
  // ---------------------------------------------------------------------------

  string internal constant ROLES_EXAMPLE = "config/operator/chains/sepolia.example.json";

  function test_readOperatorByPath_parsesFactoryAllowlist() public view {
    Types.OperatorConfig memory operator = ConfigLib.readOperatorByPath(ROLES_EXAMPLE);
    assertEq(operator.factory.roles.allowlist.length, 1, "one allowlisted account");
    assertEq(
      operator.factory.roles.allowlist[0], address(0x2000000000000000000000000000000000000001), "the example account"
    );
  }

  function test_readOperatorByPath_revertsWhenFactoryAllowlistMissing() public {
    _expectRolesRevert(
      "no-allowlist", _rolesJson('"factory":{"roles":{"owner":"0x2000000000000000000000000000000000000001"}}')
    );
  }

  function test_readOperatorByPath_revertsOnZeroInFactoryAllowlist() public {
    _expectRolesRevert(
      "zero-in-allowlist",
      _rolesJson(
        '"factory":{"roles":{"owner":"0x2000000000000000000000000000000000000001",'
        '"allowlist":["0x0000000000000000000000000000000000000000"]}}'
      ),
      "zero address in factory.allowlist"
    );
  }

  function test_readOperatorByPath_revertsOnDuplicateInFactoryAllowlist() public {
    _expectRolesRevert(
      "dup-in-allowlist",
      _rolesJson(
        '"factory":{"roles":{"owner":"0x2000000000000000000000000000000000000001",'
        '"allowlist":["0x2000000000000000000000000000000000000001","0x2000000000000000000000000000000000000001"]}}'
      ),
      "duplicate address 0x2000000000000000000000000000000000000001 in .factory.roles.allowlist"
    );
  }

  function test_readOperatorByPath_acceptsEmptyFactoryAllowlist() public {
    string memory path = "out/governance/roles-empty-allowlist.local.json";
    vm.createDir("out/governance", true);
    vm.writeFile(
      path, _rolesJson('"factory":{"roles":{"owner":"0x2000000000000000000000000000000000000001","allowlist":[]}}')
    );
    Types.OperatorConfig memory operator = ConfigLib.readOperatorByPath(path);
    assertEq(operator.factory.roles.allowlist.length, 0, "[] is the deliberate revoke-everyone set");
    vm.removeFile(path);
  }

  /// @dev An operator file with no verifiers, so only the `factory` object varies per case.
  function _rolesJson(
    string memory factoryObject
  ) private pure returns (string memory) {
    return string.concat(
      '{"alias":"zz-roles-fixture","verifiers":[],',
      '"resolver":{"roles":{"owner":"0x2000000000000000000000000000000000000001",',
      '"feeAggregator":"0x2000000000000000000000000000000000000005"}},',
      factoryObject,
      "}"
    );
  }

  function _expectRolesRevert(
    string memory caseName,
    string memory json
  ) private {
    _expectRolesRevert(caseName, json, "");
  }

  /// @dev Own fixture path per case: forge runs tests concurrently on a shared filesystem.
  ///      An empty `reasonFragment` asserts only that the file is rejected — a missing key
  ///      reverts inside the cheatcode, so its message is not ours to pin down.
  function _expectRolesRevert(
    string memory caseName,
    string memory json,
    string memory reasonFragment
  ) private {
    string memory path = string.concat("out/governance/roles-", caseName, ".local.json");
    vm.createDir("out/governance", true);
    vm.writeFile(path, json);
    bool reverted = true;
    try this.callReadRoles(path) {
      reverted = false;
    } catch Error(string memory reason) {
      if (bytes(reasonFragment).length > 0) {
        assertTrue(vm.contains(reason, reasonFragment), string.concat("reason names the problem: ", reason));
      }
    } catch {}
    vm.removeFile(path);
    assertTrue(reverted, "readOperatorByPath must reject this file");
  }

  /// @dev External wrapper: library internals inline, and the revert must happen in a CALL.
  function callReadRoles(
    string calldata path
  ) external view returns (Types.OperatorConfig memory) {
    return ConfigLib.readOperatorByPath(path);
  }

  // ---------------------------------------------------------------------------
  //  operator file read by alias: the alias it declares must equal the filename
  // ---------------------------------------------------------------------------

  string internal constant OPERATOR_ALIAS_MISMATCH =
    "ConfigLib: config/operator/chains/zz-scratch-alias-mismatch.json declares alias 'zz-scratch-alias-other' (must equal the filename)";

  function test_readOperator_readsWhenAliasEqualsFilename() public view {
    assertEq(ConfigLib.readOperator("zz-scratch-alias-match").aliasName, "zz-scratch-alias-match");
    assertEq(
      ConfigLib.readOperatorOrEmpty("zz-scratch-alias-match").resolver.roles.owner,
      address(0x2000000000000000000000000000000000000001),
      "the file is read, not the empty default"
    );
  }

  function test_readOperator_revertsWhenFileDeclaresAnotherAlias() public {
    try this.callReadOperator("zz-scratch-alias-mismatch") {
      fail();
    } catch Error(string memory reason) {
      assertEq(reason, OPERATOR_ALIAS_MISMATCH);
    }
  }

  function test_readOperatorOrEmpty_revertsWhenFileDeclaresAnotherAlias() public {
    try this.callReadOperatorOrEmpty("zz-scratch-alias-mismatch") {
      fail();
    } catch Error(string memory reason) {
      assertEq(reason, OPERATOR_ALIAS_MISMATCH);
    }
  }

  function test_readOperatorOrEmpty_missingReturnsAliasOnly() public view {
    Types.OperatorConfig memory operator = ConfigLib.readOperatorOrEmpty("does-not-exist-xyz");
    assertEq(operator.aliasName, "does-not-exist-xyz", "alias set");
    assertEq(operator.verifiers.length, 0, "no verifiers");
  }

  function test_committeeFor_revertsWhenTheSourceFileDeclaresAnotherAlias() public {
    Types.LaneConfig memory lane;
    lane.source.aliasName = "zz-scratch-alias-mismatch";
    lane.versionTag = bytes4(0x00010001);

    try this.callCommitteeFor(lane) {
      fail();
    } catch Error(string memory reason) {
      assertEq(reason, OPERATOR_ALIAS_MISMATCH);
    }
  }

  /// @dev External wrapper: library internals inline, and the revert must happen in a CALL.
  function callReadOperator(
    string calldata aliasName
  ) external view returns (Types.OperatorConfig memory) {
    return ConfigLib.readOperator(aliasName);
  }

  /// @dev External wrapper: library internals inline, and the revert must happen in a CALL.
  function callReadOperatorOrEmpty(
    string calldata aliasName
  ) external view returns (Types.OperatorConfig memory) {
    return ConfigLib.readOperatorOrEmpty(aliasName);
  }

  /// @dev External wrapper: library internals inline, and the revert must happen in a CALL.
  function callCommitteeFor(
    Types.LaneConfig calldata lane
  ) external view returns (Types.SignatureConfig memory) {
    return ConfigLib.committeeFor(lane);
  }

  // ---------------------------------------------------------------------------
  //  allowedFinality: the typed block (config/operator/chains)
  // ---------------------------------------------------------------------------
  function test_readOperatorByPath_parsesAllowedFinalityBlock() public {
    Types.OperatorConfig memory operator =
      _readOperator("finality-both", '"allowedFinality":{"allowSafeTag":true,"minBlockDepth":5},');
    assertTrue(operator.verifiers[0].allowedFinality.allowSafeTag, "safe tag read");
    assertEq(operator.verifiers[0].allowedFinality.minBlockDepth, 5, "depth read");
    assertEq(operator.verifiers[0].storageLocations.length, 1, "storage locations read");

    operator = _readOperator("finality-empty", '"allowedFinality":{},');
    assertFalse(operator.verifiers[0].allowedFinality.allowSafeTag, "empty block: no safe tag");
    assertEq(operator.verifiers[0].allowedFinality.minBlockDepth, 0, "empty block: no depth");

    operator = _readOperator("finality-max", '"allowedFinality":{"minBlockDepth":65535},');
    assertEq(operator.verifiers[0].allowedFinality.minBlockDepth, 65535, "max depth read");
  }

  function test_readOperatorByPath_revertsWhenAllowedFinalityMissing() public {
    _expectOperatorRevert("finality-missing", "", "has no .verifiers[0].allowedFinality");
  }

  /// @dev A misspelt key would otherwise load as full finality only, with no error.
  function test_readOperatorByPath_revertsOnUnknownAllowedFinalityKey() public {
    _expectOperatorRevert("finality-typo", '"allowedFinality":{"minBlockDepht":5},', "unknown key 'minBlockDepht'");
  }

  /// @dev Zero depth is the codec's spelling of full finality, so a written zero is a
  ///      contradiction; above 65535 does not fit the 16-bit field.
  function test_readOperatorByPath_revertsOnOutOfRangeMinBlockDepth() public {
    _expectOperatorRevert("finality-zero", '"allowedFinality":{"minBlockDepth":0},', "must be 1..65535");
    _expectOperatorRevert("finality-over", '"allowedFinality":{"minBlockDepth":65536},', "must be 1..65535");
  }

  /// @dev Declared [A, A, B, C] with threshold 3 is rejected at load.
  function test_readOperatorByPath_revertsOnDuplicateSigner() public {
    _expectRolesRevert(
      "dup-signer",
      _operatorJson(
        '"allowedFinality":{},',
        '"signatureConfig":{"threshold":3,"signers":["0x1000000000000000000000000000000000000001",'
        '"0x1000000000000000000000000000000000000001","0x1000000000000000000000000000000000000002",'
        '"0x1000000000000000000000000000000000000003"]},'
      ),
      "duplicate address 0x1000000000000000000000000000000000000001 in .verifiers[0].signatureConfig.signers"
    );
  }

  function test_readOperatorByPath_parsesDistinctSigners() public {
    string memory path = "out/governance/operator-distinct-signers.local.json";
    vm.createDir("out/governance", true);
    vm.writeFile(
      path,
      _operatorJson(
        '"allowedFinality":{},',
        '"signatureConfig":{"threshold":2,"signers":["0x1000000000000000000000000000000000000001",'
        '"0x1000000000000000000000000000000000000002","0x1000000000000000000000000000000000000003"]},'
      )
    );
    Types.OperatorConfig memory operator = ConfigLib.readOperatorByPath(path);
    vm.removeFile(path);
    assertEq(operator.verifiers[0].signatureConfig.signers.length, 3, "three signers");
    assertEq(operator.verifiers[0].signatureConfig.threshold, 2, "threshold");
  }

  function _operatorJson(
    string memory allowedFinalityLine
  ) private pure returns (string memory) {
    return _operatorJson(allowedFinalityLine, '"signatureConfig":{"threshold":0,"signers":[]},');
  }

  function _operatorJson(
    string memory allowedFinalityLine,
    string memory signatureConfigLine
  ) private pure returns (string memory) {
    return string.concat(
      '{"alias":"tmp-operator","verifiers":[{"versionTag":"0x00010001",',
      allowedFinalityLine,
      '"storageLocations":["https://aggregator.example/ccv"],',
      signatureConfigLine,
      '"roles":{"owner":"0x2000000000000000000000000000000000000001",',
      '"storageLocationsAdmin":"0x2000000000000000000000000000000000000002",',
      '"allowlistAdmin":"0x2000000000000000000000000000000000000003",',
      '"feeAggregator":"0x2000000000000000000000000000000000000004"}}],',
      '"resolver":{"roles":{"owner":"0x2000000000000000000000000000000000000001",',
      '"feeAggregator":"0x2000000000000000000000000000000000000005"}},',
      '"factory":{"roles":{"owner":"0x2000000000000000000000000000000000000001","allowlist":[]}}}'
    );
  }

  /// @dev Own fixture path per case: forge runs tests concurrently on a shared filesystem.
  function _readOperator(
    string memory caseName,
    string memory allowedFinalityLine
  ) private returns (Types.OperatorConfig memory operator) {
    string memory path = string.concat("out/governance/operator-", caseName, ".local.json");
    vm.createDir("out/governance", true);
    vm.writeFile(path, _operatorJson(allowedFinalityLine));
    operator = ConfigLib.readOperatorByPath(path);
    vm.removeFile(path);
  }

  function _expectOperatorRevert(
    string memory caseName,
    string memory allowedFinalityLine,
    string memory reasonFragment
  ) private {
    string memory path = string.concat("out/governance/operator-", caseName, ".local.json");
    vm.createDir("out/governance", true);
    vm.writeFile(path, _operatorJson(allowedFinalityLine));
    try this.callReadRoles(path) {
      fail();
    } catch Error(string memory reason) {
      assertTrue(vm.contains(reason, reasonFragment), string.concat("reason names the problem: ", reason));
    }
    vm.removeFile(path);
  }

  // ---------------------------------------------------------------------------
  //  chains: the synced reference has a closed key set
  // ---------------------------------------------------------------------------
  function test_readChainByPath_parsesEveryKey() public {
    Types.ChainConfig memory chainConfig = _readChain("all-keys", "");
    assertEq(chainConfig.aliasName, "tmp-chain", "alias");
    assertEq(chainConfig.chainId, 31337, "chainId");
    assertEq(chainConfig.chainSelector, 1, "chainSelector");
    assertEq(chainConfig.router, address(1), "router");
    assertEq(chainConfig.rmn, address(1), "rmn");
    assertEq(chainConfig.feeTokens.length, 0, "feeTokens");
  }

  /// @dev A key the sync does not own is operator data in the wrong file.
  function test_readChainByPath_rejectsUnknownKey() public {
    _expectChainRevert("stray-key", '"stray":1,', "unknown key 'stray'");
  }

  function _chainJson(
    string memory extraLine
  ) private pure returns (string memory) {
    return string.concat(
      '{"alias":"tmp-chain","chainId":31337,"chainSelector":"1",',
      '"router":"0x0000000000000000000000000000000000000001",',
      '"rmn":"0x0000000000000000000000000000000000000001",',
      extraLine,
      '"feeTokens":[],"explorerAddressPath":""}'
    );
  }

  /// @dev Own fixture path per case: forge runs tests concurrently on a shared filesystem.
  function _readChain(
    string memory caseName,
    string memory extraLine
  ) private returns (Types.ChainConfig memory chainConfig) {
    string memory path = string.concat("out/governance/chain-", caseName, ".local.json");
    vm.createDir("out/governance", true);
    vm.writeFile(path, _chainJson(extraLine));
    chainConfig = ConfigLib.readChainByPath(path);
    vm.removeFile(path);
  }

  function _expectChainRevert(
    string memory caseName,
    string memory extraLine,
    string memory reasonFragment
  ) private {
    string memory path = string.concat("out/governance/chain-", caseName, ".local.json");
    vm.createDir("out/governance", true);
    vm.writeFile(path, _chainJson(extraLine));
    try this.callReadChain(path) {
      fail();
    } catch Error(string memory reason) {
      assertTrue(vm.contains(reason, reasonFragment), string.concat("reason names the problem: ", reason));
    }
    vm.removeFile(path);
  }

  // ---------------------------------------------------------------------------
  //  resolverSalt: the repo-wide operator file
  // ---------------------------------------------------------------------------
  function test_readResolverSaltByPath_readsTheSalt() public {
    string memory path = "out/governance/operator-salt-ok.local.json";
    vm.createDir("out/governance", true);
    vm.writeFile(
      path, '{"resolverSalt":"0x0000000000000000000000000000000000000000000000000000000000000001","versionTags":[]}'
    );
    assertEq(ConfigLib.readResolverSaltByPath(path), bytes32(uint256(1)), "salt read");
    vm.removeFile(path);
  }

  /// @dev A zero salt is the unfilled state; every unfilled fork would share an address.
  function test_readResolverSaltByPath_rejectsZero() public {
    string memory path = "out/governance/operator-salt-zero.local.json";
    vm.createDir("out/governance", true);
    vm.writeFile(
      path, '{"resolverSalt":"0x0000000000000000000000000000000000000000000000000000000000000000","versionTags":[]}'
    );
    try this.callReadResolverSalt(path) {
      fail();
    } catch Error(string memory reason) {
      assertTrue(vm.contains(reason, "resolverSalt in out/governance/operator-salt-zero.local.json is zero"), reason);
    }
    vm.removeFile(path);
  }

  /// @dev External wrapper: library internals inline, and the revert must happen in a CALL.
  function callReadResolverSalt(
    string calldata path
  ) external view returns (bytes32) {
    return ConfigLib.readResolverSaltByPath(path);
  }

  /// @dev External wrapper: library internals inline, and the revert must happen in a CALL.
  function callReadChain(
    string calldata path
  ) external view returns (Types.ChainConfig memory) {
    return ConfigLib.readChainByPath(path);
  }

  // ---------------------------------------------------------------------------
  //  chain-identity preflight (assertChain / assertChainMatches)
  // ---------------------------------------------------------------------------

  function test_assertChain_missingConfig_reverts() public {
    ChainAssertHarness h = new ChainAssertHarness();
    vm.expectRevert(bytes("ConfigLib: no chain config at config/chains/zz-no-such-chain.json"));
    h.assertChain("zz-no-such-chain");
  }

  /// @dev A file whose alias disagrees with its name is a config error, named as such.
  function test_assertChainMatches_aliasMismatch_reverts() public {
    ChainAssertHarness h = new ChainAssertHarness();
    try h.assertChainMatches(_chain("sepolia", 11155111), "base_sepolia") {
      fail();
    } catch Error(string memory reason) {
      assertTrue(vm.contains(reason, "declares alias 'sepolia'"), reason);
    }
  }

  function test_assertChainMatches_zeroChainId_reverts() public {
    ChainAssertHarness h = new ChainAssertHarness();
    vm.expectRevert(bytes("ConfigLib: config/chains/sepolia.json has no chainId"));
    h.assertChainMatches(_chain("sepolia", 0), "sepolia");
  }

  function test_assertChainMatches_connectedToConfiguredChain_passes() public {
    ChainAssertHarness h = new ChainAssertHarness();
    vm.chainId(11155111);
    h.assertChainMatches(_chain("sepolia", 11155111), "sepolia");
  }

  /// @dev The check this feature exists for: a valid config against the wrong RPC.
  ///      CREATE2 puts contracts at the SAME address per chain, so nothing else catches it.
  function test_assertChainMatches_wrongNetwork_reverts() public {
    ChainAssertHarness h = new ChainAssertHarness();
    vm.chainId(84532); // base_sepolia RPC behind a sepolia alias
    vm.expectRevert(bytes("ConfigLib: connected to chain 84532 but sepolia is chain 11155111"));
    h.assertChainMatches(_chain("sepolia", 11155111), "sepolia");
  }

  /// @dev Every script requires a live RPC, and without --rpc-url forge sits at 31337 —
  ///      so a real-chain config at 31337 fails with the missing-flag hint, not a skip.
  function test_assertChainMatches_withoutRpc_reverts() public {
    ChainAssertHarness h = new ChainAssertHarness();
    vm.expectRevert(bytes("ConfigLib: chainid is 31337 but sepolia is chain 11155111 - no --rpc-url passed?"));
    h.assertChainMatches(_chain("sepolia", 11155111), "sepolia");
  }

  /// @dev A config genuinely FOR 31337 (a local anvil chain) is not the skip case: it is
  ///      compared like any other chain, both when it matches and when the run is elsewhere.
  function test_assertChainMatches_localAnvilConfig_isStillCompared() public {
    ChainAssertHarness h = new ChainAssertHarness();
    h.assertChainMatches(_chain("localchain", 31337), "localchain"); // test EVM is 31337: a real match

    vm.chainId(11155111);
    vm.expectRevert(bytes("ConfigLib: connected to chain 11155111 but localchain is chain 31337"));
    h.assertChainMatches(_chain("localchain", 31337), "localchain");
  }

  function _chain(
    string memory aliasName,
    uint256 chainId
  ) private pure returns (Types.ChainConfig memory chainConfig) {
    chainConfig.aliasName = aliasName;
    chainConfig.chainId = chainId;
  }

  /// @dev The text after the last '/' in `path`.
  function _fileName(
    string memory path
  ) private pure returns (string memory) {
    string[] memory segments = vm.split(path, "/");
    return segments[segments.length - 1];
  }

  function _startsWith(
    string memory s,
    string memory prefix
  ) private pure returns (bool) {
    return vm.indexOf(s, prefix) == 0;
  }

  function _endsWith(
    string memory s,
    string memory suffix
  ) private pure returns (bool) {
    bytes memory b = bytes(s);
    bytes memory suf = bytes(suffix);
    if (suf.length > b.length) return false;
    for (uint256 i = 0; i < suf.length; ++i) {
      if (b[b.length - suf.length + i] != suf[i]) return false;
    }
    return true;
  }

  // ---------------------------------------------------------------------------
  //  lane selectors vs chain files: both ends, on every script-facing read
  // ---------------------------------------------------------------------------

  // Committed chain fixtures: config/chains/zz-scratch-lane-src.json (1001) and
  // config/chains/zz-scratch-lane-dest.json (1002).
  string internal constant LANE_SRC = "zz-scratch-lane-src";
  string internal constant LANE_DEST = "zz-scratch-lane-dest";

  function _selectorLaneJson(
    string memory name,
    string memory sourceAlias,
    string memory sourceSelector,
    string memory destAlias,
    string memory destSelector
  ) private pure returns (string memory) {
    return string.concat(
      '{"name":"',
      name,
      '","source":{"alias":"',
      sourceAlias,
      '","chainSelector":"',
      sourceSelector,
      '"},"dest":{"alias":"',
      destAlias,
      '","chainSelector":"',
      destSelector,
      '"},"versionTag":"0x00010001",',
      '"remoteChainConfig":{"router":"0x0000000000000000000000000000000000000000",',
      '"feeUSDCents":0,"gasForVerification":200000,"payloadSizeBytes":0},',
      '"allowlist":{"allowlistEnabled":false,"allowedSenders":[]}}'
    );
  }

  /// @dev Own fixture path per case: forge runs tests concurrently on a shared filesystem.
  function _writeSelectorLane(
    string memory caseName,
    string memory json
  ) private returns (string[] memory paths) {
    paths = new string[](1);
    paths[0] = string.concat("out/governance/lane-selectors-", caseName, ".local.json");
    vm.createDir("out/governance", true);
    vm.writeFile(paths[0], json);
  }

  function _expectLanesRevert(
    string memory caseName,
    string memory json,
    string memory expectedReason
  ) private {
    string[] memory paths = _writeSelectorLane(caseName, json);
    LaneReadHarness h = new LaneReadHarness();
    try h.readLanesByPaths(paths) {
      fail();
    } catch Error(string memory reason) {
      assertEq(reason, expectedReason, "reason");
    }
    vm.removeFile(paths[0]);
  }

  function test_readLanesByPaths_acceptsSelectorsMatchingChainFiles() public {
    string[] memory paths = _writeSelectorLane("match", _selectorLaneJson("match", LANE_SRC, "1001", LANE_DEST, "1002"));
    Types.LaneConfig[] memory lanes = new LaneReadHarness().readLanesByPaths(paths);
    assertEq(lanes.length, 1, "the lane loaded");
    assertEq(lanes[0].source.chainSelector, 1001, "source selector");
    assertEq(lanes[0].dest.chainSelector, 1002, "dest selector");
    vm.removeFile(paths[0]);
  }

  function test_readLanesByPaths_revertsOnSourceSelectorMismatch() public {
    _expectLanesRevert(
      "source-mismatch",
      _selectorLaneJson("source-mismatch", LANE_SRC, "1003", LANE_DEST, "1002"),
      "ConfigLib: lane source-mismatch source chainSelector does not match config/chains/zz-scratch-lane-src.json - the chain file is API-synced; fix the lane"
    );
  }

  function test_readLanesByPaths_revertsOnDestSelectorMismatch() public {
    _expectLanesRevert(
      "dest-mismatch",
      _selectorLaneJson("dest-mismatch", LANE_SRC, "1001", LANE_DEST, "1003"),
      "ConfigLib: lane dest-mismatch dest chainSelector does not match config/chains/zz-scratch-lane-dest.json - the chain file is API-synced; fix the lane"
    );
  }

  function test_readLanesByPaths_revertsWhenAChainFileIsMissing() public {
    _expectLanesRevert(
      "dest-missing",
      _selectorLaneJson("dest-missing", LANE_SRC, "1001", "zz-scratch-lane-nowhere", "1002"),
      "ConfigLib: lane dest-missing dest has no chain config at config/chains/zz-scratch-lane-nowhere.json"
    );
  }

  /// @dev Committed fixture config/operator/lanes/zz-scratch-lane-selector-mismatch.json:
  ///      its dest selector is not the one in its dest alias's chain file.
  function test_readLane_revertsOnSelectorMismatch() public {
    LaneReadHarness h = new LaneReadHarness();
    vm.expectRevert(
      bytes(
        "ConfigLib: lane zz-scratch-lane-selector-mismatch dest chainSelector does not match config/chains/zz-scratch-lane-dest.json - the chain file is API-synced; fix the lane"
      )
    );
    // the expected revert is the assertion; the call returns no value
    // forge-lint: disable-next-line(unused-return)
    h.readLane("zz-scratch-lane-selector-mismatch");
  }

  function test_readLaneUnchecked_loadsSelectorMismatch() public {
    Types.LaneConfig memory lane = new LaneReadHarness().readLaneUnchecked("zz-scratch-lane-selector-mismatch");
    assertEq(lane.dest.chainSelector, 9999, "the lane's own selector, not the chain file's");
  }
}
