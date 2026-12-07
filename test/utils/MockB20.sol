// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Permit.sol";

/// Stand-in for a B20 stock (F25: forge cannot run the native precompile).
/// 8 decimals like B20, EIP-2612 permit (P4). `blocked` mimics the B20 transfer
/// policy rejecting an address as recipient AND as sender (S3 F3: the executor
/// policy also checks the sender, A10). `paused` rejects every transfer.
/// Safe to vm.etch over a real B20 address: no constructor state is read except
/// the EIP-712 name hash, which only matters to permit tests (they use `new`).
contract MockB20 is ERC20Permit {
    mapping(address => bool) public blocked;
    bool public paused;

    error Blocked(address a);
    error Paused();

    constructor() ERC20("Mock B20", "MB20") ERC20Permit("Mock B20") {}

    function decimals() public pure override returns (uint8) {
        return 8;
    }

    function setBlocked(address a, bool b) external {
        blocked[a] = b;
    }

    function setPaused(bool p) external {
        paused = p;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    /// D98 test only: a fixed amount burned from every transfer (real B20 has none, S3 F2),
    /// so a receiver that books what it was sent, not what arrived, can be caught.
    uint256 public transferFee;

    function setTransferFee(uint256 f) external {
        transferFee = f;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (paused) revert Paused();
        if (blocked[to]) revert Blocked(to);
        if (blocked[from]) revert Blocked(from);
        if (transferFee != 0 && from != address(0) && to != address(0)) {
            super._update(from, address(0), transferFee);
            value -= transferFee;
        }
        super._update(from, to, value);
    }
}
