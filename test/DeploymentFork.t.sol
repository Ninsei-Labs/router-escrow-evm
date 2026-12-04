// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {NinseiEscrowFactory} from "../NinseiEscrowFactory.sol";

interface IForkVm {
    function createSelectFork(string calldata url, uint256 blockNumber) external returns (uint256);
    function envOr(string calldata name, string calldata defaultValue) external view returns (string memory);
    function skip(bool skipTest) external;
}

/// @title DeploymentForkTest - the published testnet manifest against a pinned chain block
/// @dev Run with ARBITRUM_SEPOLIA_ARCHIVE_RPC_URL set. Without it the test is skipped, not failed: a public PR does not
/// need an RPC secret to compile the contract suite.
contract DeploymentForkTest {
    IForkVm private constant VM = IForkVm(0x7109709ECfa91a80626fF3989D68f67F5b1DD12D);

    // deployments/evm/arbitrum-sepolia.json, release contracts-testnet-2026.11.04.
    uint256 private constant BLOCK = 326005419;
    address private constant FACTORY = 0x245D3A4ac4b98D713f6C5130B56CD5d550F8cEFe;
    address private constant CASHIER = 0x40515449159EfbCb5eF5eB9e2E08ba432E150a1C;
    address private constant REGISTRY = 0x92191Dc3517E15DB6468628b1a493576728A9798;
    address private constant IMPLEMENTATION = 0xF88658b53FcB965E580638bbFe048E8f587d6D11;
    bytes32 private constant FACTORY_CODE_HASH = 0x1fdfa1c922f660506243cab4c889aa83e22ce27d818bac9c5e4ecbccbdd04906;
    bytes32 private constant IMPLEMENTATION_CODE_HASH =
        0x7020a1017adbb4d4ce4710f7c632d48a5469a6f3076608e77d5675dee125653c;

    function testManifestMatchesPinnedDeployment() public {
        string memory rpcUrl = VM.envOr("ARBITRUM_SEPOLIA_ARCHIVE_RPC_URL", string(""));
        if (bytes(rpcUrl).length == 0) {
            VM.skip(true);
            return;
        }

        VM.createSelectFork(rpcUrl, BLOCK);
        require(block.number == BLOCK, "fork moved off the pinned block");

        require(FACTORY.codehash == FACTORY_CODE_HASH, "factory code hash differs from the manifest");
        require(
            IMPLEMENTATION.codehash == IMPLEMENTATION_CODE_HASH, "implementation code hash differs from the manifest"
        );
        require(REGISTRY.code.length != 0, "registry has no code at the pinned block");

        NinseiEscrowFactory factory = NinseiEscrowFactory(FACTORY);
        require(factory.cashier() == CASHIER, "cashier differs from the manifest");
        require(factory.implementation() == IMPLEMENTATION, "implementation address differs from the manifest");
        require(
            factory.implementationCodeHash() == IMPLEMENTATION_CODE_HASH, "factory code hash differs from the manifest"
        );
    }
}
