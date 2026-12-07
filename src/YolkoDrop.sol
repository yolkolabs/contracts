// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ERC721} from "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import {IERC2981} from "@openzeppelin/contracts/interfaces/IERC2981.sol";
import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import {Strings} from "@openzeppelin/contracts/utils/Strings.sol";

/// @notice D91 lean 721 (OZ v5.7.0 ERC721 + ERC-2981), one EIP-1167 clone per drop,
/// created and initialized by DropController in one transaction. It replaces the
/// patched L0 ERC721Drop: the only mint path is YolkoMinter (D21), the only burn path
/// is the Redeemer on a token it holds (redeem; F31/R-8 holder burn is gone), metadata
/// is fixed at create (D42), royalty goes to the per-NFT CREATE2 payee (D25).
/// No sale, no funds recipient, no roles, no renderer, no upgrade, no multicall,
/// no selfdestruct, no delegatecall (S42 §3.2).
///
/// D108 per-mint delayed reveal (opt-in at create, `revealStride = k != 0`): a token's card
/// (position `pos`, the file `base + pos`) is drawn from the remaining pool of its stock class
/// ((id - 1) % k, so the card always shows the stock the token holds) with the hash of the
/// block after its mint, which no one knows when the mint is sent: a minter contract cannot
/// read its card and revert (Meebits, 2021). Reveals run in strict mint order, so the result
/// is the same whoever opens a token, when, or how many at once. The mapping only names the
/// image; stock, backing and royalty payee stay bound to the id. Off by default: a drop
/// created with k = 0 behaves byte for byte as before (`tokenURI = base + id`).
/// @custom:website https://yolko.xyz
contract YolkoDrop is ERC721, IERC2981 {
    using Strings for uint256;

    /// @notice Most pending tokens a mint opens on its way (plan R9).
    uint256 public constant MINT_REVEAL_MAX = 10;
    /// @notice Gas one reveal step may use at most (measured: S79); the loop stops below it.
    uint256 public constant REVEAL_STEP_GAS = 60_000;
    /// @notice Gas a mint keeps back for its caller's work after `mint` returns (YolkoMinter:
    /// fee deposit, balance check, event, refund), so a reveal never makes a mint revert.
    uint256 public constant MINT_TAIL_GAS = 150_000;
    /// @dev EIP-2935 block hash history (Base Isthmus; 8191 blocks).
    address internal constant HISTORY = 0x0000F90827F1C53a10cb7A02335B175320002935;
    uint256 internal constant HISTORY_GAS = 30_000;
    bytes4 internal constant ERC4906_ID = 0x49064906;

    /// @dev A run of ids minted in one block; they share the target block whose hash seeds them.
    struct Batch {
        uint64 firstId;
        uint64 target;
    }

    /// @notice The only caller of `initialize` and `setOwner`.
    address public immutable controller;
    /// @notice The only caller of `mint` (YolkoMinter).
    address public immutable minter;
    /// @notice The only caller of `burn`; also the CREATE2 deployer of every payee.
    address public immutable redeemer;
    /// @notice keccak256 of the payee's creation code (Redeemer.walletInitCodeHash()).
    bytes32 public immutable payeeInitCodeHash;

    string private _dropName;
    string private _dropSymbol;
    string private _base;
    string private _contractURI;
    uint64 public maxSupply;
    uint64 public totalMinted;
    uint16 public royaltyBps;
    /// @notice D108: number of stock classes k when reveal is on; 0 = no reveal (fixed at init).
    uint8 public revealStride;
    /// @notice D108: every id <= revealedUpTo has its position; reveals run in id order.
    uint64 public revealedUpTo;
    /// @notice Display owner only (marketplace "owner()"); grants no rights.
    address public owner;
    bool private _initialized;
    uint64 private _headBatch;
    /// @dev 16 lanes of 16 bits: cards drawn so far from stock class r (lane r).
    uint256 private _drawn;
    Batch[] private _batches;
    /// @dev Lazy Fisher–Yates of each class pool: key (r << 8) | (i >> 4), lane i & 15 holds card + 1.
    mapping(uint256 => uint256) private _swap;
    /// @dev Positions: key (id - 1) >> 4, lane (id - 1) & 15 holds pos (0 = not revealed).
    mapping(uint256 => uint256) private _pos;

    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    event RevealEnabled(uint8 stride);
    event TokenRevealed(uint256 indexed id, uint256 position);
    event RevealRetargeted(uint256 firstId, uint64 target);
    /// @dev ERC-4906.
    event BatchMetadataUpdate(uint256 _fromTokenId, uint256 _toTokenId);

    error NotController();
    error NotMinter();
    error NotRedeemer();
    error BurnNotHeld(uint256 tokenId);
    error AlreadyInitialized();
    error SoldOut();
    error ZeroQuantity();
    error ZeroAddress();
    error RevealDisabled();

    constructor(address controller_, address minter_, address redeemer_, bytes32 payeeInitCodeHash_) ERC721("", "") {
        if (controller_ == address(0) || minter_ == address(0) || redeemer_ == address(0)) revert ZeroAddress();
        if (payeeInitCodeHash_ == bytes32(0)) revert ZeroAddress();
        controller = controller_;
        minter = minter_;
        redeemer = redeemer_;
        payeeInitCodeHash = payeeInitCodeHash_;
        _initialized = true; // the impl itself is never initialized; clones have their own storage
    }

    /// @notice Once, by the controller, in the clone's create transaction.
    /// Caps and rates are checked by DropController (D79, D32) before the clone exists.
    function initialize(
        string calldata name_,
        string calldata symbol_,
        string calldata metadataURIBase,
        string calldata contractURI_,
        uint64 maxSupply_,
        uint16 royaltyBps_,
        address owner_,
        uint8 revealStride_
    ) external {
        if (msg.sender != controller) revert NotController();
        if (_initialized) revert AlreadyInitialized();
        if (owner_ == address(0)) revert ZeroAddress();
        _initialized = true;
        _dropName = name_;
        _dropSymbol = symbol_;
        _base = metadataURIBase;
        _contractURI = contractURI_;
        maxSupply = maxSupply_;
        royaltyBps = royaltyBps_;
        owner = owner_;
        emit OwnershipTransferred(address(0), owner_);
        if (revealStride_ != 0) {
            // k <= MAX_STOCKS (16) and k <= maxSupply are DropController's checks (D99).
            revealStride = revealStride_;
            emit RevealEnabled(revealStride_);
        }
    }

    /// @notice YolkoMinter only. Mints ids totalMinted + 1 .. totalMinted + qty; returns the first.
    /// `_mint`, not `_safeMint`: no receiver callback during mint (as L0 `_mintNFTs`).
    function mint(address to, uint256 qty) external returns (uint256 first) {
        if (msg.sender != minter) revert NotMinter();
        if (qty == 0) revert ZeroQuantity();
        uint256 minted = totalMinted;
        if (qty > maxSupply - minted) revert SoldOut();
        first = minted + 1;
        totalMinted = uint64(minted + qty); // <= maxSupply (uint64)
        for (uint256 id = first; id <= minted + qty; ++id) {
            _mint(to, id);
        }
        if (revealStride != 0) {
            // D108: seeded by the hash of the next block, unknown now. Same block = same batch.
            uint64 target = uint64(block.number + 1);
            uint256 len = _batches.length;
            if (len == 0 || _batches[len - 1].target != target) {
                _batches.push(Batch(uint64(first), target));
            }
            // Opens earlier ready tokens (never this batch: its block has no hash yet). Stops,
            // never reverts, when gas runs low: the result does not depend on who advances.
            _advance(MINT_REVEAL_MAX, REVEAL_STEP_GAS + MINT_TAIL_GAS);
        }
    }

    /// @notice D108: opens up to `max` pending tokens in mint order; anyone may call. Returns
    /// how many opened (0 when none is ready: no revert, for keepers and the web).
    function reveal(uint256 max) external returns (uint256) {
        if (revealStride == 0) revert RevealDisabled();
        return _advance(max, REVEAL_STEP_GAS);
    }

    /// @dev Strict order: id n opens only after n - 1. The pool state before id n is a fixed
    /// function of the earlier draws, which depend only on block hashes, so any caller, gas or
    /// timing yields the same card per id. The target moves only when its hash is unreadable
    /// from both sources (blockhash 256 blocks, EIP-2935 8191 blocks), never while it is readable.
    function _advance(uint256 max, uint256 minGas) internal returns (uint256 n) {
        uint256 done = revealedUpTo;
        uint256 minted = totalMinted;
        if (done == minted || max == 0 || gasleft() <= minGas) return 0;
        uint256 k = revealStride;
        uint256 supply = maxSupply;
        uint256 head = _headBatch;
        uint256 len = _batches.length;
        Batch memory b = _batches[head];
        bytes32 h;
        uint256 drawn = _drawn;
        uint256 from = done + 1;
        while (n < max && done < minted && gasleft() > minGas) {
            uint256 id = done + 1;
            while (head + 1 < len && _batches[head + 1].firstId <= id) {
                b = _batches[++head];
                h = 0;
            }
            if (h == 0) {
                if (block.number <= b.target) break;
                h = _hashOf(b.target);
                if (h == 0) {
                    uint64 t = uint64(block.number + 1);
                    _batches[head].target = t;
                    emit RevealRetargeted(b.firstId, t);
                    break;
                }
            }
            uint256 r = (id - 1) % k;
            uint256 got = (drawn >> (r * 16)) & 0xffff;
            uint256 left = (supply - r + k - 1) / k - got;
            uint256 i = uint256(keccak256(abi.encode(h, address(this), block.chainid, id))) % left;
            uint256 card = _swapAt(r, i);
            if (i != left - 1) _setSwap(r, i, _swapAt(r, left - 1));
            drawn += 1 << (r * 16);
            uint256 pos = card * k + r + 1; // (pos - 1) % k == r: the image shows the token's stock
            _setPos(id, pos);
            emit TokenRevealed(id, pos);
            done = id;
            ++n;
        }
        if (n != 0) {
            revealedUpTo = uint64(done);
            _drawn = drawn;
            emit BatchMetadataUpdate(from, done);
        }
        if (head != _headBatch) _headBatch = uint64(head);
    }

    /// @dev blockhash, then EIP-2935; 0 when neither has it (a zero hash is never a seed).
    function _hashOf(uint256 n) internal view returns (bytes32 h) {
        h = blockhash(n);
        if (h != 0) return h;
        (bool ok, bytes memory ret) = HISTORY.staticcall{gas: HISTORY_GAS}(abi.encode(n));
        if (ok && ret.length == 32) h = abi.decode(ret, (bytes32));
    }

    function _swapAt(uint256 r, uint256 i) internal view returns (uint256) {
        uint256 v = (_swap[(r << 8) | (i >> 4)] >> ((i & 15) * 16)) & 0xffff;
        return v == 0 ? i : v - 1;
    }

    function _setSwap(uint256 r, uint256 i, uint256 card) internal {
        uint256 key = (r << 8) | (i >> 4);
        uint256 sh = (i & 15) * 16;
        _swap[key] = (_swap[key] & ~(uint256(0xffff) << sh)) | ((card + 1) << sh);
    }

    function _setPos(uint256 id, uint256 pos) internal {
        uint256 sh = ((id - 1) & 15) * 16;
        _pos[(id - 1) >> 4] |= pos << sh; // written once: the lane is 0 before
    }

    /// @notice The file the token shows (`base + position`). No reveal: the id itself.
    /// Reveal on: 0 until opened ("unrevealed", not "no card"). 0 outside 1..maxSupply.
    function positionOf(uint256 id) public view returns (uint256) {
        if (id == 0 || id > maxSupply) return 0;
        if (revealStride == 0) return id;
        return (_pos[(id - 1) >> 4] >> (((id - 1) & 15) * 16)) & 0xffff;
    }

    /// @notice One read for keepers and the web; headTarget = 0 when nothing waits.
    function revealState() external view returns (uint8 stride, uint64 upTo, uint64 minted, uint64 headTarget) {
        stride = revealStride;
        upTo = revealedUpTo;
        minted = totalMinted;
        if (stride == 0 || upTo == minted) return (stride, upTo, minted, 0);
        uint256 head = _headBatch;
        uint256 len = _batches.length;
        while (head + 1 < len && _batches[head + 1].firstId <= upTo + 1) ++head;
        headTarget = _batches[head].target;
    }

    /// @notice Redeemer only, on a token the Redeemer holds.
    function burn(uint256 tokenId) external {
        if (msg.sender != redeemer) revert NotRedeemer();
        if (_ownerOf(tokenId) != redeemer) revert BurnNotHeld(tokenId);
        _burn(tokenId);
    }

    /// @notice Display owner; controller only.
    function setOwner(address newOwner) external {
        if (msg.sender != controller) revert NotController();
        if (newOwner == address(0)) revert ZeroAddress();
        emit OwnershipTransferred(owner, newOwner);
        owner = newOwner;
    }

    function contractURI() external view returns (string memory) {
        return _contractURI;
    }

    /// @notice Receiver = the per-NFT payee Redeemer.payeeOf(drop, id) derives (D25):
    /// CREATE2 by the Redeemer, salt = keccak256(abi.encode(drop, id)). Never reverts,
    /// also for an unminted id (A12: the payee need not exist yet).
    function royaltyInfo(uint256 tokenId, uint256 salePrice) external view returns (address, uint256) {
        bytes32 salt = keccak256(abi.encode(address(this), tokenId));
        address payee =
            address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), redeemer, salt, payeeInitCodeHash)))));
        return (payee, salePrice * royaltyBps / 10_000);
    }

    function name() public view override returns (string memory) {
        return _dropName;
    }

    function symbol() public view override returns (string memory) {
        return _dropSymbol;
    }

    /// @notice D108: no reveal → OZ `base + id`, unchanged; reveal on → `base + "hidden"`
    /// until opened, then `base + position`. Reverts for a nonexistent token (OZ).
    function tokenURI(uint256 tokenId) public view override returns (string memory) {
        if (revealStride == 0) return super.tokenURI(tokenId);
        _requireOwned(tokenId);
        if (bytes(_base).length == 0) return "";
        uint256 pos = positionOf(tokenId);
        return string.concat(_base, pos == 0 ? "hidden" : pos.toString());
    }

    /// @notice metadataURIBase (`ipfs://<dir>/`), fixed at init (D42). Arena reads the
    /// drop's game manifest under it.
    function baseURI() external view returns (string memory) {
        return _base;
    }

    /// @dev OZ `tokenURI` = base + toString(id) for an existing token (premise 10: the L0
    /// renderer's base + id + "").
    function _baseURI() internal view override returns (string memory) {
        return _base;
    }

    function supportsInterface(bytes4 interfaceId) public view override(ERC721, IERC165) returns (bool) {
        return interfaceId == type(IERC2981).interfaceId || interfaceId == ERC4906_ID
            || super.supportsInterface(interfaceId);
    }
}
