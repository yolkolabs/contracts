// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Permit.sol";

/// WETH9's withdraw semantics (Base 0x4200…0006): ETH back to msg.sender with a
/// 2,300 stipend `transfer` (plan Assumption 1). Anything that needs more gas than
/// that to accept ETH cannot unwrap here, as on Base.
contract MockWETH is ERC20 {
    constructor() ERC20("Wrapped Ether", "WETH") {}

    function deposit() external payable {
        _mint(msg.sender, msg.value);
    }

    function withdraw(uint256 wad) external {
        _burn(msg.sender, wad);
        payable(msg.sender).transfer(wad);
    }
}

/// 6-decimal stand-in for Circle's FiatToken: a blacklisted sender or recipient
/// makes `transfer` revert (plan Assumption 5); EIP-2612 permit (P4).
contract MockUSDC is ERC20Permit {
    mapping(address => bool) public blacklisted;

    error Blacklisted(address a);

    constructor() ERC20("USD Coin", "USDC") ERC20Permit("USD Coin") {}

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function blacklist(address a, bool b) external {
        blacklisted[a] = b;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function _update(address from, address to, uint256 value) internal override {
        if (blacklisted[from]) revert Blacklisted(from);
        if (blacklisted[to]) revert Blacklisted(to);
        super._update(from, to, value);
    }
}
