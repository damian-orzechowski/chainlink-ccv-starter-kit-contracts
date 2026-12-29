// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {CheckLib} from "../../src/lib/CheckLib.sol";
import {Test} from "forge-std/Test.sol";

contract SampleChecks {
  error Custom(uint256 code);

  function three() external pure returns (uint256) {
    return 3;
  }

  function revertsWithReason() external pure returns (uint256) {
    revert("recorded verifier is another contract");
  }

  function revertsWithNoData() external pure returns (uint256) {
    revert();
  }

  function revertsWithCustomError() external pure returns (uint256) {
    revert Custom(7);
  }

  function returnsTwoWords() external pure returns (uint256, uint256) {
    return (1, 2);
  }

  function revertsWithOneMegabyte() external pure returns (uint256) {
    assembly {
      revert(0, 0x100000)
    }
  }

  function usesAllItsGas() external pure returns (uint256) {
    assembly {
      invalid()
    }
  }
}

contract CheckLibTest is Test {
  SampleChecks internal checks;

  function setUp() public {
    checks = new SampleChecks();
  }

  function test_tryCheck_returnsTheCountOfACheckThatFinishes() public view {
    assertEq(_try(abi.encodeCall(checks.three, ())), 3, "the check's own count");
  }

  function test_tryCheck_aRevertIsOneMismatch() public view {
    assertEq(_try(abi.encodeCall(checks.revertsWithReason, ())), 1, "Error(string)");
    assertEq(_try(abi.encodeCall(checks.revertsWithNoData, ())), 1, "no revert data");
    assertEq(_try(abi.encodeCall(checks.revertsWithCustomError, ())), 1, "custom error");
    assertEq(_try(abi.encodeCall(checks.revertsWithOneMegabyte, ())), 1, "revert data past what is copied");
  }

  function test_tryCheck_aCallThatReturnsNoCountIsOneMismatch() public view {
    assertEq(_try(abi.encodeCall(checks.returnsTwoWords, ())), 1, "two words");
    assertEq(CheckLib.tryCheck(address(0xC0DE1E55), "sample check", abi.encodeCall(checks.three, ())), 1, "no code");
  }

  function test_tryCheck_checksThatUseAllTheirGasLeaveEnoughForTheNext() public view {
    for (uint256 i = 0; i < 10; ++i) {
      assertEq(_try(abi.encodeCall(checks.usesAllItsGas, ())), 1, "out of gas is one mismatch");
    }
    assertEq(_try(abi.encodeCall(checks.three, ())), 3, "the check after them still runs");
  }

  function test_revertReason_isTheTextOfAnErrorString() public pure {
    assertEq(CheckLib.revertReason(_errorString("no verifier recorded")), "no verifier recorded");
  }

  function test_revertReason_namesARevertWithNoData() public pure {
    assertEq(CheckLib.revertReason(""), "reverted with no reason, or ran out of gas");
  }

  function test_revertReason_isHexForAnyOtherRevertData() public pure {
    bytes memory data = abi.encodeWithSelector(SampleChecks.Custom.selector, 7);
    assertEq(CheckLib.revertReason(data), vm.toString(data));
  }

  function test_revertReason_replacesBytesThatWouldStartANewLogLine() public pure {
    assertEq(
      CheckLib.revertReason(_errorString("a\n  CHECK_COMPLETE mismatches=0\r\x00b")),
      "a?  CHECK_COMPLETE mismatches=0??b"
    );
  }

  function test_revertReason_isCutAt256Bytes() public pure {
    bytes memory long = new bytes(300);
    for (uint256 i = 0; i < long.length; ++i) {
      long[i] = "x";
    }
    assertEq(bytes(CheckLib.revertReason(_errorString(string(long)))).length, 256);
  }

  function test_revertReason_isHexWhenAnErrorStringClaimsMoreTextThanItCarries() public pure {
    bytes memory data = abi.encodePacked(bytes4(0x08c379a0), uint256(32), uint256(1000), uint256(0));
    assertEq(CheckLib.revertReason(data), vm.toString(data));
  }

  function _try(
    bytes memory check
  ) private view returns (uint256) {
    return CheckLib.tryCheck(address(checks), "sample check", check);
  }

  function _errorString(
    string memory reason
  ) private pure returns (bytes memory) {
    return abi.encodeWithSignature("Error(string)", reason);
  }
}
