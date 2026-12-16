// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {SealedBidFork} from "test/sealed/SealedBid.fork.t.sol";
import {ForkAddresses} from "test/ForkAddresses.sol";

/// @notice The sealed-bid round on BNB Testnet. Needs `BSC_TESTNET_RPC_URL`; skipped without it.
contract SealedBidBSCTestForkTest is SealedBidFork {
    function _addrs() internal pure override returns (ForkAddresses.Addrs memory) {
        return ForkAddresses.bscTest();
    }
}
