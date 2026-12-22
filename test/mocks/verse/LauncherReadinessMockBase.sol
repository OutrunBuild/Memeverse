// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import {IMemeverseLauncher} from "../../../src/verse/interfaces/IMemeverseLauncher.sol";

/// @notice Shared launcher mock for script readiness tests.
/// @dev Owns the fields that back the production `getLauncherContracts()` view and the
/// `_requireSwapReady` / `_requireDeploymentReady` paths in `MemeverseScript`. Derived mocks
/// supply their own constructors, fund-metadata storage, and any extra setters their test
/// suite needs. The four delegate/reader slots (`launchImpl`, `settlementImpl`,
/// `feePreviewReader`, `liquidityImpl`) are not consumed by readiness and are returned as zero.
contract LauncherReadinessMockBase {
    address public owner;
    address internal memeverseRegistrar;
    address internal memeverseProxyDeployer;
    address internal yieldDispatcher;
    address internal lzEndpointRegistry;
    address public polend;
    address internal polSplitter;
    address internal memeverseSwapRouter;
    address internal memeverseUniswapHook;

    function setOwner(address owner_) external {
        owner = owner_;
    }

    function setLzEndpointRegistry(address lzEndpointRegistry_) external {
        lzEndpointRegistry = lzEndpointRegistry_;
    }

    function setMemeverseSwapRouter(address router_) external {
        memeverseSwapRouter = router_;
    }

    function setMemeverseUniswapHook(address hook_) external {
        memeverseUniswapHook = hook_;
    }

    /// @dev Returns a struct literal — every field of `LauncherContracts` is named explicitly.
    /// When the struct gains a new field, the Solidity compiler will reject this initializer and
    /// force the mock to be updated alongside the production struct (preventing a repeat of the
    /// 9985d46 regression where two mocks silently fell out of sync with the struct).
    function getLauncherContracts() external view returns (IMemeverseLauncher.LauncherContracts memory) {
        return IMemeverseLauncher.LauncherContracts({
            localLzEndpoint: address(0),
            lzEndpointRegistry: lzEndpointRegistry,
            yieldDispatcher: yieldDispatcher,
            memeverseRegistrar: memeverseRegistrar,
            memeverseProxyDeployer: memeverseProxyDeployer,
            memeverseSwapRouter: memeverseSwapRouter,
            polSplitter: polSplitter,
            launchImpl: address(0),
            memeverseUniswapHook: memeverseUniswapHook,
            settlementImpl: address(0),
            feePreviewReader: address(0),
            liquidityImpl: address(0)
        });
    }

    /// @dev Unnamed return parameters: the named form would shadow the `memeverseUniswapHook` / `polSplitter`
    ///      state vars backing this mock's view.
    function getCanonicalSwapDependencies() external view returns (address, address) {
        return (memeverseUniswapHook, polSplitter);
    }
}
