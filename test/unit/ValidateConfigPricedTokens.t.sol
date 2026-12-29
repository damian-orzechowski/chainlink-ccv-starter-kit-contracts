// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {BpsConfigLoader} from "../../script/governance/ValidateConfig.s.sol";
import {Types} from "../../src/lib/Types.sol";
import {Test} from "forge-std/Test.sol";

/// @notice ValidateConfig's check that every `pricedTokens` adapter address is in the
///         deployment record for the same token, through the same loader seam the script uses.
///         `run()` itself reads only real-named files under config/, which a hermetic
///         test must not write, so the check is exercised here.
/// @dev Forge runs tests concurrently against one filesystem, so every fixture is its own
///      path under out/governance/; the trailing removeFile is courtesy only.
contract ValidateConfigPricedTokensTest is Test {
  string internal constant DIR = "out/governance/";
  string internal constant ALIAS = "zz-scratch-priced-tokens";
  bytes4 internal constant TAG = 0x00010001; // catalogued in config/operator.example.json
  address internal constant TOKEN = address(0x7001);
  address internal constant OTHER_TOKEN = address(0x7002);
  address internal constant OLDER_ADAPTER = address(0xA001);
  address internal constant NEWER_ADAPTER = address(0xA002);
  address internal constant OTHER_TOKEN_ADAPTER = address(0xA003);
  address internal constant UNRECORDED_ADAPTER = address(0xA004);

  BpsConfigLoader internal loader;

  function setUp() public {
    vm.createDir("out/governance", true);
    loader = new BpsConfigLoader();
  }

  function test_passesTheNewestAdapterRecordedForTheToken() public {
    string memory path = _writeOperator("newest", TOKEN, NEWER_ADAPTER);
    loader.checkOperatorAgainst(path, _record());
    vm.removeFile(path);
  }

  function test_passesAnOlderAdapterRecordedForTheToken() public {
    string memory path = _writeOperator("older", TOKEN, OLDER_ADAPTER);
    loader.checkOperatorAgainst(path, _record());
    vm.removeFile(path);
  }

  function test_failsAnUnrecordedAdapter() public {
    string memory path = _writeOperator("unrecorded", TOKEN, UNRECORDED_ADAPTER);
    vm.expectRevert(bytes(_notRecorded(UNRECORDED_ADAPTER, TOKEN)));
    loader.checkOperatorAgainst(path, _record());
    vm.removeFile(path);
  }

  function test_failsAnAdapterRecordedForAnotherToken() public {
    string memory path = _writeOperator("other-token", TOKEN, OTHER_TOKEN_ADAPTER);
    vm.expectRevert(bytes(_notRecorded(OTHER_TOKEN_ADAPTER, TOKEN)));
    loader.checkOperatorAgainst(path, _record());
    vm.removeFile(path);
  }

  /// @dev No config/deployments/<alias>.json for this alias: the record read is empty.
  function test_failsWhenTheChainHasNoRecordYet() public {
    string memory path = _writeOperator("no-record", TOKEN, NEWER_ADAPTER);
    vm.expectRevert(bytes(_notRecorded(NEWER_ADAPTER, TOKEN)));
    loader.checkOperator(path, ALIAS);
    vm.removeFile(path);
  }

  function test_passesAnOperatorFileWithoutPricedTokensAndNoRecord() public view {
    loader.checkOperator("config/operator/chains/sepolia.example.json", ALIAS);
  }

  /// @dev The example file declares neither bps key, so the malformed record is not read.
  function test_doesNotReadTheRecordWithoutBpsSettings() public {
    string memory malformedAlias = string.concat(ALIAS, "-malformed");
    string memory recordPath = string.concat("config/deployments/", malformedAlias, ".json");
    vm.writeFile(recordPath, string.concat('{"alias":"', malformedAlias, '"}'));
    loader.checkOperator("config/operator/chains/sepolia.example.json", malformedAlias);
    vm.removeFile(recordPath);
  }

  // ===========================================================================
  //  helpers
  // ===========================================================================

  /// @dev A bps verifier for TAG, two adapters for TOKEN (older first) and one for OTHER_TOKEN.
  function _record() internal pure returns (Types.Deployment memory deployment) {
    deployment.aliasName = ALIAS;
    deployment.verifiers = new Types.VerifierDeployment[](1);
    deployment.verifiers[0].versionTag = TAG;
    deployment.verifiers[0].addr = address(0xB0);
    deployment.verifiers[0].contractName = "BpsFeeCommitteeVerifier";
    deployment.priceAdapters = new Types.PriceAdapterDeployment[](3);
    deployment.priceAdapters[0].addr = OLDER_ADAPTER;
    deployment.priceAdapters[0].args.token = TOKEN;
    deployment.priceAdapters[1].addr = OTHER_TOKEN_ADAPTER;
    deployment.priceAdapters[1].args.token = OTHER_TOKEN;
    deployment.priceAdapters[2].addr = NEWER_ADAPTER;
    deployment.priceAdapters[2].args.token = TOKEN;
  }

  function _notRecorded(
    address adapter,
    address token
  ) internal pure returns (string memory) {
    return string.concat(
      "BpsConfigLib: pricedTokens adapter ",
      vm.toString(adapter),
      " is not recorded for token ",
      vm.toString(token),
      " in config/deployments/zz-scratch-priced-tokens.json priceAdapters[] - list an adapter make deploy-price-adapter recorded for that token"
    );
  }

  /// @dev An operator file whose one verifier entry (TAG) lists { token, adapter }.
  function _writeOperator(
    string memory name,
    address token,
    address adapter
  ) internal returns (string memory path) {
    string memory zero = "0x0000000000000000000000000000000000000000";
    path = string.concat(DIR, ALIAS, "-", name, ".json");
    vm.writeFile(
      path,
      string.concat(
        '{"alias":"',
        ALIAS,
        '","verifiers":[{"versionTag":"0x00010001","allowedFinality":{},"storageLocations":[],',
        '"signatureConfig":{"threshold":0,"signers":[]},',
        '"roles":{"owner":"',
        zero,
        '","storageLocationsAdmin":"',
        zero,
        '","allowlistAdmin":"',
        zero,
        '","feeAggregator":"',
        zero,
        '"},"pricedTokens":[{"token":"',
        vm.toString(token),
        '","adapter":"',
        vm.toString(adapter),
        '"}]}],"resolver":{"roles":{"owner":"',
        zero,
        '","feeAggregator":"',
        zero,
        '"}},"factory":{"roles":{"owner":"',
        zero,
        '","allowlist":[]}}}'
      )
    );
  }
}
