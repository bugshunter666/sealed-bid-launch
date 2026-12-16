// SPDX-License-Identifier: MIT
pragma solidity ^0.8.13;
import {IPortalTypes, IPortal} from "src/flap/IPortal.sol";

import {Initializable} from "@openzeppelin-contracts-upgradeable/proxy/utils/Initializable.sol";
import {LauncherBase} from "src/flap/LauncherBase.sol";
import {Distribution, DistributionTarget} from "src/flap/Distribution.sol";
import {IStrategy} from "src/flap/IStrategy.sol";
import {LaunchExtensionHelper} from "src/flap/LaunchExtensionHelper.sol";
import {SafeTransferLib} from "solady/utils/SafeTransferLib.sol";
import {LauncherDescription} from "src/flap/LauncherHelper.sol";

string constant SEALED_TITLE_EN = "Sealed-bid launch";
string constant SEALED_SUMMARY_EN =
    "Bidders commit a hash of their price and a BNB deposit, then reveal. At settlement every winner pays the same price per token: the lowest price at which the raise covers the floor. Losing and unrevealed bids are refunded. Nothing about a bid is visible on chain until the commit phase closes, so later bidders cannot read earlier prices and bid just above them.";

/// @notice Payload the creator passes to `Portal.newLauncher(factory, abi.encode(SealedBidConfig))`.
struct SealedBidConfig {
    string name;
    string symbol;
    string meta;
    bytes32 salt;
    uint256 minRaise;
    uint256 commitDuration;
    uint256 revealDuration;
    uint256 maxPerBidder;
}

