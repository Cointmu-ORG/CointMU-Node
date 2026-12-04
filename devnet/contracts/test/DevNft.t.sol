// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {DevTest} from "./Vm.sol";
import {DevNft} from "../src/DevNft.sol";

contract DevNftTest is DevTest {
    DevNft nft;
    address constant ALICE = address(0xA11CE);
    address constant BOB = address(0xB0B);

    function setUp() public {
        nft = new DevNft();
    }

    function test_mintAssignsSequentialIds() public {
        assert(nft.mint(ALICE) == 1);
        assert(nft.mint(BOB) == 2);
        assert(nft.ownerOf(1) == ALICE);
        assert(nft.balanceOf(ALICE) == 1);
    }

    function test_ownerTransfers() public {
        nft.mint(ALICE);
        vm.prank(ALICE);
        nft.transferFrom(ALICE, BOB, 1);
        assert(nft.ownerOf(1) == BOB);
        assert(nft.balanceOf(ALICE) == 0);
        assert(nft.balanceOf(BOB) == 1);
    }

    function test_nonOwnerTransferReverts() public {
        nft.mint(ALICE);
        vm.prank(BOB);
        vm.expectRevert(abi.encodeWithSelector(DevNft.NotAuthorized.selector));
        nft.transferFrom(ALICE, BOB, 1);
    }

    function test_approvedOperatorTransfers() public {
        nft.mint(ALICE);
        vm.prank(ALICE);
        nft.setApprovalForAll(BOB, true);
        vm.prank(BOB);
        nft.safeTransferFrom(ALICE, BOB, 1);
        assert(nft.ownerOf(1) == BOB);
    }

    function test_mintOnlyOwner() public {
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(DevNft.NotOwner.selector));
        nft.mint(ALICE);
    }

    function test_supportsInterfaces() public view {
        assert(nft.supportsInterface(0x80ac58cd)); // ERC-721
        assert(nft.supportsInterface(0x5b5e139f)); // ERC-721 Metadata
        assert(nft.supportsInterface(0x01ffc9a7)); // ERC-165
        assert(!nft.supportsInterface(0xffffffff));
    }

    function test_tokenUriIsDataJson() public {
        nft.mint(ALICE);
        bytes memory uri = bytes(nft.tokenURI(1));
        bytes memory prefix = bytes("data:application/json,");
        for (uint256 i = 0; i < prefix.length; i++) {
            assert(uri[i] == prefix[i]);
        }
    }
}
