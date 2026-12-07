// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";

interface IRedeemerForController {
    function walletOf(address creator) external view returns (address);
    function creatorOf(address drop) external view returns (address);
    function register(
        address drop,
        address creator,
        uint128 priceUsdc,
        uint16 backingBps,
        uint16 royaltyBackingBps,
        uint16 r3Bps,
        address[] calldata stocks
    ) external;
}

interface IYolkoDropInit {
    function initialize(
        string calldata name_,
        string calldata symbol_,
        string calldata metadataURIBase,
        string calldata contractURI_,
        uint64 maxSupply_,
        uint16 royaltyBps_,
        address owner_,
        uint8 revealStride_
    ) external;
    function setOwner(address newOwner) external;
}

interface IYolkoMinterConfig {
    struct Sale {
        uint128 priceUsdc;
        uint64 start;
        uint64 end;
        uint32 maxPerAddress;
        address creator;
        bool feeWaived; // D101
        address wallet;
    }

    /// @dev Holder gate rules (YolkoMinter.Rules, same layout).
    struct Rules {
        address accessToken;
        uint8 accessKind;
        uint32 bonusExtra;
        address bonusToken;
        uint256 accessThreshold;
    }

    function configure(address drop, Sale calldata s) external;
    function setRules(address drop, Rules calldata r) external;
}

