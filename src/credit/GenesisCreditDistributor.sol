// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";

import {NeverRenounceable} from "../common/access/NeverRenounceable.sol";
import {IGenesisCredit} from "./interfaces/IGenesisCredit.sol";
import {IGenesisCreditDistributor} from "./interfaces/IGenesisCreditDistributor.sol";

/**
 * @title GenesisCreditDistributor
 * @notice Non-upgradeable per-chain multi-credit distributor implementing Mint-on-claim over two
 *         general primitives: MerkleCampaign (Channel A) and VoucherPool (Channel B).
 * @dev Designed as a decoupled minter for `GenesisCredit` tokens. Each campaign/pool uses a
 *      caller-supplied ID so multi-chain deployments stay aligned even when single-chain campaigns
 *      exist, locks its `credit` token address permanently at creation, and commits `credit` inside
 *      EIP-712 digests to prevent cross-asset misconfiguration minting. Global and per-campaign/pool
 *      pauses gate only user claim entrypoints — owner setters remain callable while paused so a
 *      compromised signer can be rotated or a cap sealed before unpausing.
 */
contract GenesisCreditDistributor is IGenesisCreditDistributor, NeverRenounceable, Pausable, EIP712 {
    /// @notice EIP-712 typehash for Channel A multi-chain selection authorizations.
    bytes32 public constant override MERKLE_CLAIM_TYPEHASH =
        keccak256("MerkleClaim(uint256 campaignId,address credit,address account,uint256 deadline)");

    /// @notice EIP-712 typehash for Channel B dynamic voucher authorizations.
    bytes32 public constant override VOUCHER_CLAIM_TYPEHASH = keccak256(
        "VoucherClaim(uint256 poolId,bytes32 voucherId,address credit,address account,uint256 amount,uint256 deadline)"
    );

    /// @notice Amount already claimed by each account in a Channel A Merkle campaign.
    mapping(uint256 campaignId => mapping(address account => uint256 amount)) public claimed;

    /// @notice Replay guard for Channel B vouchers scoped by `(poolId, voucherId)`.
    mapping(uint256 poolId => mapping(bytes32 voucherId => bool used)) public usedVoucher;

    /// @dev Storage of Channel A Merkle campaigns keyed by caller-supplied `campaignId`.
    mapping(uint256 campaignId => MerkleCampaign) private _merkleCampaigns;

    /// @dev Storage of Channel B voucher pools keyed by caller-supplied `poolId`.
    mapping(uint256 poolId => VoucherPool) private _voucherPools;

    /// @notice Constructs the distributor with a never-renounceable owner and fixed EIP-712 domain.
    /// @param owner_ Initial owner controlling campaign/pool configuration and distributor pauses.
    constructor(address owner_) NeverRenounceable(owner_) EIP712("GenesisCreditDistributor", "1") {}

    /// @inheritdoc IGenesisCreditDistributor
    /// @dev Validates that `credit` is a non-zero 18-decimal GenesisCredit-compatible contract
    ///      (decimals and saturating mint-cap accounting probe) before storing the immutable binding.
    function createMerkleCampaign(
        uint256 campaignId,
        address credit,
        bytes32 merkleRoot,
        bool requireSigner,
        address signer,
        uint64 startTime,
        uint64 endTime,
        uint256 cap
    ) external override onlyOwner {
        _validateCredit(credit);
        require(_merkleCampaigns[campaignId].credit == address(0), CampaignAlreadyExists(campaignId));
        _validateMerkleSigner(requireSigner, signer);
        _validateTimeWindow(startTime, endTime);

        MerkleCampaign storage campaign = _merkleCampaigns[campaignId];
        campaign.credit = credit;
        if (startTime != 0) campaign.startTime = startTime;
        if (requireSigner) campaign.requireSigner = true;
        if (signer != address(0)) campaign.signer = signer;
        if (endTime != 0) campaign.endTime = endTime;
        if (merkleRoot != bytes32(0)) campaign.merkleRoot = merkleRoot;
        if (cap != 0) campaign.cap = cap;
        // paused defaults false and minted defaults 0 on a fresh mapping record; omit writes.

        emit MerkleCampaignCreated(campaignId, credit, merkleRoot, requireSigner, signer, startTime, endTime, cap);
    }

    /// @inheritdoc IGenesisCreditDistributor
    /// @dev Overwrites `paused` along with all mutable campaign fields. During incident response or
    ///      signer rotation while paused, prefer the dedicated single-field setters
    ///      (`setMerkleCampaignSigner`, `setMerkleCampaignCap`, `setMerkleCampaignRoot`,
    ///      `setMerkleCampaignPaused`) so the pause state is not accidentally lifted.
    function updateMerkleCampaign(
        uint256 campaignId,
        bytes32 merkleRoot,
        address signer,
        uint64 startTime,
        uint64 endTime,
        uint256 cap,
        bool paused_
    ) external override onlyOwner {
        MerkleCampaign storage campaign = _requireMerkleCampaign(campaignId);
        // `requireSigner` is locked at creation so a multi-chain campaign cannot be silently
        // downgraded to unsigned pure-Merkle mode by zeroing `signer`.
        _validateMerkleSigner(campaign.requireSigner, signer);
        _validateTimeWindow(startTime, endTime);

        campaign.merkleRoot = merkleRoot;
        campaign.signer = signer;
        campaign.startTime = startTime;
        campaign.endTime = endTime;
        campaign.cap = cap;
        campaign.paused = paused_;

        _emitMerkleCampaignUpdated(campaignId, merkleRoot, signer, startTime, endTime, cap, paused_);
    }

    /// @inheritdoc IGenesisCreditDistributor
    function setMerkleCampaignPaused(uint256 campaignId, bool paused_) external override onlyOwner {
        MerkleCampaign storage campaign = _requireMerkleCampaign(campaignId);
        campaign.paused = paused_;
        _emitMerkleCampaignUpdated(
            campaignId,
            campaign.merkleRoot,
            campaign.signer,
            campaign.startTime,
            campaign.endTime,
            campaign.cap,
            paused_
        );
    }

    /// @inheritdoc IGenesisCreditDistributor
    function setMerkleCampaignCap(uint256 campaignId, uint256 newCap) external override onlyOwner {
        MerkleCampaign storage campaign = _requireMerkleCampaign(campaignId);
        campaign.cap = newCap;
        _emitMerkleCampaignUpdated(
            campaignId,
            campaign.merkleRoot,
            campaign.signer,
            campaign.startTime,
            campaign.endTime,
            newCap,
            campaign.paused
        );
    }

    /// @inheritdoc IGenesisCreditDistributor
    function setMerkleCampaignSigner(uint256 campaignId, address newSigner) external override onlyOwner {
        MerkleCampaign storage campaign = _requireMerkleCampaign(campaignId);
        _validateMerkleSigner(campaign.requireSigner, newSigner);
        campaign.signer = newSigner;
        _emitMerkleCampaignUpdated(
            campaignId,
            campaign.merkleRoot,
            newSigner,
            campaign.startTime,
            campaign.endTime,
            campaign.cap,
            campaign.paused
        );
    }

    /// @inheritdoc IGenesisCreditDistributor
    function setMerkleCampaignRoot(uint256 campaignId, bytes32 newMerkleRoot) external override onlyOwner {
        MerkleCampaign storage campaign = _requireMerkleCampaign(campaignId);
        campaign.merkleRoot = newMerkleRoot;
        _emitMerkleCampaignUpdated(
            campaignId,
            newMerkleRoot,
            campaign.signer,
            campaign.startTime,
            campaign.endTime,
            campaign.cap,
            campaign.paused
        );
    }

    /// @inheritdoc IGenesisCreditDistributor
    /// @dev Validates that `credit` is a non-zero 18-decimal GenesisCredit-compatible contract
    ///      (decimals and saturating mint-cap accounting probe) before storing the immutable binding.
    function createVoucherPool(
        uint256 poolId,
        address credit,
        address signer,
        uint64 startTime,
        uint64 endTime,
        uint256 cap,
        uint256 maxClaimAmount
    ) external override onlyOwner {
        _validateCredit(credit);
        require(_voucherPools[poolId].credit == address(0), PoolAlreadyExists(poolId));
        _validateVoucherPoolConfig(signer, startTime, endTime, maxClaimAmount);

        VoucherPool storage pool = _voucherPools[poolId];
        pool.credit = credit;
        if (startTime != 0) pool.startTime = startTime;
        if (signer != address(0)) pool.signer = signer;
        if (endTime != 0) pool.endTime = endTime;
        if (cap != 0) pool.cap = cap;
        // maxClaimAmount is guaranteed non-zero by _validateVoucherPoolConfig.
        pool.maxClaimAmount = maxClaimAmount;
        // paused defaults false and minted defaults 0 on a fresh mapping record; omit writes.

        emit VoucherPoolCreated(poolId, credit, signer, startTime, endTime, cap, maxClaimAmount);
    }

    /// @inheritdoc IGenesisCreditDistributor
    /// @dev Overwrites `paused` along with all mutable pool fields. During incident response or
    ///      signer rotation while paused, prefer the dedicated single-field setters
    ///      (`setVoucherPoolSigner`, `setVoucherPoolCap`, `setVoucherPoolPaused`) so the pause state
    ///      is not accidentally lifted.
    function updateVoucherPool(
        uint256 poolId,
        address signer,
        uint64 startTime,
        uint64 endTime,
        uint256 cap,
        uint256 maxClaimAmount,
        bool paused_
    ) external override onlyOwner {
        VoucherPool storage pool = _requireVoucherPool(poolId);
        _validateVoucherPoolConfig(signer, startTime, endTime, maxClaimAmount);

        pool.signer = signer;
        pool.startTime = startTime;
        pool.endTime = endTime;
        pool.cap = cap;
        pool.maxClaimAmount = maxClaimAmount;
        pool.paused = paused_;

        _emitVoucherPoolUpdated(poolId, signer, startTime, endTime, cap, maxClaimAmount, paused_);
    }

    /// @inheritdoc IGenesisCreditDistributor
    function setVoucherPoolPaused(uint256 poolId, bool paused_) external override onlyOwner {
        VoucherPool storage pool = _requireVoucherPool(poolId);
        pool.paused = paused_;
        _emitVoucherPoolUpdated(
            poolId, pool.signer, pool.startTime, pool.endTime, pool.cap, pool.maxClaimAmount, paused_
        );
    }

    /// @inheritdoc IGenesisCreditDistributor
    function setVoucherPoolCap(uint256 poolId, uint256 newCap) external override onlyOwner {
        VoucherPool storage pool = _requireVoucherPool(poolId);
        pool.cap = newCap;
        _emitVoucherPoolUpdated(
            poolId, pool.signer, pool.startTime, pool.endTime, newCap, pool.maxClaimAmount, pool.paused
        );
    }

    /// @inheritdoc IGenesisCreditDistributor
    function setVoucherPoolSigner(uint256 poolId, address newSigner) external override onlyOwner {
        VoucherPool storage pool = _requireVoucherPool(poolId);
        require(newSigner != address(0), InvalidSignerConfig());
        pool.signer = newSigner;
        _emitVoucherPoolUpdated(
            poolId, newSigner, pool.startTime, pool.endTime, pool.cap, pool.maxClaimAmount, pool.paused
        );
    }

    /// @inheritdoc IGenesisCreditDistributor
    function pause() external override onlyOwner {
        _pause();
    }

    /// @inheritdoc IGenesisCreditDistributor
    function unpause() external override onlyOwner {
        _unpause();
    }

    /// @inheritdoc IGenesisCreditDistributor
    function claimMerkle(
        uint256 campaignId,
        uint256 amount,
        bytes32[] calldata merkleProof,
        address to,
        uint256 deadline,
        bytes calldata signature
    ) external override whenNotPaused {
        MerkleCampaign storage campaign = _requireMerkleCampaign(campaignId);
        require(!campaign.paused, CampaignPaused(campaignId));

        uint64 startTime = campaign.startTime;
        uint64 endTime = campaign.endTime;
        if (startTime != 0 && block.timestamp < startTime) revert CampaignNotStarted(campaignId, startTime);
        if (endTime != 0 && block.timestamp > endTime) revert CampaignEnded(campaignId, endTime);

        require(to != address(0), ZeroAddress());
        require(to == msg.sender, RecipientMismatch(msg.sender, to));
        require(amount != 0, ZeroInput());

        bytes32 root = campaign.merkleRoot;
        require(root != bytes32(0), MerkleRootNotSet(campaignId));
        mapping(address => uint256) storage campaignClaimed = claimed[campaignId];
        require(campaignClaimed[msg.sender] == 0, AlreadyClaimed(campaignId, msg.sender));

        uint256 campaignMinted = campaign.minted;
        uint256 remaining = _remainingCap(campaign.cap, campaignMinted);
        require(amount <= remaining, CapExceeded(amount, remaining));

        // Double-hash leaf matches OZ StandardMerkleTree and defends against second-preimage attacks.
        bytes32 leaf = keccak256(bytes.concat(keccak256(abi.encode(msg.sender, amount))));
        require(MerkleProof.verifyCalldata(merkleProof, root, leaf), InvalidProof());

        address credit = campaign.credit;
        if (campaign.requireSigner) {
            require(block.timestamp <= deadline, SignatureExpired(deadline));
            bytes32 structHash = keccak256(abi.encode(MERKLE_CLAIM_TYPEHASH, campaignId, credit, msg.sender, deadline));
            address recovered = ECDSA.recoverCalldata(_hashTypedDataV4(structHash), signature);
            require(recovered == campaign.signer, InvalidSignature());
        }

        // CEI: record claim, cap consumption, and event before external mint interaction.
        campaignClaimed[msg.sender] = amount;
        // Safe: `amount <= remaining <= campaign.cap - campaignMinted` rules out overflow.
        unchecked {
            campaign.minted = campaignMinted + amount;
        }

        emit MerkleClaimed(campaignId, credit, msg.sender, to, amount);
        IGenesisCredit(credit).mint(to, amount);
    }

    /// @inheritdoc IGenesisCreditDistributor
    function claimVoucher(
        uint256 poolId,
        bytes32 voucherId,
        uint256 amount,
        address to,
        uint256 deadline,
        bytes calldata signature
    ) external override whenNotPaused {
        VoucherPool storage pool = _requireVoucherPool(poolId);
        require(!pool.paused, PoolPaused(poolId));

        uint64 startTime = pool.startTime;
        uint64 endTime = pool.endTime;
        if (startTime != 0 && block.timestamp < startTime) revert PoolNotStarted(poolId, startTime);
        if (endTime != 0 && block.timestamp > endTime) revert PoolEnded(poolId, endTime);

        require(to != address(0), ZeroAddress());
        require(to == msg.sender, RecipientMismatch(msg.sender, to));
        require(amount != 0 && voucherId != bytes32(0), ZeroInput());
        require(amount <= pool.maxClaimAmount, ClaimAmountExceedsMax(amount, pool.maxClaimAmount));
        mapping(bytes32 => bool) storage poolUsed = usedVoucher[poolId];
        require(!poolUsed[voucherId], VoucherAlreadyUsed(poolId, voucherId));

        uint256 poolMinted = pool.minted;
        uint256 remaining = _remainingCap(pool.cap, poolMinted);
        require(amount <= remaining, CapExceeded(amount, remaining));

        require(block.timestamp <= deadline, SignatureExpired(deadline));
        address credit = pool.credit;
        bytes32 structHash =
            keccak256(abi.encode(VOUCHER_CLAIM_TYPEHASH, poolId, voucherId, credit, msg.sender, amount, deadline));
        address recovered = ECDSA.recoverCalldata(_hashTypedDataV4(structHash), signature);
        require(recovered == pool.signer, InvalidSignature());

        // CEI: mark voucher redeemed, update pool minted, and emit before external mint interaction.
        poolUsed[voucherId] = true;
        // Safe: `amount <= remaining <= pool.cap - poolMinted` rules out overflow.
        unchecked {
            pool.minted = poolMinted + amount;
        }

        emit VoucherClaimed(poolId, voucherId, credit, msg.sender, to, amount);
        IGenesisCredit(credit).mint(to, amount);
    }

    /// @inheritdoc IGenesisCreditDistributor
    function getMerkleCampaign(uint256 campaignId) external view override returns (MerkleCampaign memory) {
        return _merkleCampaigns[campaignId];
    }

    /// @inheritdoc IGenesisCreditDistributor
    function getVoucherPool(uint256 poolId) external view override returns (VoucherPool memory) {
        return _voucherPools[poolId];
    }

    /// @inheritdoc IGenesisCreditDistributor
    function remainingMerkleCampaignCap(uint256 campaignId) external view override returns (uint256) {
        MerkleCampaign storage campaign = _merkleCampaigns[campaignId];
        return _remainingCap(campaign.cap, campaign.minted);
    }

    /// @inheritdoc IGenesisCreditDistributor
    function remainingVoucherPoolCap(uint256 poolId) external view override returns (uint256) {
        VoucherPool storage pool = _voucherPools[poolId];
        return _remainingCap(pool.cap, pool.minted);
    }

    /// @inheritdoc IGenesisCreditDistributor
    function domainSeparator() external view override returns (bytes32) {
        return _domainSeparatorV4();
    }

    /// @inheritdoc IGenesisCreditDistributor
    function paused() public view override(IGenesisCreditDistributor, Pausable) returns (bool) {
        return super.paused();
    }

    /// @dev Looks up an existing Merkle campaign, reverting `CampaignNotFound` when uninitialized.
    function _requireMerkleCampaign(uint256 campaignId) internal view returns (MerkleCampaign storage campaign) {
        campaign = _merkleCampaigns[campaignId];
        require(campaign.credit != address(0), CampaignNotFound(campaignId));
    }

    /// @dev Looks up an existing voucher pool, reverting `PoolNotFound` when uninitialized.
    function _requireVoucherPool(uint256 poolId) internal view returns (VoucherPool storage pool) {
        pool = _voucherPools[poolId];
        require(pool.credit != address(0), PoolNotFound(poolId));
    }

    /// @dev Rejects a non-compatible `credit` at campaign/pool creation: `credit` must be non-zero,
    ///      report 18 decimals, and expose a coherent GenesisCredit mint-cap accounting surface
    ///      (`remainingMintCap == saturating cap - minted`). Blocks codeless addresses, tokens with
    ///      other decimals, and contracts missing the mint interface before an immutable `credit`
    ///      binding is stored.
    function _validateCredit(address credit) internal view {
        require(credit != address(0), ZeroAddress());
        if (IERC20Metadata(credit).decimals() != 18) revert InvalidCredit();
        uint256 creditCap = IGenesisCredit(credit).mintCap(address(this));
        uint256 creditMinted = IGenesisCredit(credit).minted(address(this));
        uint256 creditRemaining = IGenesisCredit(credit).remainingMintCap(address(this));
        if (creditRemaining != _remainingCap(creditCap, creditMinted)) revert InvalidCredit();
    }

    /// @dev Emits the canonical full-state update event for a Channel A Merkle campaign.
    function _emitMerkleCampaignUpdated(
        uint256 campaignId,
        bytes32 merkleRoot,
        address signer,
        uint64 startTime,
        uint64 endTime,
        uint256 cap,
        bool paused_
    ) internal {
        emit MerkleCampaignUpdated(campaignId, merkleRoot, signer, startTime, endTime, cap, paused_);
    }

    /// @dev Emits the canonical full-state update event for a Channel B voucher pool.
    function _emitVoucherPoolUpdated(
        uint256 poolId,
        address signer,
        uint64 startTime,
        uint64 endTime,
        uint256 cap,
        uint256 maxClaimAmount,
        bool paused_
    ) internal {
        emit VoucherPoolUpdated(poolId, signer, startTime, endTime, cap, maxClaimAmount, paused_);
    }

    /// @dev Enforces that `requireSigner == true` has a non-zero signer and `false` has zero signer.
    function _validateMerkleSigner(bool requireSigner, address signer) internal pure {
        if (requireSigner ? signer == address(0) : signer != address(0)) revert InvalidSignerConfig();
    }

    /// @dev Enforces shared voucher pool config invariants in canonical order: non-zero signer,
    ///      non-zero max claim amount, and valid time window.
    function _validateVoucherPoolConfig(address signer, uint64 startTime, uint64 endTime, uint256 maxClaimAmount)
        internal
        pure
    {
        require(signer != address(0), InvalidSignerConfig());
        require(maxClaimAmount != 0, ZeroInput());
        _validateTimeWindow(startTime, endTime);
    }

    /// @dev Enforces `startTime <= endTime` whenever both bounds are non-zero.
    function _validateTimeWindow(uint64 startTime, uint64 endTime) internal pure {
        if (startTime != 0 && endTime != 0 && startTime > endTime) revert InvalidTimeWindow(startTime, endTime);
    }

    /// @dev Returns saturating remaining cap (`0` when `cap <= mintedAmount`).
    function _remainingCap(uint256 cap, uint256 mintedAmount) internal pure returns (uint256) {
        return cap > mintedAmount ? cap - mintedAmount : 0;
    }
}
