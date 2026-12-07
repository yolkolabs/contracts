// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {SignatureChecker} from "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";

/// Collection → stock, written once, and the stock allowlist (PRD §5.2).
/// The stock is chosen by the creator's EIP-712 signature (D10: the collector
/// who premints cannot choose it) and registered only through YolkoMinter1155.
/// Fail-closed: a stock that is not allowed cannot be registered.
/// @custom:website https://yolko.xyz
contract YolkoRegistry is Ownable2Step, EIP712 {
    struct StockConfig {
        bool allowed;
        uint8 tier;
        uint16 maxSlippageBps;
        uint128 maxClaimUSDC; // USDC, 6 decimals
        address feed; // Chainlink aggregator; required when allowed
    }

    bytes32 public constant STOCK_SELECTION_TYPEHASH = keccak256("StockSelection(address collection,address stock)");
    uint8 public constant STOCK_DECIMALS = 8; // B20
    /// D38 (AUD-05): the owner cannot widen the feed floor past 5%.
    uint16 public constant MAX_STOCK_SLIPPAGE_BPS = 500;

    address public minter;
    mapping(address stock => StockConfig) public allowedStocks;
    mapping(address collection => address stock) public stockOf;

    event MinterSet(address minter);
    event StockConfigured(address indexed stock, StockConfig config);
    event Registered(address indexed collection, address indexed stock, address admin);

    error NotMinter(address caller);
    error AlreadyRegistered(address collection);
    error StockNotAllowed(address stock);
    error BadSignature();
    error BadDecimals(address stock, uint8 decimals);
    error BadConfig();
    error ZeroAddress();
    error RenounceDisabled();

    constructor(address owner_) Ownable(owner_) EIP712("YolkoRegistry", "1") {}

    /// @notice F1.5: the owner holds the brake (feed = 0) and the allowlist; an ownerless
    /// registry would lose both for good. Ownership only moves by the two-step transfer.
    function renounceOwnership() public pure override {
        revert RenounceDisabled();
    }

    function setMinter(address minter_) external onlyOwner {
        if (minter_ == address(0)) revert ZeroAddress();
        minter = minter_;
        emit MinterSet(minter_);
    }

    /// Allowing requires a feed and 8 decimals (Tier A ∩ verified Chainlink feed).
    /// Disallowing blocks new registrations only (D75): existing drops keep minting and
    /// converting with the stored feed and limits. Clearing the feed stops 721
    /// conversions (the backing waits on the payee, never locked).
    function setStock(address stock, StockConfig calldata config) external onlyOwner {
        if (stock == address(0)) revert ZeroAddress();
        if (config.maxSlippageBps > MAX_STOCK_SLIPPAGE_BPS) revert BadConfig();
        if (config.allowed) {
            if (config.feed == address(0)) revert BadConfig();
            uint8 d = IERC20Metadata(stock).decimals();
            if (d != STOCK_DECIMALS) revert BadDecimals(stock, d);
        }
        allowedStocks[stock] = config;
        emit StockConfigured(stock, config);
    }

    /// `admin` is the premint contractAdmin; the minter derives `collection`
    /// from the same config, so the binding admin ↔ collection is the preminter's.
    /// EOA and ERC-1271 signatures are accepted (undeployed ERC-6492 wallets: P5).
    function registerWithSig(address collection, address admin, address stock, bytes calldata signature) external {
        if (msg.sender != minter) revert NotMinter(msg.sender);
        if (stockOf[collection] != address(0)) revert AlreadyRegistered(collection);
        if (!allowedStocks[stock].allowed) revert StockNotAllowed(stock);
        if (!SignatureChecker.isValidSignatureNow(admin, stockSelectionDigest(collection, stock), signature)) {
            revert BadSignature();
        }
        stockOf[collection] = stock;
        emit Registered(collection, stock, admin);
    }

    function isRegistered(address collection) external view returns (bool) {
        return stockOf[collection] != address(0);
    }

    function stockSelectionDigest(address collection, address stock) public view returns (bytes32) {
        return _hashTypedDataV4(keccak256(abi.encode(STOCK_SELECTION_TYPEHASH, collection, stock)));
    }
}
