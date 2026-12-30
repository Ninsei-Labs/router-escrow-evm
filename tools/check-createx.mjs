// Self-test for the CreateX salt and address helpers. Run: node tools/check-createx.mjs --self-test
import { CREATEX_RUNTIME_CODEHASH, create2Address, eventTopics, guardedSalt, keccakUtf8, rawSalt } from "./createx.mjs";

const assertEqual = (name, actual, expected) => {
  if (String(actual).toLowerCase() !== String(expected).toLowerCase()) {
    throw new Error(`${name}: got ${actual}, expected ${expected}`);
  }
  console.log(`ok ${name}`);
};

const deployer = "0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266";
const releaseId = "test-release-1";

// Vector produced by the Solidity DeployCreateX script and checked against real CreateX on a local anvil chain.
const factorySalt = rawSalt(deployer, releaseId, "NinseiEscrowFactory");
assertEqual("factory rawSalt", factorySalt, "0xf39fd6e51aad88f6f4ce6ab8827279cfffb9226600be40f3d629fbb9a3196e29");
const factoryGuarded = guardedSalt(deployer, factorySalt);
assertEqual("factory guardedSalt", factoryGuarded, "0x33c71a93b79b72457d677bb0b795e6f3015b7ecb102562f87a22269b86ad6875");
assertEqual(
  "create2 address vector",
  create2Address(factoryGuarded, keccakUtf8("dummy init")),
  "0xd88e303d4c5478f308c50cfbde2d7185ec0d97c2",
);
const registrySalt = rawSalt(deployer, releaseId, "NinseiMakerRegistry");
assertEqual("registry rawSalt", registrySalt, "0xf39fd6e51aad88f6f4ce6ab8827279cfffb9226600fd63c4edf88a439786b0b1");
assertEqual(
  "registry guardedSalt",
  guardedSalt(deployer, registrySalt),
  "0xcfa01175557337bdd18485d0a175cee777ca3404edafeddd453f3e42cb43a134",
);
assertEqual("CreateX code hash", CREATEX_RUNTIME_CODEHASH, "0xbd8a7ea8cfca7b4e5f5041d7d4b17bc317c5ce42cfbc42066a00cf26b43eb53f");
const topics = eventTopics();
assertEqual("ContractCreation(address,bytes32) topic", topics.withSalt, "0xb8fda7e00c6b06a2b54e58521bc5894fee35f1090e5a3bb6390bfe2b98b497f7");
assertEqual("ContractCreation(address) legacy topic", topics.legacy, "0x4db17dd5e4732fb6da34a148104a592783ca119a1e7bb8829eba6cbadef0b511");
console.log("createx: self-test passed");
