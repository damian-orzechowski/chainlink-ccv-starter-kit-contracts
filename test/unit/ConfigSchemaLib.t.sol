// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {BpsConfigLib} from "../../src/lib/BpsConfigLib.sol";
import {ConfigLib} from "../../src/lib/ConfigLib.sol";
import {ConfigSchemaLib} from "../../src/lib/ConfigSchemaLib.sol";
import {Test} from "forge-std/Test.sol";

/// @notice Every config file is held to its key set: a misspelt key and a value of the
///         wrong shape fail at load instead of reading as the key's default.
contract ConfigSchemaLibTest is Test {
  string internal constant A = "0x0000000000000000000000000000000000000011";
  string internal constant Z = "0x0000000000000000000000000000000000000000";
  string internal constant TOKEN = "0x00000000000000000000000000000000000000C1";
  string internal constant ADAPTER = "0x00000000000000000000000000000000000000D1";
  string internal constant ZERO_SALT = "0x0000000000000000000000000000000000000000000000000000000000000000";
  string internal constant ZERO_ROUTER = '"router":"0x0000000000000000000000000000000000000000",';

  enum Reader {
    Lane,
    LaneBps,
    Operator,
    Policies,
    Deployment,
    OperatorFile,
    Chain
  }

  // ===========================================================================
  //  shipped files
  // ===========================================================================

  function test_shippedTemplatesAndExamples_pass() public view {
    _passes(Reader.OperatorFile, "config/operator.example.json");
    _passes(Reader.Chain, "config/chains/_template.json");
    _passes(Reader.Operator, "config/operator/chains/_template.json");
    _passes(Reader.Operator, "config/operator/chains/sepolia.example.json");
    _passes(Reader.Lane, "config/operator/lanes/_template.json");
    _passes(Reader.Lane, "config/operator/lanes/sepolia-to-base_sepolia.example.json");
    _passes(Reader.Deployment, "config/deployments/_template.json");
  }

  function _passes(
    Reader reader,
    string memory path
  ) private view {
    string memory json = vm.readFile(path);
    if (reader == Reader.OperatorFile) ConfigSchemaLib.requireOperatorFile(json, path);
    if (reader == Reader.Chain) ConfigSchemaLib.requireChainFile(json, path);
    if (reader == Reader.Operator) ConfigSchemaLib.requireOperatorChainFile(json, path);
    if (reader == Reader.Lane) ConfigSchemaLib.requireLaneFile(json, path);
    if (reader == Reader.Deployment) ConfigSchemaLib.requireDeploymentFile(json, path);
  }

  function test_fullyKeyedFiles_load() public {
    _load(Reader.LaneBps, "lane-ok", _lane(ZERO_ROUTER, _bpsFee("bpsFeeConfig")));
    _load(Reader.Policies, "operator-ok", _operator(_policy("requireAllTokensPriced", "pricedTokens"), _adapters()));
    _load(
      Reader.Deployment,
      "record-ok",
      _record("contract", "{}", string.concat(',"batchPrecondition":{"address":"', Z, '","salt":"', ZERO_SALT, '"}'))
    );
  }

  // ===========================================================================
  //  a misspelt key
  // ===========================================================================

  function test_lane_rejectsAMisspeltRouter() public {
    _expectRevert(
      Reader.Lane,
      "router-typo",
      _lane('"routr":"0x0000000000000000000000000000000000000000",', ""),
      "has unknown key 'routr' at .remoteChainConfig"
    );
  }

  function test_lane_rejectsAMisspeltBpsFeeConfig() public {
    _expectRevert(
      Reader.LaneBps, "bps-typo", _lane(ZERO_ROUTER, _bpsFee("bpsFeeConfg")), "has unknown key 'bpsFeeConfg' at ."
    );
  }

  function test_operator_rejectsAMisspeltRequireAllTokensPriced() public {
    _expectRevert(
      Reader.Policies,
      "require-typo",
      _operator(_policy("requireAllTokensPrized", "pricedTokens"), ""),
      "has unknown key 'requireAllTokensPrized' at .verifiers[0]"
    );
  }

  function test_operator_rejectsAMisspeltPricedTokens() public {
    _expectRevert(
      Reader.Policies,
      "priced-typo",
      _operator(_policy("requireAllTokensPriced", "pricedToken"), ""),
      "has unknown key 'pricedToken' at .verifiers[0]"
    );
  }

  function test_operator_rejectsAMisspeltPriceAdapters() public {
    _expectRevert(
      Reader.Operator,
      "adapters-typo",
      _operator("", string.concat(',"priceAdapter":[', _adapter(), "]")),
      "has unknown key 'priceAdapter' at ."
    );
  }

  function test_record_rejectsAMisspeltContract() public {
    _expectRevert(
      Reader.Deployment, "contract-typo", _record("contarct", "{}", ""), "has unknown key 'contarct' at .verifiers[0]"
    );
  }

  function test_record_rejectsAKeyInResolverArgs() public {
    _expectRevert(
      Reader.Deployment,
      "resolver-args",
      _record("contract", '{"salt":"0x00"}', ""),
      "unknown key 'salt' at .resolver.args - it takes no keys"
    );
  }

  function test_operatorFile_rejectsAnUnknownKey() public {
    _expectRevert(
      Reader.OperatorFile,
      "operator-file-root",
      '{"resolverSalt":"0x0000000000000000000000000000000000000000000000000000000000000001","versionTag":[]}',
      "has unknown key 'versionTag' at ."
    );
    _expectRevert(
      Reader.OperatorFile,
      "operator-file-tag",
      '{"resolverSalt":"0x0000000000000000000000000000000000000000000000000000000000000001","versionTags":[{"tag":"0x00010001","note":"x"}]}',
      "has unknown key 'note' at .versionTags[0]"
    );
  }

  // ===========================================================================
  //  a value of the wrong shape
  // ===========================================================================

  function test_operator_rejectsPriceAdaptersThatAreNotAnArray() public {
    _expectRevert(Reader.Operator, "adapters-object", _operator("", ',"priceAdapters":{}'), ".priceAdapters in ");
    _expectRevert(Reader.Operator, "adapters-string", _operator("", ',"priceAdapters":"none"'), "must be an array");
    _expectRevert(
      Reader.Operator,
      "adapters-nested",
      _operator("", string.concat(',"priceAdapters":{"wsteth":[', _adapter(), "]}")),
      "must be an array"
    );
  }

  function test_operator_rejectsVerifiersThatAreNotAnArray() public {
    _expectRevert(
      Reader.Operator,
      "verifiers-object",
      string.concat('{"alias":"schema","verifiers":{},', _resolverAndFactory(), "}"),
      ".verifiers in "
    );
  }

  function test_operator_rejectsAVerifierEntryThatIsNotAnObject() public {
    _expectRevert(
      Reader.Operator,
      "verifier-scalar",
      string.concat('{"alias":"schema","verifiers":[5],', _resolverAndFactory(), "}"),
      ".verifiers[0] in "
    );
  }

  function test_operator_rejectsPricedTokensThatAreNotAnArray() public {
    _expectRevert(Reader.Policies, "priced-object", _operator(',"pricedTokens":{}', ""), "must be an array");
  }

  /// @dev A typed array parse reads the string "[]" as an empty array.
  function test_lane_rejectsAllowedSendersAsAString() public {
    string memory json = string.concat(
      '{"name":"schema","source":{"alias":"src","chainSelector":"1"},"dest":{"alias":"dst","chainSelector":"2"},',
      '"versionTag":"0x00010001","remoteChainConfig":{',
      ZERO_ROUTER,
      '"feeUSDCents":0,"gasForVerification":200000,"payloadSizeBytes":0},',
      '"allowlist":{"allowlistEnabled":false,"allowedSenders":"[]"}}'
    );
    _expectRevert(Reader.Lane, "senders-string", json, ".allowlist.allowedSenders in ");
  }

  function test_chain_rejectsFeeTokensAsAString() public {
    _expectRevert(
      Reader.Chain,
      "fee-tokens-string",
      '{"alias":"schema","chainId":31337,"chainSelector":"1","router":"0x0000000000000000000000000000000000000000","rmn":"0x0000000000000000000000000000000000000000","feeTokens":"[]","explorerAddressPath":""}',
      ".feeTokens in "
    );
  }

  // ===========================================================================
  //  harness
  // ===========================================================================

  function load(
    Reader reader,
    string calldata path
  ) external view {
    if (reader == Reader.Lane) ConfigLib.readLaneByPath(path);
    if (reader == Reader.LaneBps) BpsConfigLib.readLaneBpsFeeByPath(path);
    if (reader == Reader.Operator) ConfigLib.readOperatorByPath(path);
    if (reader == Reader.Policies) BpsConfigLib.readVerifierPoliciesByPath(path);
    if (reader == Reader.Deployment) ConfigLib.readDeploymentByPath(path);
    if (reader == Reader.OperatorFile) ConfigLib.readResolverSaltByPath(path);
    if (reader == Reader.Chain) ConfigLib.readChainByPath(path);
  }

  function _path(
    string memory caseName
  ) private pure returns (string memory) {
    return string.concat("out/governance/zz-scratch-schema-", caseName, ".json");
  }

  function _load(
    Reader reader,
    string memory caseName,
    string memory json
  ) private {
    string memory path = _path(caseName);
    vm.createDir("out/governance", true);
    vm.writeFile(path, json);
    this.load(reader, path);
    vm.removeFile(path);
  }

  function _expectRevert(
    Reader reader,
    string memory caseName,
    string memory json,
    string memory reasonFragment
  ) private {
    string memory path = _path(caseName);
    vm.createDir("out/governance", true);
    vm.writeFile(path, json);
    try this.load(reader, path) {
      fail();
    } catch Error(string memory reason) {
      assertTrue(vm.contains(reason, reasonFragment), string.concat("reason names the problem: ", reason));
    }
    vm.removeFile(path);
  }

  function _lane(
    string memory routerKey,
    string memory extra
  ) private pure returns (string memory) {
    return string.concat(
      '{"name":"schema","source":{"alias":"src","chainSelector":"1"},"dest":{"alias":"dst","chainSelector":"2"},',
      '"versionTag":"0x00010001","remoteChainConfig":{',
      routerKey,
      '"feeUSDCents":0,"gasForVerification":200000,"payloadSizeBytes":0},',
      '"allowlist":{"allowlistEnabled":false,"allowedSenders":[]}',
      extra,
      "}"
    );
  }

  function _bpsFee(
    string memory key
  ) private pure returns (string memory) {
    return string.concat(',"', key, '":{"enabled":true,"feeBps":5,"minFeeUSDCents":50,"capUSDCents":5000}');
  }

  function _operator(
    string memory verifierExtra,
    string memory tail
  ) private pure returns (string memory) {
    return string.concat(
      '{"alias":"schema","verifiers":[{"versionTag":"0x00010001","allowedFinality":{},"storageLocations":[],',
      '"signatureConfig":{"threshold":0,"signers":[]},"roles":{"owner":"',
      A,
      '","storageLocationsAdmin":"',
      A,
      '","allowlistAdmin":"',
      A,
      '","feeAggregator":"',
      A,
      '"}',
      verifierExtra,
      "}],",
      _resolverAndFactory(),
      tail,
      "}"
    );
  }

  function _resolverAndFactory() private pure returns (string memory) {
    return string.concat(
      '"resolver":{"roles":{"owner":"',
      A,
      '","feeAggregator":"',
      A,
      '"}},"factory":{"roles":{"owner":"',
      A,
      '","allowlist":[]}}'
    );
  }

  function _policy(
    string memory requireKey,
    string memory pricedKey
  ) private pure returns (string memory) {
    return
      string.concat(',"', requireKey, '":true,"', pricedKey, '":[{"token":"', TOKEN, '","adapter":"', ADAPTER, '"}]');
  }

  function _adapter() private pure returns (string memory) {
    return string.concat(
      '{"contract":"WstETHUSDPriceAdapter","token":"',
      TOKEN,
      '","usdFeed":"0x00000000000000000000000000000000000000C2","usdMaxStaleness":90000}'
    );
  }

  function _adapters() private pure returns (string memory) {
    return string.concat(',"priceAdapters":[', _adapter(), "]");
  }

  function _record(
    string memory contractKey,
    string memory resolverArgs,
    string memory tail
  ) private pure returns (string memory) {
    return string.concat(
      string.concat(
        '{"alias":"schema","factory":{"address":"',
        Z,
        '","deployer":"',
        Z,
        '","args":{"allowList":[]},"encodedArgs":"0x"},"resolver":{"address":"',
        Z,
        '","salt":"',
        ZERO_SALT,
        '","args":',
        resolverArgs,
        ',"encodedArgs":"0x"},'
      ),
      string.concat(
        '"verifiers":[{"versionTag":"0x00010001","address":"',
        A,
        '","',
        contractKey,
        '":"BpsFeeCommitteeVerifier","args":{"feeAggregator":"',
        A,
        '","allowlistAdmin":"',
        A,
        '","storageLocations":[],"rmn":"',
        A,
        '"},"encodedArgs":"0x"}],"priceAdapters":[]'
      ),
      tail,
      "}"
    );
  }
}
