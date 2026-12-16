// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {BatchPrecondition} from "../../src/safe/BatchPrecondition.sol";
import {Test} from "forge-std/Test.sol";

contract ValueHolder {
  uint256 internal _value;

  function set(
    uint256 v
  ) external {
    _value = v;
  }

  function value() external view returns (uint256) {
    return _value;
  }

  function broken() external pure returns (uint256) {
    revert("broken");
  }
}

contract BatchPreconditionTest is Test {
  BatchPrecondition internal precondition;
  ValueHolder internal holder;

  function setUp() public {
    precondition = new BatchPrecondition();
    holder = new ValueHolder();
    holder.set(7);
  }

  function _readCall() internal pure returns (bytes memory) {
    return abi.encodeCall(ValueHolder.value, ());
  }

  function test_passesWhileTheStateIsUnchanged() public view {
    precondition.requireUnchanged(address(holder), _readCall(), keccak256(abi.encode(uint256(7))));
  }

  function test_revertsOnceTheStateChanged() public {
    bytes32 pinned = keccak256(abi.encode(uint256(7)));
    holder.set(8);
    vm.expectRevert(
      abi.encodeWithSelector(
        BatchPrecondition.StateChanged.selector, address(holder), _readCall(), pinned, keccak256(abi.encode(uint256(8)))
      )
    );
    precondition.requireUnchanged(address(holder), _readCall(), pinned);
  }

  function test_revertsWhenTheReadFails() public {
    bytes memory readCall = abi.encodeCall(ValueHolder.broken, ());
    vm.expectRevert(abi.encodeWithSelector(BatchPrecondition.ReadFailed.selector, address(holder), readCall));
    precondition.requireUnchanged(address(holder), readCall, bytes32(0));
  }

  function test_cannotWrite() public {
    // STATICCALL: a read call that writes fails instead of changing state.
    bytes memory writeCall = abi.encodeCall(ValueHolder.set, (9));
    vm.expectRevert(abi.encodeWithSelector(BatchPrecondition.ReadFailed.selector, address(holder), writeCall));
    precondition.requireUnchanged(address(holder), writeCall, keccak256(""));
    assertEq(holder.value(), 7, "unchanged");
  }
}
