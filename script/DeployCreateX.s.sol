// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {NinseiEscrowFactory} from "../NinseiEscrowFactory.sol";
import {NinseiMakerRegistry} from "../NinseiMakerRegistry.sol";

/// @dev Minimal cheat-code interface, as in the other scripts: no external dependencies.
interface VmCreateX {
    function startBroadcast() external;
    function stopBroadcast() external;
    function envOr(string calldata name, bool defaultValue) external view returns (bool);
    function envString(string calldata name) external view returns (string memory);
}

/// @dev The subset of the canonical CreateX contract this script uses.
interface ICreateX {
    event ContractCreation(address indexed newContract, bytes32 indexed salt);

    function deployCreate2(bytes32 salt, bytes memory initCode) external payable returns (address newContract);

    function computeCreate2Address(bytes32 salt, bytes32 initCodeHash) external view returns (address computedAddress);
}

/// @title DeployCreateX - deterministic factory and optional registry through CreateX
/// @notice One build, one release id and one deployer produce the same factory, implementation, cashier and
/// registry addresses on every network. The raw salt is permissioned to the broadcast sender with cross-chain
/// redeploy protection off (byte 20 = 0x00), and the last 11 bytes name the release and contract.
/// @dev Run through tools/deploy-createx.mjs (or `forge script script/DeployCreateX.s.sol --account ... --sender
/// ...`). Dry-run without `--broadcast` first. `RELEASE_ID` is required; `DEPLOY_REGISTRY=true` adds the registry
/// for a network that has no reusable one.
contract DeployCreateX {
    VmCreateX private constant vm = VmCreateX(address(uint160(uint256(keccak256("hevm cheat code")))));
    address internal constant CREATEX = 0xba5Ed099633D3B313e4D5F7bdc1305d3c28ba5Ed;
    bytes32 internal constant CREATEX_CODEHASH = 0xbd8a7ea8cfca7b4e5f5041d7d4b17bc317c5ce42cfbc42066a00cf26b43eb53f;

    function run()
        external
        returns (
            address factory,
            address registry,
            address cashier,
            bytes32 factorySalt,
            bytes32 factoryGuardedSalt,
            bytes32 registrySalt,
            bytes32 registryGuardedSalt
        )
    {
        require(CREATEX.code.length > 0 && CREATEX.codehash == CREATEX_CODEHASH, "CreateX code mismatch");
        string memory releaseId = vm.envString("RELEASE_ID");
        require(bytes(releaseId).length > 0, "RELEASE_ID is empty");
        bool alsoRegistry = vm.envOr("DEPLOY_REGISTRY", false);
        address deployer = msg.sender;

        factorySalt = rawSalt(deployer, releaseId, "NinseiEscrowFactory");
        factoryGuardedSalt = guardedSalt(deployer, factorySalt);
        bytes memory factoryInitCode = type(NinseiEscrowFactory).creationCode;
        address predictedFactory = create2Address(factoryGuardedSalt, keccak256(factoryInitCode));
        require(
            _createXAddress(factoryGuardedSalt, keccak256(factoryInitCode)) == predictedFactory,
            "CreateX prediction differs"
        );
        require(predictedFactory.code.length == 0, "factory already deployed");

        bytes memory registryInitCode;
        address predictedRegistry;
        if (alsoRegistry) {
            registrySalt = rawSalt(deployer, releaseId, "NinseiMakerRegistry");
            registryGuardedSalt = guardedSalt(deployer, registrySalt);
            registryInitCode = type(NinseiMakerRegistry).creationCode;
            predictedRegistry = create2Address(registryGuardedSalt, keccak256(registryInitCode));
            require(
                _createXAddress(registryGuardedSalt, keccak256(registryInitCode)) == predictedRegistry,
                "CreateX registry prediction differs"
            );
            require(predictedRegistry.code.length == 0, "registry already deployed");
        }

        vm.startBroadcast();
        address actualFactory = ICreateX(CREATEX).deployCreate2(factorySalt, factoryInitCode);
        address actualRegistry;
        if (alsoRegistry) {
            actualRegistry = ICreateX(CREATEX).deployCreate2(registrySalt, registryInitCode);
        }
        vm.stopBroadcast();

        require(actualFactory == predictedFactory, "factory address differs from prediction");
        if (alsoRegistry) {
            require(actualRegistry == predictedRegistry, "registry address differs from prediction");
            registry = actualRegistry;
        }
        factory = actualFactory;
        cashier = NinseiEscrowFactory(factory).cashier();
    }

    /// @dev Raw permissioned CreateX salt: deployer (20 bytes) || 0x00 (no cross-chain flag) || release tail.
    function rawSalt(address deployer, string memory releaseId, string memory contractName)
        public
        pure
        returns (bytes32)
    {
        bytes11 tail = bytes11(keccak256(abi.encodePacked(releaseId, contractName)));
        return bytes32(abi.encodePacked(bytes20(deployer), bytes1(0x00), tail));
    }

    /// @dev CreateX `_guard` for MsgSender + False: keccak256(abi.encode(deployer, rawSalt)).
    function guardedSalt(address deployer, bytes32 salt) public pure returns (bytes32) {
        return keccak256(abi.encode(deployer, salt));
    }

    /// @dev The CREATE2 address CreateX produces for a guarded salt and an init-code hash.
    function create2Address(bytes32 guard, bytes32 initCodeHash) public pure returns (address) {
        return address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), CREATEX, guard, initCodeHash)))));
    }

    function _createXAddress(bytes32 guard, bytes32 initCodeHash) private view returns (address) {
        return ICreateX(CREATEX).computeCreate2Address(guard, initCodeHash);
    }
}
