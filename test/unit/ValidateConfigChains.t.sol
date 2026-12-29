// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ConfigLoader} from "../../script/governance/ValidateConfig.s.sol";
import {Types} from "../../src/lib/Types.sol";
import {Test} from "forge-std/Test.sol";

/// @notice ValidateConfig's zero router / rmn / fee token check on a chain file, through the loader seam.
contract ValidateConfigChainsTest is Test {
  ConfigLoader internal loader;

  function setUp() public {
    loader = new ConfigLoader();
  }

  function test_bothSet_noFinding() public view {
    Types.ChainConfig memory chainConfig;
    chainConfig.router = address(1);
    chainConfig.rmn = address(2);
    assertEq(loader.zeroCoreAddresses(chainConfig), "", "no finding");
  }

  function test_flagsZeroRouter() public view {
    Types.ChainConfig memory chainConfig;
    chainConfig.rmn = address(2);
    assertEq(loader.zeroCoreAddresses(chainConfig), "router", "router flagged");
  }

  function test_flagsZeroRmn() public view {
    Types.ChainConfig memory chainConfig;
    chainConfig.router = address(1);
    assertEq(loader.zeroCoreAddresses(chainConfig), "rmn", "rmn flagged");
  }

  function test_flagsBoth() public view {
    Types.ChainConfig memory chainConfig;
    assertEq(loader.zeroCoreAddresses(chainConfig), "router, rmn", "both flagged, in order");
  }

  function test_flagsZeroFeeTokenByIndex() public view {
    Types.ChainConfig memory chainConfig;
    chainConfig.router = address(1);
    chainConfig.rmn = address(2);
    chainConfig.feeTokens = new address[](2);
    chainConfig.feeTokens[0] = address(3);
    assertEq(loader.zeroCoreAddresses(chainConfig), "feeTokens[1]", "zero entry flagged by index");
  }
}