/// @title SealedBidLauncher
/// @notice A Flap Pool Launch whose price is set by a sealed-bid uniform-price auction instead of a
///         first-come contribution round.
///
///         Phase 1, commit: `commit(hash)` with a BNB deposit. The deposit is the bidder's maximum spend.
///         The hash binds (price per token, nonce, bidder) and reveals nothing, so no bidder can react to
///         another's price during the commit window.
///         Phase 2, reveal: `reveal(price, nonce)` during the reveal window. A revealed price above the
///         bidder's deposit is impossible to honour, so the deposit is the hard cap.
///         Phase 3, settle: permissionless. Bids are walked from the highest price down, adding deposits,
///         until the implied price per token falls to or below the price of the bid that closed the set.
///         That set is the winning set and every winner pays the same price per token.
///         Phase 4, launch: permissionless, once. The raise becomes `poolQuote`, half the supply becomes
///         the pool's token side, and the other half is split among winners in proportion to deposit.
///
///         If the winning set never closes, `settle()` marks the round failed and every deposit is
///         refunded in full.
///
/// @dev Deployed by `SealedBidLauncherFactory` as an ERC1967 beacon proxy.
contract SealedBidLauncher is LauncherBase, Initializable, IStrategy {
    using SafeTransferLib for address;

    uint256 public constant TOTAL_SUPPLY = 1_000_000 ether;
    uint256 public constant POOL_TOKEN = TOTAL_SUPPLY / 2;
    uint256 internal constant DISTRIBUTED_TOKEN = TOTAL_SUPPLY - POOL_TOKEN;
    /// @notice Share of an unrevealed deposit kept when the round succeeds. 10%.
    uint256 public constant FORFEIT_BPS = 1000;
    uint256 internal constant BPS = 10_000;
    /// @notice Hard ceiling on bidders, so settlement stays bounded.
    uint256 public constant MAX_BIDDERS = 200;

    address public hub;
    address public creator;
    bytes32 public launchSalt;
    uint256 public minRaise;
    uint256 public maxPerBidder;
    uint256 public commitDeadline;
    uint256 public revealDeadline;

    string public name;
    string public symbol;
    string public meta;

    address[] public bidders;
    mapping(address account => bytes32 commitment) public commitments;
    mapping(address account => uint256 amount) public deposits;
    mapping(address account => uint256 price) public revealedPrice;
    mapping(address account => bool winner) public isWinner;
    uint256 public totalDeposit;

    bool public settled;
    bool public failed;
    bool public launched;
    bool internal launching;
    bool internal distributionInitialized;

    /// @notice BNB actually raised: clearingPrice times the distributed supply.
    uint256 public raised;
    /// @notice Sum of the winning bidders' deposits. Winners are allocated pro rata to this.
    uint256 public winningSpend;
    /// @notice Uniform price paid per 1e18 tokens, in wei. Zero until settled.
    uint256 public clearingPrice;
    /// @notice Price of the marginal (lowest winning) bid. Always >= clearingPrice.
    uint256 public marginalPrice;

    address public token;
    address public pool;
    mapping(address account => uint256 amount) public claimed;
    mapping(address account => bool refundedFlag) public refundedFlag;

    event Committed(address indexed account, bytes32 commitment, uint256 deposit);
    event Revealed(address indexed account, uint256 price);
    event Settled(uint256 raised, uint256 clearingPrice, uint256 marginalPrice, uint256 winners);
    event RoundFailed(uint256 raised);
    event Launched(address indexed token, address indexed pool, uint256 poolQuote, uint256 poolToken);
    event Claimed(address indexed account, uint256 amount);
    event Refunded(address indexed account, uint256 amount);

    error InvalidConfig();
    error TooManyBidders();
    error CommitClosed();
    error RevealNotOpen();
    error RevealClosed();
    error ZeroDeposit();
    error DepositAboveCap();
    error AlreadyCommitted();
    error NoCommitment();
    error BadReveal();
    error AlreadyRevealed();
    error NotSettled();
    error AlreadySettled();
    error RoundFailedAlready();
    error LaunchInProgress();
    error UnauthorizedDistribution();
    error NotWinner();
    error NotLoser();
    error AlreadyClaimed();
    error NothingToClaim();
    error EthTransferFailed();

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    function initialize(address hub_, address creator_, SealedBidConfig calldata c) external payable initializer {
        if (hub_ == address(0) || creator_ == address(0)) revert InvalidConfig();
        if (c.salt == bytes32(0) || c.minRaise == 0) revert InvalidConfig();
        if (c.commitDuration == 0 || c.revealDuration == 0 || c.maxPerBidder == 0) revert InvalidConfig();

        hub = hub_;
        creator = creator_;
        launchSalt = c.salt;
        minRaise = c.minRaise;
        maxPerBidder = c.maxPerBidder;
        commitDeadline = block.timestamp + c.commitDuration;
        revealDeadline = commitDeadline + c.revealDuration;
        name = c.name;
        symbol = c.symbol;
        meta = c.meta;

        uint256 fee = IPortal(hub_).SALT_LOCK_FEE();
        if (msg.value != fee) revert InvalidConfig();
        IPortal(hub_).lockSalt{value: fee}(c.salt, uint8(IPortalTypes.LaunchKind.DIRECT_V2_POOL_TAX));
    }

    function _getHub() internal view override returns (address) {
        return hub;
    }

    function _description() internal view override returns (LauncherDescription memory d) {
        d.name = name;
        d.symbol = symbol;
        d.quoteToken = address(0);
        d.targetRaise = minRaise;
        d.poolTokenRatio = (POOL_TOKEN * 1e18) / TOTAL_SUPPLY;
        d.titleZh = "";
        d.titleEn = SEALED_TITLE_EN;
        d.summaryZh = "";
        d.summaryEn = SEALED_SUMMARY_EN;
    }

    // phase 1: commit
    function commit(bytes32 commitment) external payable {
        if (block.timestamp >= commitDeadline) revert CommitClosed();
        if (commitment == bytes32(0)) revert InvalidConfig();
        if (msg.value == 0) revert ZeroDeposit();
        if (msg.value > maxPerBidder) revert DepositAboveCap();
        if (commitments[msg.sender] != bytes32(0)) revert AlreadyCommitted();

        if (bidders.length >= MAX_BIDDERS) revert TooManyBidders();
        bidders.push(msg.sender);
        commitments[msg.sender] = commitment;
        deposits[msg.sender] = msg.value;
        totalDeposit += msg.value;

        emit Committed(msg.sender, commitment, msg.value);
    }

    /// @notice Hash a bidder binds to at commit time.
    function commitmentFor(address account, uint256 price, bytes32 nonce) public pure returns (bytes32) {
        return keccak256(abi.encode(price, nonce, account));
    }

    // phase 2: reveal
    function reveal(uint256 price, bytes32 nonce) external {
        if (block.timestamp < commitDeadline) revert RevealNotOpen();
        if (block.timestamp >= revealDeadline) revert RevealClosed();
        bytes32 c = commitments[msg.sender];
        if (c == bytes32(0)) revert NoCommitment();
        if (revealedPrice[msg.sender] != 0) revert AlreadyRevealed();
        if (commitmentFor(msg.sender, price, nonce) != c) revert BadReveal();
        if (price == 0) revert InvalidConfig();

        revealedPrice[msg.sender] = price;
        emit Revealed(msg.sender, price);
    }

    // phase 3: settle
    /// @notice Permissionless. Builds the winning set and fixes one price for everyone.
    function settle() external {
        if (settled) revert AlreadySettled();
        if (block.timestamp < revealDeadline) revert NotSettled();

        settled = true;

        uint256 n = bidders.length;
        uint256 spend;
        uint256 winners;
        bool closed;

        // Walk prices from the highest down. After adding a bidder, the implied uniform price
        // (spend per DISTRIBUTED_TOKEN) is compared with that bidder's own price: once it is no
        // higher, demand at that price covers the supply and the set closes.
        for (uint256 round_ = 0; round_ < n; round_++) {
            uint256 bestIdx = type(uint256).max;
            uint256 bestPrice;
            for (uint256 i = 0; i < n; i++) {
                address b = bidders[i];
                uint256 p = revealedPrice[b];
                if (p == 0 || isWinner[b]) continue;
                if (p > bestPrice) {
                    bestPrice = p;
                    bestIdx = i;
                }
            }
            if (bestIdx == type(uint256).max) break;

            address winner = bidders[bestIdx];
            isWinner[winner] = true;
            spend += deposits[winner];
            winners++;

            // Demand at bestPrice covers the supply once the winners' combined deposits are worth
            // at least bestPrice * DISTRIBUTED_TOKEN. That is the closing condition.
            // The set closes only once demand covers the supply AND the floor is met, so a bid that
            // clears the price condition on its own but leaves the raise under the floor does not end
            // the walk early.
            if (spend * 1e18 >= bestPrice * DISTRIBUTED_TOKEN && spend >= minRaise) {
                clearingPrice = bestPrice;
                marginalPrice = bestPrice;
                closed = true;
                break;
            }
        }

        if (!closed || spend < minRaise) {
            failed = true;
            // Undo the provisional winner marks so refunds treat everyone as a loser.
            for (uint256 i = 0; i < n; i++) {
                isWinner[bidders[i]] = false;
            }
            emit RoundFailed(totalDeposit);
            return;
        }

        // Winners pay the clearing price for the tokens they are allocated, not their whole deposit.
        winningSpend = spend;
        raised = (clearingPrice * DISTRIBUTED_TOKEN) / 1e18;
        emit Settled(raised, clearingPrice, marginalPrice, winners);
    }

    // phase 4: launch
    /// @notice Permissionless, once. Turns the raise into the pool's quote side.
    function launch() external {
        if (!settled) revert NotSettled();
        if (failed) revert RoundFailedAlready();
        if (launched) revert AlreadyClaimed();
        if (launching) revert LaunchInProgress();

        IPortalTypes.CreateTaxTokenParams memory p = _buildParams();
        Distribution memory dist = Distribution({
            target: DistributionTarget.EXPLICIT,
            strategy: address(this),
            amount: uint128(DISTRIBUTED_TOKEN),
            configData: ""
        });
        IPortalTypes.CreatorBuyParams memory creatorBuy;

        launching = true;
        (address token_, address pool_) = IPortal(hub).launchTaxTokenV2{value: raised}(p, dist, creatorBuy);
        launching = false;

        launched = true;
        token = token_;
        pool = pool_;
        emit Launched(token_, pool_, raised, POOL_TOKEN);
    }

    function initializeDistribution(address token_, uint256 amount, bytes calldata, bytes32) external override onlyHub {
        if (!launching || distributionInitialized) revert UnauthorizedDistribution();
        if (token_ == address(0) || amount != DISTRIBUTED_TOKEN) revert InvalidConfig();
        distributionInitialized = true;
        token = token_;
        token_.safeTransferFrom(msg.sender, address(this), amount);
        emit FlapDistributionInitialized(token_, amount);
    }

    // claims and refunds
    /// @notice A winner's tokens, pro rata to deposit, plus the unspent part of the deposit.
    function claim() external {
        if (!launched) revert NotSettled();
        if (!isWinner[msg.sender]) revert NotWinner();
        if (claimed[msg.sender] != 0) revert AlreadyClaimed();

        uint256 dep = deposits[msg.sender];
        uint256 amount = (DISTRIBUTED_TOKEN * dep) / winningSpend;
        if (amount == 0) revert NothingToClaim();
        claimed[msg.sender] = amount;
        token.safeTransfer(msg.sender, amount);
        emit Claimed(msg.sender, amount);

        // cost = clearingPrice * amount; anything above it goes back, so nobody pays more than the
        // clearing price for what they receive.
        uint256 cost = (clearingPrice * amount) / 1e18;
        if (dep > cost) {
            uint256 change = dep - cost;
            (bool ok,) = msg.sender.call{value: change}("");
            if (!ok) revert EthTransferFailed();
            emit Refunded(msg.sender, change);
        }
    }

    /// @notice Take back a deposit that did not win, or any deposit if the round failed.
    function refund() external {
        if (!settled) revert NotSettled();
        if (refundedFlag[msg.sender]) revert AlreadyClaimed();
        uint256 dep = deposits[msg.sender];
        if (dep == 0) revert NotLoser();
        if (!failed && isWinner[msg.sender]) revert NotWinner();

        refundedFlag[msg.sender] = true;

        uint256 payout = dep;
        if (!failed && revealedPrice[msg.sender] == 0) {
            // Committed but never revealed: a published forfeit applies, and the rest comes back.
            uint256 forfeit = (dep * FORFEIT_BPS) / BPS;
            payout = dep - forfeit;
        }

        (bool ok,) = msg.sender.call{value: payout}("");
        if (!ok) revert EthTransferFailed();
        emit Refunded(msg.sender, payout);
    }

    /// @notice Forfeits collected from unrevealed bids, claimable by the creator.
    function claimForfeit() external {
        if (msg.sender != creator) revert NotLoser();
        uint256 bal = address(this).balance;
        uint256 owed = failed ? 0 : totalDeposit - winningSpend;
        if (bal <= owed) revert NothingToClaim();
        uint256 amount = bal - owed;
        (bool ok,) = creator.call{value: amount}("");
        if (!ok) revert EthTransferFailed();
        emit Refunded(creator, amount);
    }

    // views
    function bidderCount() external view returns (uint256) {
        return bidders.length;
    }

    // launch parameters
    function _buildParams() private view returns (IPortalTypes.CreateTaxTokenParams memory p) {
        p.name = name;
        p.symbol = symbol;
        p.meta = meta;
        p.totalSupply = TOTAL_SUPPLY;
        p.salt = launchSalt;
        p.quoteToken = address(0);
        p.dexId = 0;
        p.poolQuote = raised;
        p.poolToken = POOL_TOKEN;
        p.buyTaxRate = 300;
        p.sellTaxRate = 500;
        p.taxDuration = 30 days;
        p.antiFarmerDuration = 1 days;
        p.feeConfigs = _feeConfigs();
        p.antiSniperMode = 0;
        p.exemptWindow = 0;
        p.exemptAddrs = new address[](0);
        p.creatorBuyQuote = 0;
        (p.extensionID, p.extensionData) = LaunchExtensionHelper.encodeCreator(creator);
        p.commissionReceiver = address(0);
    }

    function _feeConfigs() private pure returns (IPortalTypes.FeeConfig[] memory fees) {
        fees = new IPortalTypes.FeeConfig[](3);
        fees[0] = IPortalTypes.FeeConfig({feeType: IPortalTypes.FeeSlotType.DEFLATION, bps: 1000, configData: ""});
        fees[1] = IPortalTypes.FeeConfig({feeType: IPortalTypes.FeeSlotType.LP_BPS, bps: 1500, configData: ""});
        fees[2] = IPortalTypes.FeeConfig({
            feeType: IPortalTypes.FeeSlotType.DIVIDEND,
            bps: 7500,
            configData: abi.encode(
                IPortalTypes.FeeConfigDividend({
                    dividendToken: address(0),
                    minimumShareBalance: TOTAL_SUPPLY / 1000
                })
            )
        });
    }
}
