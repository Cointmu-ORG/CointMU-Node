// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {DevTest} from "./Vm.sol";
import {DevToken} from "../src/DevToken.sol";

contract DevTokenTest is DevTest {
    DevToken token;
    address constant ALICE = address(0xA11CE);
    address constant BOB = address(0xB0B);

    function setUp() public {
        token = new DevToken();
        token.mint(ALICE, 100 ether);
    }

    function test_metadata() public view {
        assert(keccak256(bytes(token.symbol())) == keccak256("CMUT"));
        assert(token.decimals() == 18);
        assert(token.totalSupply() == 100 ether);
    }

    function test_transferMovesBalance() public {
        vm.prank(ALICE);
        assert(token.transfer(BOB, 40 ether));
        assert(token.balanceOf(ALICE) == 60 ether);
        assert(token.balanceOf(BOB) == 40 ether);
    }

    function test_transferOverBalanceReverts() public {
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(DevToken.InsufficientBalance.selector));
        token.transfer(BOB, 101 ether);
    }

    function test_transferFromUsesAllowance() public {
        vm.prank(ALICE);
        token.approve(BOB, 10 ether);
        vm.prank(BOB);
        token.transferFrom(ALICE, BOB, 10 ether);
        assert(token.allowance(ALICE, BOB) == 0);
        vm.prank(BOB);
        vm.expectRevert(abi.encodeWithSelector(DevToken.InsufficientAllowance.selector));
        token.transferFrom(ALICE, BOB, 1);
    }

    function test_mintOnlyOwner() public {
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(DevToken.NotOwner.selector));
        token.mint(ALICE, 1);
    }
}
