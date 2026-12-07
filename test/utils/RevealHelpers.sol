// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Vm} from "forge-std/Vm.sol";

/// Test stand-in for the EIP-2935 history contract (reveal plan 2026-12-06, R-T1 i/j): the
/// real one answers a 32-byte calldata block number with its hash and reverts outside its
/// window. `set` (any other calldata length) stores a hash; `mode` 1 answers 64 bytes.
contract Mock2935 {
    mapping(uint256 => bytes32) public hashOf;
    uint256 public mode;

    function set(uint256 n, bytes32 h) external {
        hashOf[n] = h;
    }

    function setMode(uint256 m) external {
        mode = m;
    }

    fallback(bytes calldata data) external returns (bytes memory) {
        require(data.length == 32, "len");
        uint256 n = abi.decode(data, (uint256));
        bytes32 h = hashOf[n];
        require(h != bytes32(0), "window");
        if (mode == 1) return abi.encode(h, h);
        return abi.encode(h);
    }
}

library RevealHelpers {
    address internal constant HISTORY = 0x0000F90827F1C53a10cb7A02335B175320002935;
    Vm internal constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    /// Installs Mock2935's code at the EIP-2935 address and returns it typed.
    function installHistory() internal returns (Mock2935 h) {
        Mock2935 m = new Mock2935();
        vm.etch(HISTORY, address(m).code);
        h = Mock2935(payable(HISTORY));
    }

    function hashFor(uint256 salt, uint256 n) internal pure returns (bytes32) {
        return keccak256(abi.encode("reveal-test", salt, n));
    }
}
