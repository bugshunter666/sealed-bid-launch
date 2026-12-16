// SPDX-License-Identifier: MIT
pragma solidity ^0.8.13;

import {LibClone} from "solady/utils/LibClone.sol";
import {UpgradeableBeacon} from "solady/utils/UpgradeableBeacon.sol";
import {LauncherFactoryBase} from "src/flap/LauncherFactoryBase.sol";
import {LauncherDataSchema, FieldDescriptor} from "src/flap/IVaultSchemas.sol";
import {SealedBidLauncher, SealedBidConfig} from "./SealedBidLauncher.sol";

/// @title SealedBidLauncherFactory
/// @notice Launcher factory for `SealedBidLauncher`. Deploys one beacon proxy per launch and validates
///         the config strictly: no field is defaulted.
///
///         Bounds: commit and reveal windows must each be between 1 hour and 30 days, so a launch cannot
///         be created with a window so short that honest bidders cannot participate; the raise floor must
///         be between 0.01 and 10,000 BNB; the per-bidder cap must be at least the floor divided by 200
///         bidders, otherwise the auction can never close.
///
///         Upgrades: Guardian only, through the beacon. No other privileged function.
contract SealedBidLauncherFactory is LauncherFactoryBase {
    address public immutable hub;
    address public immutable guardian;
    address public immutable beacon;

    uint256 public constant MIN_WINDOW = 1 hours;
    uint256 public constant MAX_WINDOW = 30 days;
    uint256 public constant MIN_RAISE = 0.01 ether;
    uint256 public constant MAX_RAISE = 10_000 ether;

    error ZeroAddress();
    error InvalidData();
    error EmptyField();
    error WindowOutOfRange(uint256 got);
    error RaiseOutOfRange(uint256 got);
    error BidderCapTooLow(uint256 got);

    event SealedBidLauncherCreated(address indexed launcher, address indexed creator, bytes32 launchSalt);
    event FlapLauncherImplementationUpgraded(address implementation);

    constructor(address hub_, address guardian_) {
        if (hub_ == address(0) || guardian_ == address(0)) revert ZeroAddress();
        hub = hub_;
        guardian = guardian_;
        beacon = address(new UpgradeableBeacon(address(this), address(new SealedBidLauncher())));
    }

    function _getHub() internal view override returns (address) {
        return hub;
    }

    function _getGuardian() internal view override returns (address) {
        return guardian;
    }

    function _newLauncher(address creator, bytes calldata data) internal override returns (address launcher) {
        SealedBidConfig memory c = abi.decode(data, (SealedBidConfig));
        // `abi.decode` ignores trailing bytes; insist on the canonical encoding.
        if (keccak256(abi.encode(c)) != keccak256(data)) revert InvalidData();

        if (bytes(c.name).length == 0 || bytes(c.symbol).length == 0 || c.salt == bytes32(0)) revert EmptyField();
        if (c.commitDuration < MIN_WINDOW || c.commitDuration > MAX_WINDOW) revert WindowOutOfRange(c.commitDuration);
        if (c.revealDuration < MIN_WINDOW || c.revealDuration > MAX_WINDOW) revert WindowOutOfRange(c.revealDuration);
        if (c.minRaise < MIN_RAISE || c.minRaise > MAX_RAISE) revert RaiseOutOfRange(c.minRaise);
        // With at most 200 bidders, a cap below floor/200 makes the auction unclosable by construction.
        if (c.maxPerBidder * 200 < c.minRaise) revert BidderCapTooLow(c.maxPerBidder);

        launcher = LibClone.deployDeterministicERC1967BeaconProxy(beacon, c.salt);
        SealedBidLauncher(launcher).initialize{value: msg.value}(hub, creator, c);
        emit SealedBidLauncherCreated(launcher, creator, c.salt);
    }

    function upgradeVaultImplementation(address newImplementation) external override onlyGuardian {
        UpgradeableBeacon(beacon).upgradeTo(newImplementation);
        emit FlapLauncherImplementationUpgraded(newImplementation);
    }

    function beaconImplementation() external view returns (address) {
        return UpgradeableBeacon(beacon).implementation();
    }

    function launcherDataSchema() external pure override returns (LauncherDataSchema memory schema) {
        schema.description =
            "Sealed-bid launch: bidders commit a hidden price with a BNB deposit, then reveal after the commit window closes. Every winner pays the same price per token, set by the lowest bid the raise needed. Losing and unrevealed bids are refunded, less a published 10% forfeit on unrevealed ones. The raise seeds the pool with half the supply; the other half is split among winners in proportion to deposit.";
        FieldDescriptor[] memory f = new FieldDescriptor[](8);
        f[0] = FieldDescriptor("name", "string", "Token name", 0);
        f[1] = FieldDescriptor("symbol", "string", "Token symbol", 0);
        f[2] = FieldDescriptor("meta", "string", "Metadata URI", 0);
        f[3] = FieldDescriptor("salt", "bytes32", "Vanity-mined launch salt", 0);
        f[4] = FieldDescriptor("minRaise", "uint256", "BNB floor for the raise (0.01 to 10000)", 18);
        f[5] = FieldDescriptor("commitDuration", "uint256", "Commit window in seconds (1h to 30d)", 0);
        f[6] = FieldDescriptor("revealDuration", "uint256", "Reveal window in seconds (1h to 30d)", 0);
        f[7] = FieldDescriptor("maxPerBidder", "uint256", "Cap per bidder in wei (at least floor/200)", 18);
        schema.fields = f;
    }
}
