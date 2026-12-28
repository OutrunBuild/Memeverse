// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {BurnableMockERC20} from "../polend/POLendMocks.sol";

/// @notice Burnable credit-token stand-in exposing the read-only `IGenesisCredit` cap-accounting
///         surface probed by `POLendUpgradeable.setCredit` and `GenesisCreditDistributor`.
/// @dev Keeps `BurnableMockERC20` itself unencumbered for ordinary uAsset fixtures. `mint` records
///      the caller's cumulative minted amount so `remainingMintCap` stays self-consistent with the
///      saturating `cap > minted ? cap - minted : 0` formula.
contract MockGenesisCredit is BurnableMockERC20 {
    mapping(address minter => uint256 cap) public mintCap;
    mapping(address minter => uint256 amount) public minted;
    mapping(address minter => uint256 amount) internal remainingOverride;
    mapping(address minter => bool enabled) internal remainingOverrideEnabled;

    constructor(string memory name_, string memory symbol_) BurnableMockERC20(name_, symbol_) {}

    function mint(address to, uint256 value) public virtual override {
        minted[msg.sender] += value;
        super.mint(to, value);
    }

    function setMintCap(address minter, uint256 cap) external {
        mintCap[minter] = cap;
    }

    function setMinted(address minter, uint256 amount) external {
        minted[minter] = amount;
    }

    /// @notice Forces `remainingMintCap(minter)` to return `amount`, independent of cap/minted.
    function setRemainingMintCapOverride(address minter, uint256 amount) external {
        remainingOverrideEnabled[minter] = true;
        remainingOverride[minter] = amount;
    }

    function remainingMintCap(address minter) external view returns (uint256) {
        if (remainingOverrideEnabled[minter]) return remainingOverride[minter];
        uint256 cap = mintCap[minter];
        uint256 used = minted[minter];
        return cap > used ? cap - used : 0;
    }
}