/// @notice D21/D91: creates every Yolko 721 drop as an EIP-1167 clone of one YolkoDrop
/// impl and is the only caller of its `initialize` and `setOwner`. Ownerless, not
/// upgradeable, no admin of its own. Sale settings (price in USDC (D70), window,
/// per-wallet limit) live in YolkoMinter (D69) and are fixed at create, as are the
/// royalty and backing rates. The drop has no sale, funds recipient, role, renderer or
/// upgrade surface: its only minter (YolkoMinter) and burner (Redeemer) are immutables
/// of the impl, so the mint path cannot skip the payment. The creator (= createDrop
/// caller, not transferable in v1) may only change the display owner. D79: every drop
/// has a hard cap (1..MAX_SUPPLY, no open edition) and a mint window of MIN_DURATION
/// (D103) to MAX_DURATION, counted from when minting opens. Metadata (token base, contractURI) is
/// fixed at create (D42); D108 lets a drop opt in to per-mint delayed reveal at create. D99: a drop holds 1..MAX_STOCKS distinct stocks, at most one per
/// token (k <= editionSize); token id holds stocks[(id - 1) % k]. The bounds live here so
/// the Redeemer spends no bytes on them (it checks the allowlist).
/// @custom:website https://yolko.xyz
contract DropController {
    uint16 public constant MAX_ROYALTY_BPS = 1000; // D32
    uint16 public constant R3_BPS = 1000; // D78: royalty R3, 10% of each royalty; Redeemer caps at 1000
    uint256 public constant MAX_STOCKS = 16; // D99 P21
    uint64 public constant MAX_SUPPLY = 1000; // D42/D79: one image per token
    uint32 public constant MAX_DURATION = 30 days; // D79
    uint32 public constant MIN_DURATION = 60; // D103: ~30 Base blocks, so no window falls between two blocks

    struct DropParams {
        string name;
        string symbol;
        uint64 editionSize; // D79: 1..MAX_SUPPLY, no open edition
        uint16 royaltyBps;
        uint128 priceUsdc; // D70: USDC (6 decimals) per token; 0 = free (D79)
        uint32 maxPerAddress; // per recipient, 0 = unlimited
        uint64 saleStart; // 0 or past = opens now
        uint32 duration; // D79/D103: seconds, MIN_DURATION..MAX_DURATION, from max(saleStart, create time)
        string metadataURIBase;
        string metadataContractURI;
        uint16 backingBps;
        uint16 royaltyBackingBps;
        address[] stocks; // D99: 1..MAX_STOCKS, distinct, <= editionSize; allowlisted (Redeemer)
        bool noMintFee; // D101: opt out of MINT_FEE; YolkoMinter reverts unless msg.sender is on feeWaiverOf
    }

    /// @notice D91: YolkoDrop impl; every drop is an EIP-1167 clone of it.
    address public immutable impl;
    address public immutable redeemer;
    address public immutable yolkoMinter;

    event DropCreated(
        address indexed drop,
        address indexed creator,
        address[] stocks,
        uint256 priceUsdc,
        uint16 backingBps,
        uint16 royaltyBackingBps,
        uint16 royaltyBps,
        bool feeWaived
    );

    error NotCreator(address caller);
    error RoyaltyTooHigh(uint16 bps);
    error BadSupply(uint64 editionSize);
    error BadDuration(uint32 duration);
    error BadStocks();
    error ZeroAddress();

    constructor(address impl_, address redeemer_, address yolkoMinter_) {
        if (impl_ == address(0) || redeemer_ == address(0) || yolkoMinter_ == address(0)) revert ZeroAddress();
        impl = impl_;
        redeemer = redeemer_;
        yolkoMinter = yolkoMinter_;
    }

    modifier onlyCreator(address drop) {
        if (msg.sender != IRedeemerForController(redeemer).creatorOf(drop) || msg.sender == address(0)) {
            revert NotCreator(msg.sender);
        }
        _;
    }

    /// @notice Creates a drop whose creator is msg.sender, wired in one transaction:
    /// clone of `impl` initialized with display owner = creator, Redeemer registration
    /// (rates and price final, stocks allowlisted, R3 10% of royalty, none of the price, D93/P32),
    /// YolkoMinter sale config (price in USDC, window [saleStart, max(saleStart, now) +
    /// duration), limit).
    function createDrop(DropParams calldata p) external returns (address drop) {
        drop = _createDrop(p, false);
    }

    /// @notice createDrop plus the holder gate (plan 2026-12-05, K15-K17): the two optional
    /// slots are fixed in this transaction and never change. A separate function, so the
    /// `createDrop` selector and `DropParams` that agents, the SDK and the web pin stay as they are.
    function createDropWithGate(DropParams calldata p, IYolkoMinterConfig.Rules calldata rules)
        external
        returns (address drop)
    {
        drop = _createDrop(p, false);
        IYolkoMinterConfig(yolkoMinter).setRules(drop, rules);
    }

    /// @notice D108: createDrop with per-mint delayed reveal (plan 2026-12-06): each token's
    /// image is drawn from its stock class's remaining pool with the hash of the block after
    /// its mint, so no one can pick a card by id. Fixed at create, never turned off or on later.
    /// `rules` as createDropWithGate; all-zero rules = no gate (setRules is not called, it
    /// rejects an empty rule set). A separate function: createDrop, createDropWithGate and
    /// DropParams stay as agents, the SDK and the web pin them.
    function createDropRevealed(DropParams calldata p, IYolkoMinterConfig.Rules calldata rules)
        external
        returns (address drop)
    {
        drop = _createDrop(p, true);
        if (
            rules.accessToken != address(0) || rules.accessKind != 0 || rules.bonusExtra != 0
                || rules.bonusToken != address(0) || rules.accessThreshold != 0
        ) IYolkoMinterConfig(yolkoMinter).setRules(drop, rules);
    }

    function _createDrop(DropParams calldata p, bool revealed) internal returns (address drop) {
        if (p.royaltyBps > MAX_ROYALTY_BPS) revert RoyaltyTooHigh(p.royaltyBps);
        if (p.editionSize == 0 || p.editionSize > MAX_SUPPLY) revert BadSupply(p.editionSize);
        if (p.duration < MIN_DURATION || p.duration > MAX_DURATION) revert BadDuration(p.duration);
        _checkStocks(p.stocks, p.editionSize);
        uint64 end = (p.saleStart > block.timestamp ? p.saleStart : uint64(block.timestamp)) + p.duration;
        address wallet = IRedeemerForController(redeemer).walletOf(msg.sender);
        drop = _create(p, revealed ? uint8(p.stocks.length) : 0);
        IRedeemerForController(redeemer)
            .register(drop, msg.sender, p.priceUsdc, p.backingBps, p.royaltyBackingBps, R3_BPS, p.stocks);
        IYolkoMinterConfig(yolkoMinter)
            .configure(
                drop,
                IYolkoMinterConfig.Sale(
                    p.priceUsdc, p.saleStart, end, p.maxPerAddress, msg.sender, p.noMintFee, wallet
                )
            );
        emit DropCreated(
            drop, msg.sender, p.stocks, p.priceUsdc, p.backingBps, p.royaltyBackingBps, p.royaltyBps, p.noMintFee
        );
    }

    /// @dev D99: 1 <= k <= MAX_STOCKS, k <= editionSize (every stock gets a token), no
    /// repeats (k <= 16: the pairwise scan is cheaper than a mapping).
    function _checkStocks(address[] calldata stocks, uint64 editionSize) internal pure {
        uint256 k = stocks.length;
        if (k == 0 || k > MAX_STOCKS || k > editionSize) revert BadStocks();
        for (uint256 i = 1; i < k; i++) {
            for (uint256 j; j < i; j++) {
                if (stocks[i] == stocks[j]) revert BadStocks();
            }
        }
    }

    /// @dev D91: EIP-1167 clone of `impl` (plain CREATE: the address follows this
    /// contract's nonce, so no creator can squat another's salt), initialized in this
    /// transaction with display owner = creator.
    function _create(DropParams calldata p, uint8 revealStride) internal returns (address drop) {
        drop = Clones.clone(impl);
        IYolkoDropInit(drop)
            .initialize(
                p.name,
                p.symbol,
                p.metadataURIBase,
                p.metadataContractURI,
                p.editionSize,
                p.royaltyBps,
                msg.sender,
                revealStride
            );
    }

    /// @notice Display owner only (marketplace "owner()"); grants no rights.
    function setOwner(address drop, address newOwner) external onlyCreator(drop) {
        IYolkoDropInit(drop).setOwner(newOwner);
    }
}
