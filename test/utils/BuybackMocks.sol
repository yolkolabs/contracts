// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {BuybackPoolKey, BuybackSwapParams} from "../../src/YolkoBuyback.sol";

/// YOLKO stand-in: transfer to address(0) reverts (OZ), to DEAD works (S90).
contract MockYolko is ERC20 {
    constructor() ERC20("TEST", "TEST") {}

    function mint(address to, uint256 a) external {
        _mint(to, a);
    }
}

/// StockConverter's view surface that YolkoBuyback reads in its constructor.
contract MockConverterView {
    address public usdc;
    address public weth;
    address public clFactory1;
    address public clFactory2;
    address public poolImpl1;
    address public poolImpl2;

    constructor(address usdc_, address weth_, address f1, address f2) {
        (usdc, weth, clFactory1, clFactory2) = (usdc_, weth_, f1, f2);
    }
}

interface IUnlockCallback {
    function unlockCallback(bytes calldata data) external returns (bytes memory);
}

/// Uniswap v4 PoolManager stand-in: fixed price (yolkoPerWeth, 1e18 scale), exact-input
/// WETH -> YOLKO only, flash accounting reduced to "settle must have received what swap took".
contract MockPoolManager {
    address public immutable weth;
    address public immutable yolko;
    uint256 public yolkoPerWeth; // 1e18 = 1:1
    uint256 public payShortBy; // a hostile pool: charges less than asked (PartialFill probe)
    bool public zeroOut;
    uint256 internal synced;
    uint256 internal owedIn;

    constructor(address weth_, address yolko_, uint256 rate) {
        (weth, yolko, yolkoPerWeth) = (weth_, yolko_, rate);
    }

    function setRate(uint256 r) external {
        yolkoPerWeth = r;
    }

    function setPayShortBy(uint256 s) external {
        payShortBy = s;
    }

    function setZeroOut(bool z) external {
        zeroOut = z;
    }

    function unlock(bytes calldata data) external returns (bytes memory r) {
        r = IUnlockCallback(msg.sender).unlockCallback(data);
        require(owedIn == 0, "unsettled");
    }

    function swap(BuybackPoolKey memory key, BuybackSwapParams memory p, bytes calldata) external returns (int256) {
        bool wethIs0 = key.currency0 == weth;
        require(p.zeroForOne == wethIs0 && p.amountSpecified < 0, "dir");
        uint256 inAmt = uint256(-p.amountSpecified) - payShortBy;
        uint256 out = zeroOut ? 0 : inAmt * yolkoPerWeth / 1e18;
        owedIn = inAmt;
        int128 dIn = -int128(int256(inAmt));
        int128 dOut = int128(int256(out));
        (int128 d0, int128 d1) = wethIs0 ? (dIn, dOut) : (dOut, dIn);
        return (int256(d0) << 128) | int256(uint256(uint128(d1)));
    }

    function sync(address c) external {
        synced = IERC20(c).balanceOf(address(this));
    }

    function settle() external payable returns (uint256 paid) {
        paid = IERC20(weth).balanceOf(address(this)) - synced;
        require(paid >= owedIn, "short");
        owedIn = 0;
    }

    function take(address c, address to, uint256 a) external {
        IERC20(c).transfer(to, a);
    }

    function poke(address target, bytes calldata data) external {
        IUnlockCallback(target).unlockCallback(data);
    }
}
