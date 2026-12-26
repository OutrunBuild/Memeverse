// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

/// @title IGenesisCreditDistributor
/// @notice Interface for the multi-credit, non-upgradeable per-chain GenesisCredit distributor.
/// @dev Supports two general distribution primitives:
///      1) MerkleCampaign (Channel A): static Merkle-root campaigns with a creation-locked
///         `requireSigner` mode switch supporting either multi-chain backend-signed chain locking
///         or pure on-chain permissionless Merkle claims.
///      2) VoucherPool (Channel B): EIP-712 signed dynamic voucher pools with per-pool replay
///         protection (`usedVoucher[poolId][voucherId]`), per-pool caps, and single-claim ceilings.
interface IGenesisCreditDistributor {
    /// @notice Configuration and cumulative accounting for a Channel A Merkle campaign.
    /// @dev `credit` and `requireSigner` are immutable once created. `credit != address(0)` also
    ///      serves as the campaign existence sentinel.
    struct MerkleCampaign {
        address credit;
        uint64 startTime;
        bool requireSigner;
        bool paused;
        address signer;
        uint64 endTime;
        bytes32 merkleRoot;
        uint256 cap;
        uint256 minted;
    }

    /// @notice Configuration and cumulative accounting for a Channel B dynamic voucher pool.
    /// @dev `credit` is immutable once created and `credit != address(0)` serves as the pool
    ///      existence sentinel.
    struct VoucherPool {
        address credit;
        uint64 startTime;
        bool paused;
        address signer;
        uint64 endTime;
        uint256 cap;
        uint256 minted;
        uint256 maxClaimAmount;
    }

    /// @notice Emitted when a new Channel A Merkle campaign is created.
    event MerkleCampaignCreated(
        uint256 indexed campaignId,
        address indexed credit,
        bytes32 merkleRoot,
        bool requireSigner,
        address signer,
        uint64 startTime,
        uint64 endTime,
        uint256 cap
    );

    /// @notice Emitted when a Channel A Merkle campaign's mutable configuration is updated.
    event MerkleCampaignUpdated(
        uint256 indexed campaignId,
        bytes32 merkleRoot,
        address signer,
        uint64 startTime,
        uint64 endTime,
        uint256 cap,
        bool paused
    );

    /// @notice Emitted when an account claims credit through a Channel A Merkle campaign.
    event MerkleClaimed(
        uint256 indexed campaignId, address indexed credit, address indexed account, address to, uint256 amount
    );

    /// @notice Emitted when a new Channel B voucher pool is created.
    event VoucherPoolCreated(
        uint256 indexed poolId,
        address indexed credit,
        address signer,
        uint64 startTime,
        uint64 endTime,
        uint256 cap,
        uint256 maxClaimAmount
    );

    /// @notice Emitted when a Channel B voucher pool's mutable configuration is updated.
    event VoucherPoolUpdated(
        uint256 indexed poolId,
        address signer,
        uint64 startTime,
        uint64 endTime,
        uint256 cap,
        uint256 maxClaimAmount,
        bool paused
    );

    /// @notice Emitted when an account claims credit through a Channel B voucher pool.
    event VoucherClaimed(
        uint256 indexed poolId,
        bytes32 indexed voucherId,
        address indexed credit,
        address account,
        address to,
        uint256 amount
    );

    /// @notice Reverts when a required address parameter (`credit`, `to`) is zero.
    error ZeroAddress();

    /// @notice Reverts when a required non-zero scalar (`amount`, `voucherId`, `maxClaimAmount`) is zero.
    error ZeroInput();

    /// @notice Reverts when a campaign or pool `credit` is not an 18-decimal GenesisCredit-compatible contract.
    /// @dev Creation probes `decimals()`, `mintCap(address)`, `minted(address)`, and
    ///      `remainingMintCap(address)`, requiring `remainingMintCap(address(this))` to equal the
    ///      saturating difference between the distributor's mint cap and minted amount.
    error InvalidCredit();

    /// @notice Reverts when both `startTime` and `endTime` are non-zero and `startTime > endTime`.
    error InvalidTimeWindow(uint64 startTime, uint64 endTime);

    /// @notice Reverts when signer configuration violates the campaign or pool authentication mode.
    error InvalidSignerConfig();

