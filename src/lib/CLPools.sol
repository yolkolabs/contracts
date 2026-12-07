// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {ICLFactory, ICLPool} from "../interfaces/IStockSwap.sol";

/// @notice D24 pool check shared by YolkoMinter and StockConverter. P29: a Slipstream
/// pool is its factory's EIP-1167 clone of `poolImplementation()` at salt
/// keccak256(abi.encode(token0, token1, tickSpacing)) (Uniswap V3 PoolAddress pattern;
/// verified 7/7 on Base CL1/CL2, plan Internal 13), so the address is computed first and
/// `getPool` is read only when that does not match (an impl swap only makes it dearer).
/// P30: CL pools sort tokens by address, so token0 is the lower address.
library CLPools {
    error PoolNotCanonical(address pool);

    /// @dev Reads `poolImplementation()` of a factory; 0 when the call reverts (a factory
    /// without it, e.g. a mock). A codeless factory reverts the deploy (fail-closed).
    function implOf(address factory) internal view returns (address impl) {
        try ICLFactory(factory).poolImplementation() returns (address a) {
            impl = a;
        } catch {}
    }

    function check(address pool, address a, address b, address f1, address impl1, address f2, address impl2)
        internal
        view
    {
        int24 ts = ICLPool(pool).tickSpacing(); // a codeless pool reverts here
        (address t0, address t1) = a < b ? (a, b) : (b, a);
        bytes32 salt = keccak256(abi.encode(t0, t1, ts));
        if (impl1 != address(0) && Clones.predictDeterministicAddress(impl1, salt, f1) == pool) return;
        if (impl2 != address(0) && Clones.predictDeterministicAddress(impl2, salt, f2) == pool) return;
        if (ICLFactory(f1).getPool(a, b, ts) != pool && ICLFactory(f2).getPool(a, b, ts) != pool) {
            revert PoolNotCanonical(pool);
        }
    }
}
