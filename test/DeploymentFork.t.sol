// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {NinseiEscrowFactory} from "../NinseiEscrowFactory.sol";

interface IArbSys {
    function arbBlockNumber() external view returns (uint256);
}

interface IForkVm {
    function createSelectFork(string calldata url, uint256 blockNumber) external returns (uint256);
    function envOr(string calldata name, string calldata defaultValue) external view returns (string memory);
    function skip(bool skipTest) external;
    function readFile(string calldata path) external view returns (string memory);
    function parseJsonAddress(string calldata json, string calldata key) external pure returns (address);
    function parseJsonString(string calldata json, string calldata key) external pure returns (string memory);
    function parseJsonBytes32(string calldata json, string calldata key) external pure returns (bytes32);
    function parseUint(string calldata value) external pure returns (uint256);
}

/// @title DeploymentForkTest - the published testnet manifest against a pinned chain block
/// @dev Run with ARBITRUM_SEPOLIA_ARCHIVE_RPC_URL set. Without it the test is skipped, not failed: a public PR does not
/// need an RPC secret to compile the contract suite.
contract DeploymentForkTest {
    IForkVm private constant VM = IForkVm(0x7109709ECfa91a80626fF3989D68f67F5b1DD12D);
    IArbSys private constant ARBSYS = IArbSys(0x0000000000000000000000000000000000000064);
    string private constant MANIFEST = "deployments/evm/arbitrum-sepolia.json";

    function testManifestMatchesPinnedDeployment() public {
        string memory rpcUrl = VM.envOr("ARBITRUM_SEPOLIA_ARCHIVE_RPC_URL", string(""));
        if (bytes(rpcUrl).length == 0) {
            VM.skip(true);
            return;
        }

        string memory json = VM.readFile(MANIFEST);
        uint256 blockNumber = VM.parseUint(VM.parseJsonString(json, ".anchor.value"));
        address factoryAddress = VM.parseJsonAddress(json, ".artifacts.factory.address");
        address cashier = VM.parseJsonAddress(json, ".artifacts.cashier.address");
        address registry = VM.parseJsonAddress(json, ".artifacts.registry.address");
        address implementation = VM.parseJsonAddress(json, ".artifacts.implementation.address");
        bytes32 factoryCodeHash = VM.parseJsonBytes32(json, ".artifacts.factory.codeHash");
        bytes32 implementationCodeHash = VM.parseJsonBytes32(json, ".artifacts.implementation.codeHash");

        VM.createSelectFork(rpcUrl, blockNumber);
        require(ARBSYS.arbBlockNumber() == blockNumber, "fork moved off the pinned block");

        require(factoryAddress.codehash == factoryCodeHash, "factory code hash differs from the manifest");
        require(implementation.codehash == implementationCodeHash, "implementation code hash differs from the manifest");
        require(registry.code.length != 0, "registry has no code at the pinned block");

        NinseiEscrowFactory factory = NinseiEscrowFactory(payable(factoryAddress));
        require(factory.cashier() == cashier, "cashier differs from the manifest");
        require(factory.implementation() == implementation, "implementation address differs from the manifest");
        require(
            factory.implementationCodeHash() == implementationCodeHash, "factory code hash differs from the manifest"
        );
    }
}