    /// @notice Reverts when creating a Merkle campaign with an ID that already exists.
    error CampaignAlreadyExists(uint256 campaignId);

    /// @notice Reverts when referencing a non-existent Merkle campaign ID.
    error CampaignNotFound(uint256 campaignId);

    /// @notice Reverts when claiming from a paused Merkle campaign.
    error CampaignPaused(uint256 campaignId);

    /// @notice Reverts when claiming before a Merkle campaign's `startTime`.
    error CampaignNotStarted(uint256 campaignId, uint64 startTime);

    /// @notice Reverts when claiming after a Merkle campaign's `endTime`.
    error CampaignEnded(uint256 campaignId, uint64 endTime);

    /// @notice Reverts when claiming from a Merkle campaign whose `merkleRoot` is zero.
    error MerkleRootNotSet(uint256 campaignId);

    /// @notice Reverts when `account` has already claimed from `campaignId`.
    error AlreadyClaimed(uint256 campaignId, address account);

    /// @notice Reverts when a Merkle proof fails verification.
    error InvalidProof();

    /// @notice Reverts when creating a voucher pool with an ID that already exists.
    error PoolAlreadyExists(uint256 poolId);

    /// @notice Reverts when referencing a non-existent voucher pool ID.
    error PoolNotFound(uint256 poolId);

    /// @notice Reverts when claiming from a paused voucher pool.
    error PoolPaused(uint256 poolId);

    /// @notice Reverts when claiming before a voucher pool's `startTime`.
    error PoolNotStarted(uint256 poolId, uint64 startTime);

    /// @notice Reverts when claiming after a voucher pool's `endTime`.
    error PoolEnded(uint256 poolId, uint64 endTime);

    /// @notice Reverts when a `voucherId` has already been redeemed in `poolId`.
    error VoucherAlreadyUsed(uint256 poolId, bytes32 voucherId);

    /// @notice Reverts when a Channel B claim amount exceeds the pool's `maxClaimAmount`.
    error ClaimAmountExceedsMax(uint256 amount, uint256 maxClaimAmount);

    /// @notice Reverts when a claim requests more than the campaign's or pool's remaining cap.
    error CapExceeded(uint256 requested, uint256 remaining);

    /// @notice Reverts when an EIP-712 authorization deadline has passed (`block.timestamp > deadline`).
    error SignatureExpired(uint256 deadline);

    /// @notice Reverts when an EIP-712 signature does not recover to the configured signer.
    error InvalidSignature();

    /// @notice Reverts when a claim recipient differs from the caller claiming for themselves.
    error RecipientMismatch(address account, address recipient);

    /// @notice Creates a new Channel A Merkle campaign under caller-supplied `campaignId`.
    function createMerkleCampaign(
        uint256 campaignId,
        address credit,
        bytes32 merkleRoot,
        bool requireSigner,
        address signer,
        uint64 startTime,
        uint64 endTime,
        uint256 cap
    ) external;

    /// @notice Updates mutable fields of an existing Channel A Merkle campaign.
    /// @dev `credit` and `requireSigner` remain permanently immutable. Overwrites `paused` along with
    ///      all mutable fields; during incident response or signer rotation while a campaign is paused,
    ///      prefer the dedicated single-field setters (`setMerkleCampaignSigner`,
    ///      `setMerkleCampaignCap`, `setMerkleCampaignRoot`, `setMerkleCampaignPaused`) so the existing
    ///      pause state is not accidentally lifted.
    function updateMerkleCampaign(
        uint256 campaignId,
        bytes32 merkleRoot,
        address signer,
        uint64 startTime,
        uint64 endTime,
        uint256 cap,
        bool paused_
    ) external;

    /// @notice Pauses or unpauses a single Channel A Merkle campaign.
    function setMerkleCampaignPaused(uint256 campaignId, bool paused_) external;

    /// @notice Updates the cumulative cap of a single Channel A Merkle campaign.
    function setMerkleCampaignCap(uint256 campaignId, uint256 newCap) external;

    /// @notice Rotates the signer of a signed Channel A Merkle campaign.
    function setMerkleCampaignSigner(uint256 campaignId, address newSigner) external;

