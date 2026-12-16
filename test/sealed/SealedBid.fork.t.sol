// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {SealedBidLauncher, SealedBidConfig} from "src/sealed/SealedBidLauncher.sol";
import {SealedBidLauncherFactory} from "src/sealed/SealedBidLauncherFactory.sol";
import {ForkBase} from "test/ForkBase.sol";

/// @notice The whole sealed-bid round against the live Portal: factory opened, launcher created through the
///         Portal, commit, reveal, settle, launch, claim.
abstract contract SealedBidFork is ForkBase {
    function _cfg(bytes32 seed) internal returns (SealedBidConfig memory c) {
        c.name = "Sealed Bid";
        c.symbol = "SEALX";
        c.meta = "bafkreig4y5nwb4izyilbbmiydumvkld446d4k7j4ohg3x3q2lfel3fo4yq";
        c.salt = _mineSalt(seed);
        c.minRaise = 10 ether;
        c.commitDuration = 1 hours;
        c.revealDuration = 1 hours;
        c.maxPerBidder = 10 ether;
    }

    function _commitAs(SealedBidLauncher L, address who, uint256 price, bytes32 nonce, uint256 dep) internal {
        vm.deal(who, 100 ether);
        vm.prank(who);
        L.commit{value: dep}(keccak256(abi.encode(price, nonce, who)));
    }

    function test_sealedBid_fullJourney() public {
        SealedBidLauncherFactory factory = new SealedBidLauncherFactory(portalAddr, guardian);
        _openLauncherFactory(address(factory));

        SealedBidConfig memory c = _cfg("sealed-journey");
        address launcherAddr = _newLauncher(address(factory), abi.encode(c));
        SealedBidLauncher L = SealedBidLauncher(payable(launcherAddr));

        assertEq(portal.getLauncher(launcherAddr).launcherFactory, address(factory), "Portal recorded the launcher");
        assertEq(L.creator(), creator, "creator is the wallet that called the Portal");

        _commitAs(L, alice, 3e13, keccak256("a"), 6 ether);
        _commitAs(L, bob, 2e13, keccak256("b"), 6 ether);
        _commitAs(L, creator, 1e13, keccak256("c"), 6 ether);
        assertEq(L.bidderCount(), 3);

        vm.warp(block.timestamp + 1 hours + 1);
        vm.prank(alice);
        L.reveal(3e13, keccak256("a"));
        vm.prank(bob);
        L.reveal(2e13, keccak256("b"));
        vm.prank(creator);
        L.reveal(1e13, keccak256("c"));

        vm.warp(block.timestamp + 1 hours + 1);
        L.settle();
        assertFalse(L.failed(), "the set closed");
        assertEq(L.clearingPrice(), 2e13, "uniform price is the marginal bid");
        assertEq(L.raised(), 10 ether, "raise = clearing price times the distributed supply");

        L.launch();
        address token = L.token();
        assertTrue(token.code.length > 0, "token deployed on the real Portal");
        assertEq(uint16(uint160(token)), 0x7777, "vanity suffix");
        assertTrue(L.pool() != address(0), "pool recorded");

        vm.prank(alice);
        L.claim();
        assertEq(L.claimed(alice), 250_000 ether, "alice: 0.6 of 1.2 winning deposit, half the supply");

        uint256 before = creator.balance;
        vm.prank(creator);
        L.refund();
        assertEq(creator.balance - before, 6 ether, "loser refunded in full");
    }
}
