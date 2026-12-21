// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ValidateConfig} from "../../script/governance/ValidateConfig.s.sol";
import {Test} from "forge-std/Test.sol";

/// @notice ValidateConfig's operator-file check on a file whose verifier entry has a zero
///         feeAggregator, through `checkOperator`, with ALLOW_ZERO_FEE_AGGREGATOR on and off.
/// @dev A fresh script per test: failures accumulate on the instance. Every fixture is its
///      own file under out/governance/, named after the alias it declares.
contract ValidateConfigFeeAggregatorWaiverTest is Test {
  string internal constant ALIAS_PREFIX = "zz-scratch-fee-agg-waiver-";
  string internal constant ZERO = "0x0000000000000000000000000000000000000000";
  string internal constant RESOLVER_FEE_AGGREGATOR = "0x2000000000000000000000000000000000000005";
  /// @dev No deployment record exists for a fixture alias, so no record lists this adapter.
  string internal constant UNRECORDED_PRICED_TOKENS =
    ',"pricedTokens":[{"token":"0x0000000000000000000000000000000000007001","adapter":"0x000000000000000000000000000000000000A001"}]';

  ValidateConfig internal validator;

  function setUp() public {
    vm.createDir("out/governance", true);
    validator = new ValidateConfig();
  }

  function test_waiverOn_unrecordedAdapterFails() public {
    string[] memory paths = _write("unrecorded-adapter", UNRECORDED_PRICED_TOKENS);
    vm.expectRevert(abi.encodeWithSelector(ValidateConfig.ValidationFailed.selector, 1));
    validator.checkOperator(paths, true);
    vm.removeFile(paths[0]);
  }

  function test_waiverOn_fileWithoutBpsSettingsPasses() public {
    string[] memory paths = _write("no-bps-settings", "");
    validator.checkOperator(paths, true);
    vm.removeFile(paths[0]);
  }

  function test_waiverOff_zeroFeeAggregatorFails() public {
    string[] memory paths = _write("waiver-off", "");
    vm.expectRevert(abi.encodeWithSelector(ValidateConfig.ValidationFailed.selector, 1));
    validator.checkOperator(paths, false);
    vm.removeFile(paths[0]);
  }

  /// @dev An operator file with one verifier entry whose feeAggregator is zero.
  ///      `pricedTokens` is appended to that entry: a `,"pricedTokens":[...]` fragment, or
  ///      empty for none.
  function _write(
    string memory caseName,
    string memory pricedTokens
  ) private returns (string[] memory paths) {
    string memory aliasName = string.concat(ALIAS_PREFIX, caseName);
    paths = new string[](1);
    paths[0] = string.concat("out/governance/", aliasName, ".json");
    vm.writeFile(
      paths[0],
      string.concat(
        '{"alias":"',
        aliasName,
        '","verifiers":[{"versionTag":"0x00010001","allowedFinality":{},"storageLocations":[],',
        '"signatureConfig":{"threshold":0,"signers":[]},',
        '"roles":{"owner":"',
        ZERO,
        '","storageLocationsAdmin":"',
        ZERO,
        '","allowlistAdmin":"',
        ZERO,
        '","feeAggregator":"',
        ZERO,
        '"}',
        pricedTokens,
        '}],"resolver":{"roles":{"owner":"',
        ZERO,
        '","feeAggregator":"',
        RESOLVER_FEE_AGGREGATOR,
        '"}},"factory":{"roles":{"owner":"',
        ZERO,
        '","allowlist":[]}}}'
      )
    );
  }
}
