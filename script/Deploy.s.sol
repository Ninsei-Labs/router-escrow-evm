// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {NinseiEscrowFactory} from "../NinseiEscrowFactory.sol";
import {NinseiMakerRegistry} from "../NinseiMakerRegistry.sol";

/// @dev A minimal Foundry cheat-code interface. Declared here rather than taken from forge-std, by the same
/// rule as in the tests: the project has zero external dependencies, scripts included.
interface Vm {
    function startBroadcast() external;
    function stopBroadcast() external;
    function envOr(string calldata name, bool defaultValue) external view returns (bool);
}

/// @title Deployment: the escrow factory and (optionally) the maker registry
///
/// WHAT CHANGED. The fee router is gone: the rate and the recipient are now part of the SIGNED order conditions
/// (decision #76), so the factory has nothing and no reason to configure - it deploys without arguments.
/// THE FACTORY OWNS THE CASHIER. Its constructor deploys ONE NinseiFeeVault and exposes it as `cashier()`; an
/// escrow refuses a quote that names any other address, so a look-alike vault with crafted storage cannot make a
/// claim revert (#53 item 1). The deploy script reads the vault from the factory instead of deploying a second one.
///
/// Run (dry-run):
///   forge script mvp/contracts/script/Deploy.s.sol --rpc-url <rpc> --sender <address>
/// Real deployment:
///   DEPLOY_REGISTRY=true forge script mvp/contracts/script/Deploy.s.sol \
///     --rpc-url <rpc> --account testnet-deployer --sender <address> --broadcast
///
/// AN ORDINARY RELEASE DOES NOT DEPLOY THE REGISTRY. The `deploy` workflow keeps the network's existing registry
/// and its maker records; it sets `DEPLOY_REGISTRY=true` only when the network has no reusable manifest. A manual
/// `registry=true` run is the explicit replacement path and needs a record migration.
contract Deploy {
    Vm private constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    /// @return factory the escrow factory address (written into the frontend and the node)
    function run() external returns (address factory, address registry, address cashier) {
        bool alsoRegistry = vm.envOr("DEPLOY_REGISTRY", false);
        vm.startBroadcast();
        NinseiEscrowFactory escrowFactory = new NinseiEscrowFactory();
        factory = address(escrowFactory);
        cashier = escrowFactory.cashier();
        if (alsoRegistry) {
            registry = address(new NinseiMakerRegistry());
        }
        vm.stopBroadcast();
    }
}
