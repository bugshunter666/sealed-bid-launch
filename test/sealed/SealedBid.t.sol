// SPDX-License-Identifier: MIT
pragma solidity ^0.8.13;

import {Test} from "forge-std/Test.sol";
import {LibClone} from "solady/utils/LibClone.sol";
import {IPortal, IPortalTypes} from "src/flap/IPortal.sol";
import {Distribution} from "src/flap/Distribution.sol";
import {IStrategy} from "src/flap/IStrategy.sol";
import {SealedBidLauncher, SealedBidConfig} from "src/sealed/SealedBidLauncher.sol";

contract MockToken {
    string public name = "Sealed";
    string public symbol = "SLD";
    uint8 public decimals = 18;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address to, uint256 a) external {
        balanceOf[to] += a;
    }

    function approve(address s, uint256 a) external returns (bool) {
        allowance[msg.sender][s] = a;
        return true;
    }

    function transfer(address to, uint256 a) external returns (bool) {
        balanceOf[msg.sender] -= a;
        balanceOf[to] += a;
        return true;
    }

    function transferFrom(address f, address to, uint256 a) external returns (bool) {
        allowance[f][msg.sender] -= a;
        balanceOf[f] -= a;
        balanceOf[to] += a;
        return true;
    }
}

contract MockPortal {
    MockToken public token = new MockToken();
    uint256 public lastPoolQuote;
    uint256 public lastPoolToken;
    address public lastStrategy;

    function SALT_LOCK_FEE() external pure returns (uint256) {
        return 0;
    }

    function lockSalt(bytes32, uint8) external payable {}

    function launchTaxTokenV2(
        IPortalTypes.CreateTaxTokenParams calldata p,
        Distribution calldata d,
        IPortalTypes.CreatorBuyParams calldata
    ) external payable returns (address, address) {
        require(msg.value == p.poolQuote, "poolQuote mismatch");
        lastPoolQuote = p.poolQuote;
        lastPoolToken = p.poolToken;
        lastStrategy = d.strategy;
        if (d.amount > 0) {
            token.mint(address(this), d.amount);
            token.approve(d.strategy, d.amount);
            IStrategy(d.strategy).initializeDistribution(address(token), d.amount, "", bytes32(0));
        }
        return (address(token), address(0xBEEF));
    }
}

