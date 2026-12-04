// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// The few Foundry cheatcodes the tests use, declared here so the tests need no forge-std install.
interface Vm {
    function prank(address sender) external;
    function expectRevert(bytes calldata revertData) external;
}

abstract contract DevTest {
    Vm internal constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));
}
