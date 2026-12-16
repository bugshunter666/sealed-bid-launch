// SPDX-License-Identifier: MIT
pragma solidity ^0.8.13;

import {LibClone} from "solady/utils/LibClone.sol";
import {SealedBidLauncher, SealedBidConfig} from "./SealedBidLauncher.sol";
import {IPortal} from "src/flap/IPortal.sol";

/// @notice One-shot deployment helper: deploys the implementation, the ERC1967 proxy, and initializes the
///         round in a single transaction, so a launcher can exist before the Portal has enabled a factory.
///         `msg.value` must equal the Portal's salt-lock fee.
contract SealedBidDeployer {
    address public immutable implementation;
    address public immutable launcher;

    constructor(
        address portal,
        address creator,
        bytes32 salt,
        uint256 minRaise,
        uint256 commitDuration,
        uint256 revealDuration,
        uint256 maxPerBidder
    ) {
        address impl = address(new SealedBidLauncher());
        address proxy = LibClone.deployERC1967(impl);
        implementation = impl;
        launcher = proxy;

        SealedBidConfig memory c = SealedBidConfig({
            name: "Sealed Bid Demo",
            symbol: "SEALD",
            meta: "bafkreig4y5nwb4izyilbbmiydumvkld446d4k7j4ohg3x3q2lfel3fo4yq",
            salt: salt,
            minRaise: minRaise,
            commitDuration: commitDuration,
            revealDuration: revealDuration,
            maxPerBidder: maxPerBidder
        });
        SealedBidLauncher(payable(proxy)).initialize{value: IPortal(portal).SALT_LOCK_FEE()}(portal, creator, c);
    }
}