contract SealedBidTest is Test {
    MockPortal portal;
    SealedBidLauncher launcher;

    address creator = address(0xC0FFEE);
    address alice = address(0xA11CE);
    address bob = address(0xB0B);
    address carol = address(0xCA201);

    uint256 constant DISTRIBUTED = 500_000 ether;

    function setUp() public {
        portal = new MockPortal();
        address impl = address(new SealedBidLauncher());
        address proxy = LibClone.deployERC1967(impl);
        launcher = SealedBidLauncher(payable(proxy));

        SealedBidConfig memory c = SealedBidConfig({
            name: "Sealed",
            symbol: "SLD",
            meta: "ipfs://meta",
            salt: bytes32(uint256(0x7777)),
            minRaise: 1 ether,
            commitDuration: 1 hours,
            revealDuration: 1 hours,
            maxPerBidder: 5 ether
        });
        launcher.initialize(address(portal), creator, c);

        vm.deal(alice, 100 ether);
        vm.deal(bob, 100 ether);
        vm.deal(carol, 100 ether);
    }

    function _commit(address who, uint256 price, bytes32 nonce, uint256 dep) internal {
        // Hash off-chain: calling commitmentFor here would consume the prank and the commit would
        // arrive from the test contract instead of the bidder.
        bytes32 h = keccak256(abi.encode(price, nonce, who));
        assertEq(h, launcher.commitmentFor(who, price, nonce), "hash mismatch");
        vm.prank(who);
        launcher.commit{value: dep}(h);
    }

    function _reveal(address who, uint256 price, bytes32 nonce) internal {
        vm.prank(who);
        launcher.reveal(price, nonce);
    }

    // ── the headline case, with the numbers the demo prints ────────────────
    function test_uniform_clearing_price() public {
        _commit(alice, 3e12, keccak256("a"), 0.6 ether);
        _commit(bob, 2e12, keccak256("b"), 0.6 ether);
        _commit(carol, 1e12, keccak256("c"), 0.6 ether);

        vm.warp(block.timestamp + 1 hours + 1);
        _reveal(alice, 3e12, keccak256("a"));
        _reveal(bob, 2e12, keccak256("b"));
        _reveal(carol, 1e12, keccak256("c"));

        vm.warp(block.timestamp + 1 hours + 1);
        launcher.settle();

        assertFalse(launcher.failed());
        // The set closes at bob's bid: 1.2 BNB of demand at 2e12 covers 500k tokens at 2e12.
        assertEq(launcher.clearingPrice(), 2e12, "clearing price is the marginal bid");
        assertEq(launcher.raised(), 1 ether, "raise = clearingPrice * 500k tokens");
        assertTrue(launcher.isWinner(alice));
        assertTrue(launcher.isWinner(bob));
        assertFalse(launcher.isWinner(carol));

        launcher.launch();
        assertEq(portal.lastPoolQuote(), 1 ether);
        assertEq(portal.lastPoolToken(), 500_000 ether);

        // Alice bid 3e12 but pays 2e12: same price as bob, and she gets her change back.
        uint256 before = alice.balance;
        vm.prank(alice);
        launcher.claim();
        assertEq(launcher.claimed(alice), 250_000 ether);
        assertEq(alice.balance - before, 0.1 ether, "0.6 in, 0.5 spent, 0.1 change");

        vm.prank(bob);
        launcher.claim();
        assertEq(launcher.claimed(bob), 250_000 ether);

        // Carol lost and gets every wei back.
        uint256 cBefore = carol.balance;
        vm.prank(carol);
        launcher.refund();
        assertEq(carol.balance - cBefore, 0.6 ether);
    }

    function test_commit_twice_reverts() public {
        _commit(alice, 3e12, keccak256("a"), 0.6 ether);
        vm.prank(alice);
        vm.expectRevert(SealedBidLauncher.AlreadyCommitted.selector);
        launcher.commit{value: 0.6 ether}(keccak256(abi.encode(uint256(2e12), keccak256("a2"), alice)));
    }

    function test_commit_above_cap_reverts() public {
        vm.prank(alice);
        vm.expectRevert(SealedBidLauncher.DepositAboveCap.selector);
        launcher.commit{value: 6 ether}(keccak256(abi.encode(uint256(3e12), keccak256("a"), alice)));
    }

    function test_reveal_before_window_reverts() public {
        _commit(alice, 3e12, keccak256("a"), 0.6 ether);
        vm.prank(alice);
        vm.expectRevert(SealedBidLauncher.RevealNotOpen.selector);
        launcher.reveal(3e12, keccak256("a"));
    }

    function test_reveal_after_window_reverts() public {
        _commit(alice, 3e12, keccak256("a"), 0.6 ether);
        vm.warp(block.timestamp + 2 hours + 2);
        vm.prank(alice);
        vm.expectRevert(SealedBidLauncher.RevealClosed.selector);
        launcher.reveal(3e12, keccak256("a"));
    }

    function test_wrong_nonce_reverts() public {
        _commit(alice, 3e12, keccak256("a"), 0.6 ether);
        vm.warp(block.timestamp + 1 hours + 1);
        vm.prank(alice);
        vm.expectRevert(SealedBidLauncher.BadReveal.selector);
        launcher.reveal(3e12, keccak256("wrong"));
    }

    function test_swapping_price_after_commit_reverts() public {
        // Committed at 3e12, tries to reveal 4e12 once it sees the field.
        _commit(alice, 3e12, keccak256("a"), 0.6 ether);
        vm.warp(block.timestamp + 1 hours + 1);
        vm.prank(alice);
        vm.expectRevert(SealedBidLauncher.BadReveal.selector);
        launcher.reveal(4e12, keccak256("a"));
    }

    function test_below_floor_fails_and_refunds_in_full() public {
        _commit(alice, 1e12, keccak256("a"), 0.6 ether);
        vm.warp(block.timestamp + 1 hours + 1);
        _reveal(alice, 1e12, keccak256("a"));
        vm.warp(block.timestamp + 1 hours + 1);
        launcher.settle();

        assertTrue(launcher.failed());
        uint256 before = alice.balance;
        vm.prank(alice);
        launcher.refund();
        assertEq(alice.balance - before, 0.6 ether, "failed round refunds in full");
    }

    function test_unrevealed_forfeits_ten_percent() public {
        _commit(alice, 3e12, keccak256("a"), 0.6 ether);
        _commit(bob, 2e12, keccak256("b"), 0.6 ether);
        _commit(carol, 2e12, keccak256("c"), 0.6 ether);
        vm.warp(block.timestamp + 1 hours + 1);
        _reveal(alice, 3e12, keccak256("a"));
        _reveal(bob, 2e12, keccak256("b"));
        // carol never reveals
        vm.warp(block.timestamp + 1 hours + 1);
        launcher.settle();
        assertFalse(launcher.failed());

        uint256 before = carol.balance;
        vm.prank(carol);
        launcher.refund();
        assertEq(carol.balance - before, 0.54 ether, "0.6 less the 10% forfeit");
    }

    function test_launch_twice_reverts() public {
        _commit(alice, 3e12, keccak256("a"), 0.6 ether);
        _commit(bob, 2e12, keccak256("b"), 0.6 ether);
        vm.warp(block.timestamp + 1 hours + 1);
        _reveal(alice, 3e12, keccak256("a"));
        _reveal(bob, 2e12, keccak256("b"));
        vm.warp(block.timestamp + 1 hours + 1);
        launcher.settle();
        launcher.launch();
        vm.expectRevert(SealedBidLauncher.AlreadyClaimed.selector);
        launcher.launch();
    }

    function test_loser_cannot_claim_tokens() public {
        _commit(alice, 3e12, keccak256("a"), 0.6 ether);
        _commit(bob, 2e12, keccak256("b"), 0.6 ether);
        _commit(carol, 1e12, keccak256("c"), 0.6 ether);
        vm.warp(block.timestamp + 1 hours + 1);
        _reveal(alice, 3e12, keccak256("a"));
        _reveal(bob, 2e12, keccak256("b"));
        _reveal(carol, 1e12, keccak256("c"));
        vm.warp(block.timestamp + 1 hours + 1);
        launcher.settle();
        launcher.launch();
        vm.prank(carol);
        vm.expectRevert(SealedBidLauncher.NotWinner.selector);
        launcher.claim();
    }
}
