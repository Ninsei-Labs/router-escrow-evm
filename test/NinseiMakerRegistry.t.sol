// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {NinseiMakerRegistry} from "../NinseiMakerRegistry.sol";

/// @dev A minimal Foundry cheat-code interface. Declared here rather than taken from forge-std, deliberately:
/// the "zero dependencies" rule applies to the tests too - an extra submodule in the repository is not needed.
interface Vm {
    function prank(address who) external;
    function expectRevert(bytes4 selector) external;
    /// @dev EIP-712 signature: private key -> (v, r, s) over the given body. THIS is how we check that the
    /// signature was made by a real wallet rather than "looks like a signature".
    function sign(uint256 privateKey, bytes32 digest) external returns (uint8 v, bytes32 r, bytes32 s);
    /// @dev The address for a private key: this is how the provider's wallet and a delegated key get their addresses.
    function addr(uint256 privateKey) external returns (address);
    /// @dev Chain-id switch: a signature made for another network must be rejected.
    function chainId(uint256 newChainId) external;

    /// @dev The event log: a client must be able to rebuild the registry state from events, and that is checked.
    struct Log {
        bytes32[] topics;
        bytes data;
        address emitter;
    }
    function recordLogs() external;
    function getRecordedLogs() external returns (Log[] memory);
    /// @dev Put contract code at a fixed address: this way the signature body is checked against a vector
    /// that does not depend on the address handed out by the deployment in this test.
    function etch(address target, bytes calldata code) external;
}

