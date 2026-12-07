// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {RedeemerWallet} from "../../src/RedeemerWallet.sol";

interface IERC20P {
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
}

interface ICLPoolP {
    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160 sqrtPriceLimitX96, bytes calldata data)
        external
        returns (int256 amount0, int256 amount1);
}

/// Test sprint F2.4 (A-39, C-02, C-04, D-15, E-09, E-10): run ONLY on the live Base node
/// through eth_simulateV1 with code overrides (B20 is a native precompile, F25). Plays the
/// Redeemer at a fixed address; the real RedeemerWallet runtime (immutable redeemer = this
/// probe) sits at the wallet address. Driver: scripts/fork/b20-policy-live.ts.
///   fund: exact-output USDC -> stock on the real Aerodrome pool, straight into the wallet;
///   send: the Redeemer's `_sendStock` shape: try wallet.transferToken(stock, to, amount)
///         with all but 1/64 of the gas, then the post-failure bookkeeping (a cold SSTORE
///         like claimableStock, an event), so a revert that burned the forwarded gas shows
///         up as this call running out of gas.
contract B20PolicyProbe {
    address constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    uint160 constant MIN_SQRT_RATIO_PLUS_ONE = 4295128740;

    struct Out {
        bool ok;
        uint256 used;
        uint256 left;
        bytes err;
        uint256 walletBal;
        uint256 toBal;
        uint256 booked;
    }

    mapping(address => uint256) public claimable;

    event Sent(address indexed to, uint256 amount, bool pushed);

    function fund(address pool, address stock, uint256 stockOut, address wallet) external returns (uint256 got) {
        uint256 b0 = IERC20P(stock).balanceOf(wallet);
        ICLPoolP(pool).swap(wallet, true, -int256(stockOut), MIN_SQRT_RATIO_PLUS_ONE, "");
        got = IERC20P(stock).balanceOf(wallet) - b0;
    }

    function uniswapV3SwapCallback(int256 amount0Delta, int256, bytes calldata) external {
        if (amount0Delta > 0) IERC20P(USDC).transfer(msg.sender, uint256(amount0Delta));
    }

    function send(address wallet, address stock, address to, uint256 amount) external returns (Out memory o) {
        uint256 g0 = gasleft();
        try RedeemerWallet(payable(wallet)).transferToken(stock, to, amount) {
            o.ok = true;
        } catch (bytes memory e) {
            o.err = e;
        }
        o.used = g0 - gasleft();
        o.left = gasleft();
        if (!o.ok) claimable[to] += amount; // as Redeemer: claimableStock (cold slot)
        emit Sent(to, amount, o.ok);
        o.walletBal = IERC20P(stock).balanceOf(wallet);
        o.toBal = IERC20P(stock).balanceOf(to);
        o.booked = claimable[to];
    }
}
