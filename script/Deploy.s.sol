// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {NinseiEscrowFactory} from "../NinseiEscrowFactory.sol";
import {NinseiMakerRegistry} from "../NinseiMakerRegistry.sol";
import {NinseiFeeVault} from "../NinseiFeeVault.sol";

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
/// THE FACTORY DOES NOT MINT THE CASHIER (#103): the cashier address arrives in the QUOTE itself (field `cashier`)
/// and is part of `termsHash`. What is deployed here is ONE interface cashier - the very address the interface
/// names in quotes, so that the fee from all makers is collected in one place.
///
/// Run (dry-run):
///   forge script mvp/contracts/script/Deploy.s.sol --rpc-url <rpc> --sender <address>
/// Real deployment:
///   DEPLOY_REGISTRY=true forge script mvp/contracts/script/Deploy.s.sol \
///     --rpc-url <rpc> --account testnet-deployer --sender <address> --broadcast
contract Deploy {
    Vm private constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    /// @return factory the escrow factory address (written into the frontend and the node)
    function run() external returns (address factory, address registry, address cashier) {
        bool alsoRegistry = vm.envOr("DEPLOY_REGISTRY", false);
        vm.startBroadcast();
        factory = address(new NinseiEscrowFactory());
        // THE INTERFACE CASHIER: one for all makers, ownerless, credited per recipient. Its address goes
        // into the quote (field `cashier`), not taken from the factory.
        cashier = address(new NinseiFeeVault());
        if (alsoRegistry) {
            registry = address(new NinseiMakerRegistry());
        }
        vm.stopBroadcast();
    }
}