/// @dev NINSEI MAKER REGISTRY: one question - whose quote key this is - and an answer verifiable on chain.
/// Checked: registration (provider = msg.sender), delegation with an EIP-712 wallet signature, rejection of a
/// foreign wallet's signature, of a foreign registry and of a foreign network, the INABILITY TO REPLAY an old
/// signature after a key is revoked, the cap of 8, a key being barred from two providers, instant revocation by
/// the wallet only, and that a leaked quote key can neither add nor remove keys nor register as a provider.
contract NinseiMakerRegistryTest {
    Vm private constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    uint256 private constant PROVIDER_PK = 0xA11CE;
    uint256 private constant PROVIDER2_PK = 0xB0B;
    uint256 private constant LEAKED_PK = 0xC0FFEE;
    uint256 private constant STRANGER_PK = 0xDEAD;

    /// @dev The wallet addresses are derived from the private keys by a cheat code: the signature must match the address.
    address private PROVIDER;
    address private PROVIDER2;
    /// @dev A delegated key that has "leaked": it has a private key, so it can sign.
    address private LEAKED;
    address private STRANGER;

    /// @dev The quote keys the checks work with. Each has a private key, because the registry now requires the
    /// DELEGATED KEY itself to sign the consent; the addresses are derived in setUp.
    uint256 private constant KEY1_PK = 0x1001;
    uint256 private constant KEY2_PK = 0x1002;
    uint256 private constant KEY3_PK = 0x1003;
    uint256 private constant KEY4_PK = 0x1004;
    uint256 private constant KEY5_PK = 0x1005;
    uint256 private constant KEY6_PK = 0x1006;
    uint256 private constant KEY7_PK = 0x1007;
    uint256 private constant KEY8_PK = 0x1008;
    uint256 private constant KEY9_PK = 0x1009;
    address private KEY1;
    address private KEY2;
    address private KEY3;
    address private KEY4;
    address private KEY5;
    address private KEY6;
    address private KEY7;
    address private KEY8;
    address private KEY9;

    string private constant ENDPOINT = "https://maker.example/rfq";
    /// @dev THE FACTORY the provider names as their own in the record. The registry does NOT check it - it only stores it.
    address private constant FACTORY = address(0xFAB1);

    NinseiMakerRegistry private registry;

    function setUp() public {
        PROVIDER = vm.addr(PROVIDER_PK);
        PROVIDER2 = vm.addr(PROVIDER2_PK);
        LEAKED = vm.addr(LEAKED_PK);
        STRANGER = vm.addr(STRANGER_PK);
        KEY1 = vm.addr(KEY1_PK);
        KEY2 = vm.addr(KEY2_PK);
        KEY3 = vm.addr(KEY3_PK);
        KEY4 = vm.addr(KEY4_PK);
        KEY5 = vm.addr(KEY5_PK);
        KEY6 = vm.addr(KEY6_PK);
        KEY7 = vm.addr(KEY7_PK);
        KEY8 = vm.addr(KEY8_PK);
        KEY9 = vm.addr(KEY9_PK);
        registry = new NinseiMakerRegistry();
    }

    // --- helpers ------------------------------------------------------------------------

    function setDefault(address provider, string memory endpoint) private {
        vm.prank(provider);
        registry.set(endpoint, keccak256("meta"), 6, FACTORY);
    }

    function setDefault(address provider) private {
        setDefault(provider, ENDPOINT);
    }

    /// @dev A key-delegation signature computed over the domain of a SPECIFIC registry.
    function makeProofOn(NinseiMakerRegistry reg, uint256 pk, address provider, address key, uint256 nonce_)
        private
        returns (bytes memory)
    {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, reg.quoteKeyDigest(provider, key, nonce_));
        return abi.encodePacked(r, s, v);
    }

    /// @dev A signature over the default registry's domain, at the provider's CURRENT nonce.
    function makeProof(uint256 pk, address provider, address key) private returns (bytes memory) {
        return makeProofOn(registry, pk, provider, key, registry.nonce(provider));
    }

    /// @dev Add a key the way the maker node itself does: the delegated key signs at the current nonce.
    function addKey(address provider, uint256 keyPk) private {
        address key = vm.addr(keyPk);
        bytes memory proof = makeProof(keyPk, provider, key);
        vm.prank(provider);
        registry.addQuoteKey(key, proof);
    }

    function addKeys1to7(address provider) private {
        addKey(provider, KEY1_PK);
        addKey(provider, KEY2_PK);
        addKey(provider, KEY3_PK);
        addKey(provider, KEY4_PK);
        addKey(provider, KEY5_PK);
        addKey(provider, KEY6_PK);
        addKey(provider, KEY7_PK);
    }

    // --- registration -------------------------------------------------------------------

    function testSetCreatesRecordAndProviderConfirmsItself() public {
        require(registry.providerOf(PROVIDER) == address(0), "before set nobody confirms anything");
        setDefault(PROVIDER);

        NinseiMakerRegistry.Record memory r = registry.recordOf(PROVIDER);
        require(r.exists, "the record must exist");
        require(keccak256(bytes(r.endpoint)) == keccak256(bytes(ENDPOINT)), "the endpoint must be stored");
        require(r.metaHash == keccak256("meta"), "the meta hash must be stored");
        require(r.protocolVersion == 6, "the protocol version must be stored");
        require(r.factory == FACTORY, "the factory named by the provider must be stored");
        require(registry.factoryOf(PROVIDER) == FACTORY, "factoryOf must answer the named factory");

        // A PROVIDER VOUCHES FOR ITSELF WITH A RECORD, while an address without a record does not.
        require(registry.providerOf(PROVIDER) == PROVIDER, "a registered provider confirms itself");
        require(registry.providerOf(STRANGER) == address(0), "an address without a record confirms nothing");
        require(registry.providerOf(address(0)) == address(0), "the zero address confirms nothing");
        require(registry.keyCountOf(PROVIDER) == 0, "a fresh record carries no keys");
        require(registry.nonce(PROVIDER) == 0, "registration alone does not move the nonce");
    }

    /// @dev THE FACTORY IS MANDATORY, and the zero address is rejected: without it a client has nothing to
    /// check the factory code against, and "no obligation to have a factory OF YOUR OWN" only means that OURS may be named - but one must be named (#103).
    function testZeroFactoryIsRejectedAndFactoryIsRecorded() public {
        require(registry.factoryOf(STRANGER) == address(0), "an address without a record names no factory");

        vm.prank(PROVIDER);
        vm.expectRevert(NinseiMakerRegistry.ZeroFactory.selector);
        registry.set(ENDPOINT, keccak256("meta"), 6, address(0));
        require(!registry.recordOf(PROVIDER).exists, "a rejected set must leave no record");

        // OUR factory as the provider's choice: the registry accepts it, not distinguishing it from a foreign one.
        address ours = address(0x0A11CE);
        vm.prank(PROVIDER);
        registry.set(ENDPOINT, keccak256("meta"), 6, ours);
        require(registry.factoryOf(PROVIDER) == ours, "the factory is read back");
        require(registry.recordOf(PROVIDER).factory == ours, "and it is part of the record");
    }

    function testSetUpdatesRecordWithoutTouchingKeysOrNonce() public {
        setDefault(PROVIDER);
        addKey(PROVIDER, KEY1_PK);
        require(registry.nonce(PROVIDER) == 1, "adding a key moves the nonce");

        setDefault(PROVIDER, "https://maker.example/v2");
        NinseiMakerRegistry.Record memory r = registry.recordOf(PROVIDER);
        require(keccak256(bytes(r.endpoint)) == keccak256(bytes("https://maker.example/v2")), "the endpoint updates");
        require(r.protocolVersion == 6, "the record fields update together");
        require(registry.providerOf(KEY1) == PROVIDER, "an update must keep the keys");
        require(registry.keyCountOf(PROVIDER) == 1, "the key count must survive an update");
        require(registry.nonce(PROVIDER) == 1, "an update does not change the key set, so the nonce stays");
    }

    /// @dev THE ENDPOINT LENGTH CAP. It exists so that registration gas is bounded: the record is read by
    /// every client, and the registry has no owner who could clean up a pathological string.
    function testEndpointLengthIsCappedAt256Bytes() public {
        bytes memory exactly = new bytes(256);
        bytes memory over = new bytes(257);

        vm.prank(PROVIDER);
        registry.set(string(exactly), bytes32(0), 0, FACTORY);
        require(registry.recordOf(PROVIDER).exists, "exactly at the cap must be accepted");

        vm.prank(PROVIDER);
        vm.expectRevert(NinseiMakerRegistry.EndpointTooLong.selector);
        registry.set(string(over), bytes32(0), 0, FACTORY);
        require(registry.recordOf(PROVIDER).exists, "a rejected update must not erase the record");
    }

    // --- delegation (happy path) ---------------------------------------------------------

    function testAddQuoteKeyHappyPath() public {
        setDefault(PROVIDER);
        addKey(PROVIDER, KEY1_PK);

        require(registry.providerOf(KEY1) == PROVIDER, "the key must resolve to its provider");
        require(registry.providerOf(PROVIDER) == PROVIDER, "the provider still confirms itself");
        require(registry.keyCountOf(PROVIDER) == 1, "exactly one key");
        address[] memory keys = registry.keysOf(PROVIDER);
        require(keys.length == 1 && keys[0] == KEY1, "the key list must carry the key");
        require(registry.nonce(PROVIDER) == 1, "the nonce must move on every key-set change");
        require(registry.recordOf(PROVIDER).exists, "the record is untouched by delegation");
    }

    /// @dev THE PROVIDER'S OWN SIGNATURE IS NOT CONSENT FROM THE KEY (#33). Before this rule a provider could
    /// reserve any fresh wallet as their quote key; that wallet could neither register nor revoke it.
    function testProviderCannotAttachAKeyWithoutItsSignature() public {
        setDefault(PROVIDER);
        bytes memory proof = makeProof(PROVIDER_PK, PROVIDER, KEY1);
        vm.prank(PROVIDER);
        vm.expectRevert(NinseiMakerRegistry.BadProof.selector);
        registry.addQuoteKey(KEY1, proof);
        require(registry.providerOf(KEY1) == address(0), "a key without its own signature must not land");
        require(registry.keyCountOf(PROVIDER) == 0, "the key set must stay empty");
    }

    function testCapIsEightAndTheNinthKeyIsRejected() public {
        setDefault(PROVIDER);
        addKeys1to7(PROVIDER);
        addKey(PROVIDER, KEY8_PK);
        require(registry.keyCountOf(PROVIDER) == 8, "eight keys must be accepted");
        require(registry.nonce(PROVIDER) == 8, "eight additions, eight nonce steps");

        bytes memory proof = makeProof(KEY9_PK, PROVIDER, KEY9);
        vm.prank(PROVIDER);
        vm.expectRevert(NinseiMakerRegistry.TooManyKeys.selector);
        registry.addQuoteKey(KEY9, proof);
        require(registry.providerOf(KEY9) == address(0), "the ninth key must not land");
        require(registry.keyCountOf(PROVIDER) == 8, "the cap holds");

        // Revocation frees a slot: the cap is a bound on the set, not a lifetime counter.
        vm.prank(PROVIDER);
        registry.removeQuoteKey(KEY1);
        addKey(PROVIDER, KEY9_PK);
        require(registry.providerOf(KEY9) == PROVIDER, "after revocation a new key fits again");
    }

    function testProviderCannotRegisterItselfAsItsOwnKey() public {
        setDefault(PROVIDER);
        // The provider is always valid on their own: there is nothing to register as their own key.
        vm.prank(PROVIDER);
        vm.expectRevert(NinseiMakerRegistry.ProviderNeedNotRegister.selector);
        registry.addQuoteKey(PROVIDER, "");
    }

    function testAddQuoteKeyRequiresARecord() public {
        vm.prank(STRANGER);
        vm.expectRevert(NinseiMakerRegistry.NoRecord.selector);
        registry.addQuoteKey(KEY1, "");
        require(registry.providerOf(KEY1) == address(0), "no record means no delegation");
    }

    function testRepeatAddIsRefused() public {
        setDefault(PROVIDER);
        addKey(PROVIDER, KEY1_PK);
        bytes memory proof = makeProof(KEY1_PK, PROVIDER, KEY1);
        vm.prank(PROVIDER);
        vm.expectRevert(NinseiMakerRegistry.KeyAlreadyAdded.selector);
        registry.addQuoteKey(KEY1, proof);
    }

    function testKeyOwnedByAnotherProviderIsRefused() public {
        setDefault(PROVIDER);
        setDefault(PROVIDER2);
        addKey(PROVIDER, KEY1_PK);

        bytes memory proof = makeProof(KEY1_PK, PROVIDER2, KEY1);
        vm.prank(PROVIDER2);
        vm.expectRevert(NinseiMakerRegistry.KeyTaken.selector);
        registry.addQuoteKey(KEY1, proof);
        require(registry.providerOf(KEY1) == PROVIDER, "the first owner keeps the key");
    }

    /// @dev A registered provider is a maker for themselves, and cannot be another provider's key:
    /// otherwise `providerOf` would give two different answers for one address.
    function testRegisteredProviderCannotBecomeAKey() public {
        setDefault(PROVIDER);
        setDefault(PROVIDER2);
        bytes memory proof = makeProof(PROVIDER_PK, PROVIDER2, PROVIDER);
        vm.prank(PROVIDER2);
        vm.expectRevert(NinseiMakerRegistry.KeyTaken.selector);
        registry.addQuoteKey(PROVIDER, proof);
    }

    /// @dev And the converse: a delegated key cannot itself open a provider record.
    function testDelegatedKeyCannotRegisterAsProvider() public {
        setDefault(PROVIDER);
        addKey(PROVIDER, KEY1_PK);
        vm.prank(KEY1);
        vm.expectRevert(NinseiMakerRegistry.AlreadyAQuoteKey.selector);
        registry.set("https://rogue.example", bytes32(0), 0, FACTORY);
    }

    // --- signature: foreign wallet, foreign registry, foreign network, old nonce --------------

    function testProofFromAnotherWalletIsRefused() public {
        setDefault(PROVIDER);
        // The signature was made, but by ANOTHER wallet: the chain checks the signer against the provider.
        bytes memory proof = makeProof(STRANGER_PK, PROVIDER, KEY1);
        vm.prank(PROVIDER);
        vm.expectRevert(NinseiMakerRegistry.BadProof.selector);
        registry.addQuoteKey(KEY1, proof);
        require(registry.providerOf(KEY1) == address(0), "a foreign signature must not delegate");
    }

    /// @dev A signature made for ANOTHER registry address: `verifyingContract` is part of the domain, so a
    /// signature of one registry is no good in another.
    function testProofForAnotherRegistryIsRefused() public {
        setDefault(PROVIDER);
        NinseiMakerRegistry other = new NinseiMakerRegistry();
        bytes memory proof = makeProofOn(other, KEY1_PK, PROVIDER, KEY1, registry.nonce(PROVIDER));
        vm.prank(PROVIDER);
        vm.expectRevert(NinseiMakerRegistry.BadProof.selector);
        registry.addQuoteKey(KEY1, proof);
    }

    /// @dev A signature made FOR ANOTHER NETWORK: `chainId` is live rather than cached, so a network change
    /// devalues the signature - including on a fork.
    function testProofForAnotherChainIdIsRefused() public {
        setDefault(PROVIDER);
        vm.chainId(11155111); // sepolia
        bytes memory proof = makeProof(KEY1_PK, PROVIDER, KEY1);
        vm.chainId(42161); // arbitrum one
        vm.prank(PROVIDER);
        vm.expectRevert(NinseiMakerRegistry.BadProof.selector);
        registry.addQuoteKey(KEY1, proof);
    }

    function testProofWithAStaleNonceIsRefused() public {
        setDefault(PROVIDER);
        addKey(PROVIDER, KEY1_PK); // nonce -> 1
        // The signature for KEY2 was made at nonce 0, but it has already been spent.
        bytes memory proof = makeProofOn(registry, KEY2_PK, PROVIDER, KEY2, 0);
        vm.prank(PROVIDER);
        vm.expectRevert(NinseiMakerRegistry.BadProof.selector);
        registry.addQuoteKey(KEY2, proof);
    }

    /// @dev THE MAIN ANTI-REPLAY CHECK. The key was added by a signature at nonce 0, then revoked. THE SAME
    /// signature is presented again - and must be rejected, otherwise revoking the key would mean nothing: the
    /// key would return to the set via the very signature that had already been used once. This rests on the nonce,
    /// which grows on every change of the set, and on checking the signature against the CURRENT nonce.
    function testOldProofCannotReplayAfterKeyRevocation() public {
        setDefault(PROVIDER);
        bytes memory proof = makeProofOn(registry, KEY1_PK, PROVIDER, KEY1, 0);

        vm.prank(PROVIDER);
        registry.addQuoteKey(KEY1, proof);
        require(registry.providerOf(KEY1) == PROVIDER, "the key is delegated");
        require(registry.nonce(PROVIDER) == 1, "the nonce moved past the used proof");

        vm.prank(PROVIDER);
        registry.removeQuoteKey(KEY1);
        require(registry.providerOf(KEY1) == address(0), "the revoked key stops confirming");
        require(registry.nonce(PROVIDER) == 2, "revocation moves the nonce too");

        // Replay: the very same signature. Nonce 0 is no longer current - the key cannot be added.
        vm.prank(PROVIDER);
        vm.expectRevert(NinseiMakerRegistry.BadProof.selector);
        registry.addQuoteKey(KEY1, proof);
        require(registry.providerOf(KEY1) == address(0), "the replay must not resurrect the key");
        require(registry.keyCountOf(PROVIDER) == 0, "the key set stays empty");
    }

    function testProofShapeIsChecked() public {
        setDefault(PROVIDER);
        vm.prank(PROVIDER);
        vm.expectRevert(NinseiMakerRegistry.BadProof.selector);
        registry.addQuoteKey(KEY1, "0x1234"); // not 65 bytes
        vm.prank(PROVIDER);
        vm.expectRevert(NinseiMakerRegistry.BadProof.selector);
        registry.addQuoteKey(KEY1, "");
    }

    // --- revocation and the bounds of rights ------------------------------------------------

    function testOnlyProviderCanRevokeKey() public {
        setDefault(PROVIDER);
        setDefault(PROVIDER2);
        addKey(PROVIDER, KEY1_PK);

        // An outsider (including another provider) cannot revoke someone else's key.
        vm.prank(STRANGER);
        vm.expectRevert(NinseiMakerRegistry.NotProvider.selector);
        registry.removeQuoteKey(KEY1);
        vm.prank(PROVIDER2);
        vm.expectRevert(NinseiMakerRegistry.NotProvider.selector);
        registry.removeQuoteKey(KEY1);
        require(registry.providerOf(KEY1) == PROVIDER, "nobody but the owner may revoke");

        // The quote key itself is not a provider either, so it cannot revoke itself.
        vm.prank(KEY1);
        vm.expectRevert(NinseiMakerRegistry.NotProvider.selector);
        registry.removeQuoteKey(KEY1);

        // A non-existent key and one's own address as a key are refusals too.
        vm.prank(PROVIDER);
        vm.expectRevert(NinseiMakerRegistry.NotProvider.selector);
        registry.removeQuoteKey(PROVIDER);

        // But the provider themselves can - instantly.
        vm.prank(PROVIDER);
        registry.removeQuoteKey(KEY1);
        require(registry.providerOf(KEY1) == address(0), "the owner revokes");
    }

    /// @dev A LEAKED QUOTE KEY CAN DO NOTHING. It has a private key, so it can sign - but it is not a provider,
    /// and it already is a key. It can neither add, nor remove, nor open a record of its own.
    function testLeakedQuoteKeyCannotAddOrRemoveAnything() public {
        setDefault(PROVIDER);
        addKey(PROVIDER, LEAKED_PK);
        require(registry.providerOf(LEAKED) == PROVIDER, "the leaked key is delegated to the provider");

        // Add another key: it can make the signature, but it has no record.
        bytes memory proof = makeProof(LEAKED_PK, LEAKED, KEY2);
        vm.prank(LEAKED);
        vm.expectRevert(NinseiMakerRegistry.NoRecord.selector);
        registry.addQuoteKey(KEY2, proof);
        require(registry.providerOf(KEY2) == address(0), "a leaked key adds nothing");

        // Add itself as a key: it is a key, not a provider.
        vm.prank(LEAKED);
        vm.expectRevert(NinseiMakerRegistry.ProviderNeedNotRegister.selector);
        registry.addQuoteKey(LEAKED, "");

        // Remove someone else's key and itself - it is not a provider.
        addKey(PROVIDER, KEY2_PK);
        vm.prank(LEAKED);
        vm.expectRevert(NinseiMakerRegistry.NotProvider.selector);
        registry.removeQuoteKey(KEY2);
        vm.prank(LEAKED);
        vm.expectRevert(NinseiMakerRegistry.NotProvider.selector);
        registry.removeQuoteKey(LEAKED);
        require(registry.providerOf(KEY2) == PROVIDER, "the provider keeps its keys");

        // Delete a provider record - it has no record of its own.
        vm.prank(LEAKED);
        vm.expectRevert(NinseiMakerRegistry.NoRecord.selector);
        registry.remove();
        require(registry.providerOf(LEAKED) == PROVIDER, "the provider record survives a leaked key");
    }

    function testRevocationIsImmediate() public {
        setDefault(PROVIDER);
        addKey(PROVIDER, KEY1_PK);
        require(registry.providerOf(KEY1) == PROVIDER, "the key works");
        // No delays and no two steps: the revocation takes effect in the same transaction.
        vm.prank(PROVIDER);
        registry.removeQuoteKey(KEY1);
        require(registry.providerOf(KEY1) == address(0), "revocation takes effect at once");
        require(registry.keyCountOf(PROVIDER) == 0, "the key set is empty at once");
    }

    function testRemoveClearsKeysAndZeroesProviderOf() public {
        setDefault(PROVIDER);
        addKey(PROVIDER, KEY1_PK);
        addKey(PROVIDER, KEY2_PK);
        require(registry.providerOf(KEY1) == PROVIDER && registry.providerOf(KEY2) == PROVIDER, "both keys delegated");

        vm.prank(PROVIDER);
        registry.remove();

        require(registry.providerOf(PROVIDER) == address(0), "the provider stops confirming itself");
        require(registry.providerOf(KEY1) == address(0), "the first key is released");
        require(registry.providerOf(KEY2) == address(0), "the second key is released");
        require(registry.keyCountOf(PROVIDER) == 0, "the key list is gone");
        require(registry.keysOf(PROVIDER).length == 0, "the key list is empty");
        require(!registry.recordOf(PROVIDER).exists, "the record is gone");
        require(registry.recordOf(PROVIDER).metaHash == bytes32(0), "the record fields are cleared");
        require(bytes(registry.recordOf(PROVIDER).endpoint).length == 0, "the endpoint is cleared");
    }

    function testRemoveWithoutRecordReverts() public {
        vm.prank(STRANGER);
        vm.expectRevert(NinseiMakerRegistry.NoRecord.selector);
        registry.remove();
    }

    /// @dev THE NONCE GROWS MONOTONICALLY ON EVERY CHANGE OF THE SET and is not reset by a revocation or a
    /// record deletion: otherwise signatures made before the deletion would come back to life when the same address registers again.
    function testNonceGrowsMonotonicallyAcrossChanges() public {
        setDefault(PROVIDER);
        require(registry.nonce(PROVIDER) == 0, "a fresh record starts at zero");
        addKey(PROVIDER, KEY1_PK);
        require(registry.nonce(PROVIDER) == 1, "add");
        addKey(PROVIDER, KEY2_PK);
        require(registry.nonce(PROVIDER) == 2, "add");
        vm.prank(PROVIDER);
        registry.removeQuoteKey(KEY1);
        require(registry.nonce(PROVIDER) == 3, "revoke");
        addKey(PROVIDER, KEY1_PK);
        require(registry.nonce(PROVIDER) == 4, "re-add on a fresh nonce");
        vm.prank(PROVIDER);
        registry.remove();
        require(registry.nonce(PROVIDER) == 5, "remove");
        setDefault(PROVIDER);
        require(registry.nonce(PROVIDER) == 5, "re-registration does not reset the nonce");
        addKey(PROVIDER, KEY1_PK);
        require(registry.nonce(PROVIDER) == 6, "and the next add continues from where it was");
    }

    // --- signature format: an independent vector --------------------------------------------

    /// @dev AN EIP-712 VECTOR COMPUTED INDEPENDENTLY - not by this contract and not by this test, but by a
    /// separate keccak256 implementation (see the run report). The contract must produce exactly this signature body.
    /// The point: all other signature checks are self-consistent (we sign and check with the same formula), so an
    /// error in encoding the domain or the body would go unnoticed - and stage 1's node would sign one thing while
    /// the chain asked for another. The vector closes exactly that gap.
    /// Vector input: chainId 42161, verifyingContract 0x1111..1111, provider 0x..0A11, key 0x..0B0B, nonce 7.
    function testQuoteKeyDigestMatchesIndependentEip712Vector() public {
        address fixedRegistry = address(0x1111111111111111111111111111111111111111);
        vm.etch(fixedRegistry, type(NinseiMakerRegistry).runtimeCode);
        vm.chainId(42161);

        bytes32 expected = 0x8af5a34d14c4e99d76b2eec95ac2e1ff74ea3b2f9b09e7b1972c261195f4bbfc;
        bytes32 got =
            NinseiMakerRegistry(fixedRegistry).quoteKeyDigest(address(uint160(0xA11)), address(uint160(0xB0B)), 7);
        require(got == expected, "the digest must match the independently computed EIP-712 vector");

        // Control: another nonce gives another body - the vector does not "fit everything".
        bytes32 other =
            NinseiMakerRegistry(fixedRegistry).quoteKeyDigest(address(uint160(0xA11)), address(uint160(0xB0B)), 8);
        require(other != expected, "the nonce must change the digest");
    }

    // --- events -----------------------------------------------------------------------------

    /// @dev A CLIENT MUST REBUILD STATE FROM EVENTS. The sequence it sees must be complete: every change of a
    /// record, a set and a provider has its own event.
    function testEventsAllowStateRebuild() public {
        bytes32 setTopic = keccak256("ProviderSet(address,string,bytes32,uint32,address)");
        bytes32 addTopic = keccak256("QuoteKeyAdded(address,address)");
        bytes32 removeKeyTopic = keccak256("QuoteKeyRemoved(address,address)");
        bytes32 removeProviderTopic = keccak256("ProviderRemoved(address)");

        vm.recordLogs();
        setDefault(PROVIDER); // 1 ProviderSet
        addKey(PROVIDER, KEY1_PK); // 2 QuoteKeyAdded
        vm.prank(PROVIDER);
        registry.removeQuoteKey(KEY1); // 3 QuoteKeyRemoved
        setDefault(PROVIDER); // 4 ProviderSet
        addKey(PROVIDER, KEY1_PK); // 5 QuoteKeyAdded
        vm.prank(PROVIDER);
        registry.remove(); // 6 QuoteKeyRemoved + 7 ProviderRemoved

        Vm.Log[] memory logs = vm.getRecordedLogs();
        require(logs.length == 7, "one event per change, no more, no less");

        require(
            logs[0].topics[0] == setTopic && logs[0].topics[1] == bytes32(uint256(uint160(PROVIDER))),
            "ProviderSet must name the provider"
        );
        // THE FACTORY TRAVELS IN THE EVENT DATA: the client rebuilds the record from events, and the factory field must be visible.
        bytes memory setData = logs[0].data;
        address eventFactory;
        assembly { eventFactory := mload(add(add(setData, 0x20), 0x60)) }
        require(eventFactory == FACTORY, "ProviderSet must carry the named factory");
        require(logs[1].topics[0] == addTopic, "QuoteKeyAdded");
        require(logs[1].topics[1] == bytes32(uint256(uint160(PROVIDER))), "QuoteKeyAdded: provider");
        require(logs[1].topics[2] == bytes32(uint256(uint160(KEY1))), "QuoteKeyAdded: key");
        require(logs[2].topics[0] == removeKeyTopic, "QuoteKeyRemoved");
        require(logs[2].topics[2] == bytes32(uint256(uint160(KEY1))), "QuoteKeyRemoved: key");
        require(logs[3].topics[0] == setTopic, "the second ProviderSet");
        require(logs[4].topics[0] == addTopic, "the second QuoteKeyAdded");
        require(logs[5].topics[0] == removeKeyTopic, "remove() releases each key");
        require(logs[5].topics[2] == bytes32(uint256(uint160(KEY1))), "remove(): the released key");
        require(logs[6].topics[0] == removeProviderTopic, "ProviderRemoved last");
        require(logs[6].topics[1] == bytes32(uint256(uint160(PROVIDER))), "ProviderRemoved: provider");
    }

    // --- signature format: high s (EIP-2) and the v convention ------------------------------

    /// @dev REFUSAL ON HIGH `s` (EIP-2). An ECDSA signature has a mirror twin - (r, n - s, another `v`) - and it
    /// is checked by the SAME wallet. Until a low `s` is required, the registry would accept one signature in two
    /// shapes (malleability). Here exactly the twin is presented: it RECOVERS to the provider's wallet (that is, it
    /// would pass with the guard removed), but must be rejected - removing the `s <= n/2` line reddens this probe.
    /// The check looks both at the refusal and at the key not having landed.
    function testHighSProofIsRefusedEvenThoughItRecovers() public {
        setDefault(PROVIDER);
        bytes32 digest = registry.quoteKeyDigest(PROVIDER, KEY1, registry.nonce(PROVIDER));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(KEY1_PK, digest);
        uint256 n = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;
        uint256 flip = n - uint256(s);
        require(flip > n / 2, "the twin must carry a high s");
        bytes32 sHigh = bytes32(flip);
        uint8 vFlip = v == 27 ? 28 : 27;
        bytes memory proof = abi.encodePacked(r, sHigh, vFlip);

        vm.prank(PROVIDER);
        vm.expectRevert(NinseiMakerRegistry.BadProof.selector);
        registry.addQuoteKey(KEY1, proof);
        require(registry.providerOf(KEY1) == address(0), "a high-s twin must not delegate");
        require(registry.keyCountOf(PROVIDER) == 0, "the key set must stay empty");
    }

    /// @dev THE `v` CONVENTION. A wallet or node may hand `v` as a raw recovery id 0/1 rather than 27/28: the
    /// registry must normalize it and accept the signature. The probe presents a signature PRECISELY as 0/1;
    /// removing the normalization line sends it into the `v != 27 && v != 28` refusal, and the probe reddens.
    function testProofWithVInZeroOneConventionIsAccepted() public {
        setDefault(PROVIDER);
        bytes32 digest = registry.quoteKeyDigest(PROVIDER, KEY1, registry.nonce(PROVIDER));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(KEY1_PK, digest);
        require(v == 27 || v == 28, "vm.sign returns a canonical v");
        uint8 vRaw = v - 27; // 0 or 1: raw recovery id
        bytes memory proof = abi.encodePacked(r, s, vRaw);

        vm.prank(PROVIDER);
        registry.addQuoteKey(KEY1, proof);
        require(registry.providerOf(KEY1) == PROVIDER, "a v in {0,1} must be normalised and accepted");
        require(registry.keyCountOf(PROVIDER) == 1, "the key must land");
        require(registry.nonce(PROVIDER) == 1, "adding the key moves the nonce");
    }
}
