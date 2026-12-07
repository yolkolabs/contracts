// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {SafeERC20, IERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

interface IWETHWithdraw {
    function withdraw(uint256 wad) external;
}

/// @notice Implementation behind the holders the Redeemer deploys with CREATE2.
/// D33: the Redeemer deploys this once (so `redeemer` = the Redeemer) and every
/// wallet/payee is a 0xSplits-style minimal proxy of it: empty calldata stops in the
/// proxy (ETH lands within a 2,300 stipend, S8), anything else is delegatecalled here.
/// One init-code hash (impl address embedded) = a YolkoDrop impl immutable.
/// Two roles, same code:
///  - per-NFT royalty payee, salt = keccak256(abi.encode(drop, tokenId)) (D25);
///    marketplaces may pay it before it exists (A12). Holds royalty ETH/WETH/USDC
///    until a harvest splits it; the backing share waits here until it is converted.
///  - per-creator custody, salt = keccak256(abi.encode(creator)) (D28, D69 R-1):
///    holds the STOCK of every NFT of that creator (mint backing, converted royalty
///    backing), the creator's stock share and R3 owed in stock, plus the creator's
///    ETH royalty share. A B20 issuer block on one custody address affects one creator.
/// All accounting lives in the Redeemer; this contract only moves value on its order.
/// `receive()` stays empty; through the proxy it is never reached (STOP first).
/// @custom:website https://yolko.xyz
contract RedeemerWallet {
    using SafeERC20 for IERC20;
    address public immutable redeemer;

    error NotRedeemer(address caller);
    error EthSendFailed();

    constructor() {
        redeemer = msg.sender;
    }

    modifier onlyRedeemer() {
        if (msg.sender != redeemer) revert NotRedeemer(msg.sender);
        _;
    }

    receive() external payable {}

    /// @notice Moves `amount` wei to the Redeemer (the only ETH destination).
    function release(uint256 amount) external onlyRedeemer {
        (bool ok,) = redeemer.call{value: amount}("");
        if (!ok) revert EthSendFailed();
    }

    /// @notice AUD-01: WETH's withdraw pays back with a 2,300 stipend transfer, which the
    /// proxy accepts (empty calldata -> STOP, S8); the ETH stays here for the ETH split.
    function unwrap(address weth) external onlyRedeemer {
        uint256 bal = IERC20(weth).balanceOf(address(this));
        if (bal != 0) IWETHWithdraw(weth).withdraw(bal);
    }

    /// @notice Moves `amount` of `token` to `to`, as the Redeemer's ledger decided
    /// (USDC to the converter or a holder, stock to a holder, the creator or feeSink).
    function transferToken(address token, address to, uint256 amount) external onlyRedeemer {
        IERC20(token).safeTransfer(to, amount);
    }
}