    /// @notice Updates the Merkle root of a Channel A Merkle campaign without clearing `claimed`.
    function setMerkleCampaignRoot(uint256 campaignId, bytes32 newMerkleRoot) external;

    /// @notice Creates a new Channel B voucher pool under caller-supplied `poolId`.
    function createVoucherPool(
        uint256 poolId,
        address credit,
        address signer,
        uint64 startTime,
        uint64 endTime,
        uint256 cap,
        uint256 maxClaimAmount
    ) external;

    /// @notice Updates mutable fields of an existing Channel B voucher pool.
    /// @dev `credit` remains permanently immutable. Overwrites `paused` along with all mutable fields;
    ///      during incident response or signer rotation while a pool is paused, prefer the dedicated
    ///      single-field setters (`setVoucherPoolSigner`, `setVoucherPoolCap`, `setVoucherPoolPaused`)
    ///      so the existing pause state is not accidentally lifted.
    function updateVoucherPool(
        uint256 poolId,
        address signer,
        uint64 startTime,
        uint64 endTime,
        uint256 cap,
        uint256 maxClaimAmount,
        bool paused_
    ) external;

    /// @notice Pauses or unpauses a single Channel B voucher pool.
    function setVoucherPoolPaused(uint256 poolId, bool paused_) external;

    /// @notice Updates the cumulative cap of a single Channel B voucher pool.
    function setVoucherPoolCap(uint256 poolId, uint256 newCap) external;

    /// @notice Rotates the signer of a single Channel B voucher pool.
    function setVoucherPoolSigner(uint256 poolId, address newSigner) external;

    /// @notice Globally pauses all `claimMerkle` and `claimVoucher` calls on this distributor.
    /// @dev Does not block owner recovery/configuration functions or circulating `GenesisCredit` tokens.
    function pause() external;

    /// @notice Lifts the global distributor pause.
    function unpause() external;

    /// @notice Claims a Channel A Merkle allocation for `msg.sender`, minting credit to `to`.
    /// @dev `to` must equal `msg.sender`; claims route credit only to the caller.
    ///      When `requireSigner` is false, `deadline` and `signature` are ignored.
    function claimMerkle(
        uint256 campaignId,
        uint256 amount,
        bytes32[] calldata merkleProof,
        address to,
        uint256 deadline,
        bytes calldata signature
    ) external;

    /// @notice Claims a Channel B signed voucher for `msg.sender`, minting credit to `to`.
    /// @dev `to` must equal `msg.sender`; claims route credit only to the caller.
    function claimVoucher(
        uint256 poolId,
        bytes32 voucherId,
        uint256 amount,
        address to,
        uint256 deadline,
        bytes calldata signature
    ) external;

    /// @notice Returns the configuration and accounting struct for `campaignId`.
    function getMerkleCampaign(uint256 campaignId) external view returns (MerkleCampaign memory);

    /// @notice Returns the configuration and accounting struct for `poolId`.
    function getVoucherPool(uint256 poolId) external view returns (VoucherPool memory);

    /// @notice Returns the saturating remaining mintable cap for `campaignId`.
    function remainingMerkleCampaignCap(uint256 campaignId) external view returns (uint256);

    /// @notice Returns the saturating remaining mintable cap for `poolId`.
    function remainingVoucherPoolCap(uint256 poolId) external view returns (uint256);

    /// @notice Returns the amount already claimed by `account` in `campaignId`.
    function claimed(uint256 campaignId, address account) external view returns (uint256);

    /// @notice Returns whether `voucherId` has already been redeemed in `poolId`.
    function usedVoucher(uint256 poolId, bytes32 voucherId) external view returns (bool);

    /// @notice Returns whether the distributor is globally paused.
    function paused() external view returns (bool);

    /// @notice Returns the active EIP-712 domain separator for this distributor on the current chain.
    function domainSeparator() external view returns (bytes32);

    /// @notice EIP-712 typehash for Channel A multi-chain selection authorizations.
    function MERKLE_CLAIM_TYPEHASH() external view returns (bytes32);

    /// @notice EIP-712 typehash for Channel B dynamic voucher authorizations.
    function VOUCHER_CLAIM_TYPEHASH() external view returns (bytes32);
}
