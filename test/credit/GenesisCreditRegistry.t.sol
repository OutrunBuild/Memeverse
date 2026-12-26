// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {Test} from "forge-std/Test.sol";
import {MockERC20} from "solmate/test/utils/mocks/MockERC20.sol";

import {GenesisCreditRegistry} from "../../src/credit/GenesisCreditRegistry.sol";
import {IGenesisCreditRegistry} from "../../src/credit/interfaces/IGenesisCreditRegistry.sol";
import {GenesisCredit} from "../../src/credit/GenesisCredit.sol";
import {NeverRenounceable} from "../../src/common/access/NeverRenounceable.sol";

/// @notice Minimal LayerZero endpoint stand-in supporting `setDelegate` (OFTCore constructor).
contract MockFactoryEndpoint {
    address public delegate;

    function setDelegate(address delegate_) external {
        delegate = delegate_;
    }
}

/// @title GenesisCreditRegistryTest
/// @notice Verifies CREATE3-based deterministic deployment, registry lookup, access control, and
///         that contracts produced by the registry are functional GenesisCredit instances.
contract GenesisCreditRegistryTest is Test {
    GenesisCreditRegistry internal factory;

    MockERC20 internal uAsset;
    MockERC20 internal otherUAsset;
    address internal delegate = makeAddr("delegate");

    MockFactoryEndpoint internal endpoint;

    /// @dev Selector of OZ Ownable.OwnableUnauthorizedAccount(address).
    bytes4 internal constant OwnableUnauthorizedAccountSelector = bytes4(0x118cdaa7);

    function setUp() public {
        endpoint = new MockFactoryEndpoint();
        uAsset = new MockERC20("UASSET", "UASSET", 18);
        otherUAsset = new MockERC20("OTHER", "OTHER", 18);
        factory = new GenesisCreditRegistry(address(endpoint), address(this));
    }

    /// @notice deployCredit lands at predictCredit and registers the credit in creditOf.
    function test_DeployCredit_CreatesAtDeterministicAddress() public {
        address predicted = factory.predictCredit(address(uAsset));
        assertTrue(predicted != address(0), "predict must be non-zero before deploy");

        vm.expectEmit(true, true, false, true);
        emit IGenesisCreditRegistry.CreditDeployed(address(uAsset), predicted);

        address deployed = factory.deployCredit(address(uAsset), "Credit UUSD", "crUUSD", delegate);

        assertEq(deployed, factory.predictCredit(address(uAsset)), "deployed must match predict");
        assertEq(factory.creditOf(address(uAsset)), deployed, "creditOf must record deployed address");
        assertTrue(deployed != address(0), "deployed must be non-zero");

        GenesisCredit credit = GenesisCredit(deployed);
        assertEq(credit.name(), "Credit UUSD", "name");
        assertEq(credit.symbol(), "crUUSD", "symbol");
        assertEq(credit.owner(), delegate, "owner/delegate");
    }

    /// @notice predictCredit is a pure function of (factory, uAsset) and never changes.
    function test_PredictCredit_StableAcrossCalls() public view {
        address p1 = factory.predictCredit(address(uAsset));
        address p2 = factory.predictCredit(address(uAsset));
        address p3 = factory.predictCredit(address(otherUAsset));

        assertEq(p1, p2, "same uAsset must predict same address");
        assertTrue(p1 != p3, "different uAsset must predict different address");
        assertTrue(p1 != address(0), "predict must be non-zero");
    }

    /// @notice Re-deploying the same uAsset reverts with AlreadyDeployed.
    function test_RevertWhen_DeployCreditAlreadyDeployed() public {
        factory.deployCredit(address(uAsset), "Credit", "crUUSD", delegate);

        vm.expectRevert(IGenesisCreditRegistry.AlreadyDeployed.selector);
        factory.deployCredit(address(uAsset), "Credit2", "crUUSD2", delegate);
    }

    /// @notice uAsset zero is rejected.
    function test_RevertWhen_DeployCreditZeroUAsset() public {
        vm.expectRevert(IGenesisCreditRegistry.ZeroUAsset.selector);
        factory.deployCredit(address(0), "Credit", "crUUSD", delegate);
    }

    /// @notice Non-18-dec uAsset is rejected at deploy time with InvalidUAssetDecimals.
    function test_RevertWhen_DeployCreditUAssetDecimalsNot18() public {
        MockERC20 usdc = new MockERC20("USDC", "USDC", 6);
        vm.expectRevert(
            abi.encodeWithSelector(IGenesisCreditRegistry.InvalidUAssetDecimals.selector, uint8(6), uint8(18))
        );
        factory.deployCredit(address(usdc), "Credit", "crUSDC", delegate);
    }

    /// @notice A non-contract uAsset fails metadata decoding before CREATE3 deployment.
    function test_RevertWhen_DeployCreditUAssetIsNotAContract() public {
        address nonContract = address(0x123456);
        assertEq(nonContract.code.length, 0);

        vm.expectRevert();
        factory.deployCredit(nonContract, "Credit", "crUUSD", delegate);

        assertEq(factory.creditOf(nonContract), address(0));
    }

    /// @notice A non-owner caller cannot deploy.
    function test_RevertWhen_DeployCreditByNonOwner() public {
        address attacker = makeAddr("attacker");
        vm.prank(attacker);
        vm.expectRevert(abi.encodePacked(OwnableUnauthorizedAccountSelector, abi.encode(attacker)));
        factory.deployCredit(address(uAsset), "Credit", "crUUSD", delegate);
    }

    /// @notice Zero-address delegate is rejected up front.
    function test_RevertWhen_DeployCreditZeroDelegate() public {
        vm.expectRevert(IGenesisCreditRegistry.ZeroDelegate.selector);
        factory.deployCredit(address(uAsset), "Credit", "crUUSD", address(0));

        assertEq(factory.creditOf(address(uAsset)), address(0), "nothing registered after revert");
        assertEq(factory.predictCredit(address(uAsset)).code.length, 0, "no orphan deployment at predicted address");
    }

    /// @notice Constructing the factory with a zero-address endpoint reverts.
    function test_RevertWhen_ConstructWithZeroEndpoint() public {
        vm.expectRevert(IGenesisCreditRegistry.ZeroAddress.selector);
        new GenesisCreditRegistry(address(0), address(this));
    }

    /// @notice Deployed credit behaves like a standalone GenesisCredit with isolated storage across siblings.
    function test_DeployedCredit_IsFunctional() public {
        address deployed = factory.deployCredit(address(uAsset), "Credit UUSD", "crUUSD", delegate);
        GenesisCredit credit = GenesisCredit(deployed);

        address minter = makeAddr("minter");
        address alice = makeAddr("alice");
        uint256 allocation = 100 ether;

        vm.prank(delegate);
        credit.setMintCap(minter, allocation);

        vm.prank(minter);
        credit.mint(alice, allocation);
        assertEq(credit.balanceOf(alice), allocation, "alice balance after mint");

        vm.prank(alice);
        credit.burn(allocation);
        assertEq(credit.balanceOf(alice), 0, "alice balance after burn");

        address otherDeployed = factory.deployCredit(address(otherUAsset), "Credit UETH", "crUETH", delegate);
        GenesisCredit otherCredit = GenesisCredit(otherDeployed);
        assertEq(otherCredit.balanceOf(alice), 0, "sibling instance must be isolated");
        assertEq(otherCredit.mintCap(minter), 0, "sibling mintCap must be isolated");
    }

    /// @notice renounceOwnership is permanently disabled.
    function test_RevertWhen_RenounceOwnership() public {
        vm.expectRevert(NeverRenounceable.OwnershipRenounceDisabled.selector);
        factory.renounceOwnership();
    }
}
