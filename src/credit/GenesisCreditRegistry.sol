// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {CREATE3} from "solmate/utils/CREATE3.sol";

import {IGenesisCreditRegistry} from "./interfaces/IGenesisCreditRegistry.sol";
import {GenesisCredit} from "./GenesisCredit.sol";
import {NeverRenounceable} from "../common/access/NeverRenounceable.sol";

/**
 * @title GenesisCreditRegistry
 * @notice Owner-gated registry that deploys GenesisCredit tokens via CREATE3 and records the
 *         on-chain uAsset -> credit lookup table.
 * @dev Each credit token is keyed by its `uAsset`: the CREATE3 salt is `keccak256(abi.encode(uAsset))`
 *      and the registry delegates to solmate's `CREATE3` library (deployer = `address(this)`), so
 *      the CREATE3 namespace is the registry's own address. Each credit address is therefore
 *      `CREATE3.getDeployed(keccak256(abi.encode(uAsset)))` and is fully determined by
 *      the registry address plus `uAsset` independent of constructor arguments such as `lzEndpoint`.
 *      Because GenesisCredit is a plain (non-initializable) OFT, the full contract bytecode is
 *      deployed in one CREATE3 call and its constructor runs in-line; no separate implementation
 *      provisioning or initialize step is needed.
 *
 *      Ownership: this registry is OZ `Ownable` (non-upgradeable, never-renounceable) and gates
 *      `deployCredit` behind `onlyOwner`.
 */
contract GenesisCreditRegistry is IGenesisCreditRegistry, NeverRenounceable {
    /// @notice LayerZero endpoint address baked into every deployed credit token.
    address public immutable lzEndpoint;

    /// @notice Registry of already-deployed credit tokens keyed by uAsset; address(0) means not deployed.
    mapping(address => address) private registry;

    /// @notice Constructs the registry: `lzEndpoint_` is baked into immutable state while `owner_`
    ///         becomes the initial Ownable owner (transferable; renunciation disabled).
    /// @param lzEndpoint_ LayerZero endpoint address forwarded to every credit constructor.
    /// @param owner_ Initial owner of this registry (gates `deployCredit`).
    constructor(address lzEndpoint_, address owner_) NeverRenounceable(owner_) {
        require(lzEndpoint_ != address(0), ZeroAddress());
        lzEndpoint = lzEndpoint_;
    }

    /// @inheritdoc IGenesisCreditRegistry
    function deployCredit(address uAsset, string calldata name, string calldata symbol, address delegate)
        external
        override
        onlyOwner
        returns (address credit)
    {
        require(uAsset != address(0), ZeroUAsset());
        require(delegate != address(0), ZeroDelegate());
        require(registry[uAsset] == address(0), AlreadyDeployed());

        // GenesisCredit is fixed at 18 decimals, so credit-path raw-unit 1:1 accounting only holds
        // when the uAsset is also 18 decimals. Reject non-18-dec uAssets at the creation boundary so
        // a 6-dec uAsset can never get a fixed-18-dec credit token whose raw units it would misread.
        uint8 uAssetDecimals = IERC20Metadata(uAsset).decimals();
        if (uAssetDecimals != 18) revert InvalidUAssetDecimals(uAssetDecimals, 18);

        // Salt is a pure function of uAsset -> CREATE3 address is deterministic and stable.
        bytes32 salt = _creditSalt(uAsset);
        // Constructor args appended to the creation code run in-line at CREATE3 deployment.
        bytes memory code =
            abi.encodePacked(type(GenesisCredit).creationCode, abi.encode(name, symbol, lzEndpoint, delegate));
        // Reentrancy is benign: deployCredit is onlyOwner, CREATE3.deploy transfers no value, and
        // registry[uAsset]==0 is enforced before deploy. A reentrant deploy with the same uAsset
        // also reverts: the same salt re-CREATE2s an existing address, so CREATE3.deploy fails.
        // Disable both detectors — slither anchors
        // reentrancy-no-eth on the external call line and reentrancy-events on the emit line.
        // slither-disable-next-line reentrancy-no-eth
        credit = CREATE3.deploy(salt, code, 0);

        registry[uAsset] = credit;
        // slither-disable-next-line reentrancy-events
        emit CreditDeployed(uAsset, credit);
    }

    /// @inheritdoc IGenesisCreditRegistry
    function predictCredit(address uAsset) public view override returns (address credit) {
        // CREATE3.getDeployed namespaces by deployer (this registry) and the uAsset-derived salt.
        return CREATE3.getDeployed(_creditSalt(uAsset));
    }

    /// @inheritdoc IGenesisCreditRegistry
    function creditOf(address uAsset) external view override returns (address credit) {
        return registry[uAsset];
    }

    /// @dev CREATE3 salt derived solely from `uAsset` so credit addresses stay deterministic.
    function _creditSalt(address uAsset) internal pure returns (bytes32) {
        return keccak256(abi.encode(uAsset));
    }
}
