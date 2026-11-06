// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

/// @title NinseiMakerRegistry - an open maker registry answering ONE question: whose quote key is this
///
/// WHAT IT IS. The registry answers exactly one question: "whose quote key is this" - and the answer is verifiable
/// ON CHAIN. A provider's identity is their EVM address. A delegated quote key belongs to that provider through an
/// EIP-712 delegation signed by the provider's wallet; after that, quotes are signed by the delegated key and the
/// provider sends the transaction. A solo maker uses `quoteKey == provider` and signs quotes with the wallet itself.
/// The protocol does not call the registry: registry addresses are named in the order conditions, so there can be
/// any number of registries and anyone can deploy their own. Design analysis -
/// .hermes/docs/60-maker-registry-and-quotes.md (decisions #76 and #77).
///
/// WHAT IS NOT HERE AND WILL NOT BE. No owner, no admin functions, no proxy, no upgrade, no pause, no stake,
/// no reputation and no global rate. A provider registers themselves and pays their own gas. Selecting makers
/// is INTERFACE policy (the allow list), not registry policy.
///
/// WHY DELEGATION EXISTS. The provider's wallet is the eternal signer and the owner of the record, and for a
/// solo maker `quoteKey == provider`, so they do nothing extra. A delegated key is for someone who does not
/// want to keep the funds (and the main wallet key) on a machine that signs quotes around the clock.
/// Such a key can be added (by a wallet signature) and revoked (only by the wallet) - instantly.
///
/// QUOTE KEYS HAVE NO EXPIRY (owner's decision). An expiry buys nothing: the damage is bounded by the quote's
/// own lifetime (minutes), the wallet moves the money, and a key that expires at the wrong moment is a trading
/// outage. Key hygiene is interface policy, not protocol. Hence: revocation is instant and replaces any expiry.
contract NinseiMakerRegistry {
    /// @notice There is no record: `set` was never called (or the provider removed it via `remove`). A provider and
    /// all actions over their keys start with registration.
    error NoRecord();
    /// @notice The key `key` equals the caller: the provider is always valid on their own, so there is nothing to
    /// register. A solo maker thus spends no transaction on it, and no extra "I am my own key" record appears.
    error ProviderNeedNotRegister();
    /// @notice The zero address cannot be a quote key: `providerOf(address(0))` must be zero, otherwise the zero
    /// address would "belong" to a provider and break the default read.
    error ZeroKey();
    /// @notice The provider has already added this key.
    error KeyAlreadyAdded();
    /// @notice The key already belongs to another provider (or is someone's provider record). A key cannot belong
    /// to two providers: otherwise `providerOf(key)` would stop being a function.
    error KeyTaken();
    /// @notice The cap on keys per provider is `MAX_QUOTE_KEYS`. It is also the gas bound for walking the set.
    error TooManyKeys();
    /// @notice The delegation proof is not signed by the delegated key, uses a stale nonce, or was made for another
    /// `chainId` or another registry address. The provider is the caller, not the proof signer.
    error BadProof();
    /// @notice Only the provider themselves can remove a key (`providerOf[key] == msg.sender`).
    error NotProvider();
    /// @notice The `endpoint` string is longer than the cap.
    error EndpointTooLong();
    /// @notice The address is another provider's quote key; it cannot open a record of its own, since then
    /// `providerOf[key]` would be ambiguous.
    error AlreadyAQuoteKey();
    /// @notice No factory is named. A provider MUST name a factory (their own or ours), but is not REQUIRED to have
    /// one of their own: a record without a factory gives a client nothing to check the order against, so it is
    /// rejected (#103).
    error ZeroFactory();

    /// @notice The provider set or updated their record. It carries every field so a client can build the record
    /// from events.
    event ProviderSet(
        address indexed provider, string endpoint, bytes32 metaHash, uint32 protocolVersion, address factory
    );
    /// @notice The provider removed their record. Before this, `QuoteKeyRemoved` is emitted for each of their keys.
    event ProviderRemoved(address indexed provider);
    /// @notice A quote key has been added to the provider.
    event QuoteKeyAdded(address indexed provider, address indexed key);
    /// @notice A quote key has been removed (explicitly via `removeQuoteKey`, or along with `remove`).
    event QuoteKeyRemoved(address indexed provider, address indexed key);

    /// @notice A provider's record. `exists` is separate from the fields: an empty string and zero fields mean
    /// either "no record" or "a record with an empty endpoint", and it is the registry's job, not the client's, to tell them apart.
    struct Record {
        /// @notice The maker's node address, for discovery. OPTIONAL: an empty string is a valid state.
        string endpoint;
        bytes32 metaHash;
        uint32 protocolVersion;
        /// @notice The factory the provider named as their own. The registry only RECORDS it: it does not bless it,
        /// does not require uniqueness and does not check the code. Having a factory of one's own is not obligatory -
        /// ours may be named.
        address factory;
        bool exists;
    }

    /// @notice The cap on the number of quote keys per provider. It is also the gas bound for walking the set in
    /// `remove()`: the set cannot grow, so the cost of clearing it is bounded.
    uint256 public constant MAX_QUOTE_KEYS = 8;

    /// @notice The cap on the length of `endpoint` in bytes.
    uint256 public constant MAX_ENDPOINT_BYTES = 256;

    /// @dev The EIP-712 domain. `chainId` and `verifyingContract` are taken LIVE on every check rather than cached
    /// at deployment: a signature must be rejected after a network change (a fork) and must not be usable for
    /// another registry address, and a cache would prove that only halfway.
    bytes32 private constant DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    /// @dev The message type of the signature: the provider delegates a SPECIFIC key at a SPECIFIC nonce.
    bytes32 private constant QUOTE_KEY_TYPEHASH = keccak256("QuoteKey(address provider,address key,uint256 nonce)");
    /// @dev The domain name and version are part of the EIP-712 standard; together with the registry address and
    /// the chain they give the signatures a domain of their own.
    string private constant DOMAIN_NAME = "NinseiMakerRegistry";
    string private constant DOMAIN_VERSION = "1";

    /// @dev The two recovery ids accepted by `ecrecover`; `v` below this offset is the 0/1 convention.
    uint8 private constant V_OFFSET = 27;
    uint8 private constant V_ALTERNATE = 28;

    /// @notice Provider records.
    mapping(address => Record) private _records;
    /// @notice A provider's quote keys (at most MAX_QUOTE_KEYS).
    mapping(address => address[]) private _keys;
    /// @notice Reverse lookup: key -> provider. Filled only for DELEGATED keys; the provider themselves is not in
    /// this table - their own record vouches for them (see `providerOf`).
    mapping(address => address) private _providerOf;
    /// @notice The provider's nonce: it grows monotonically on EVERY change of the key set. It is the replay
    /// protection: a signature without a nonce would re-add a revoked key (the signature is valid), whereas with the
    /// nonce it fails after revocation, because the registry checks the signature against the CURRENT nonce.
    /// It is not reset by `remove()`: otherwise signatures made before the record was deleted would come back to
    /// life when the same address registers again.
    mapping(address => uint256) public nonce;

    /// @notice The EIP-712 domain of this registry. Computed live: it follows `block.chainid`.
    function DOMAIN_SEPARATOR() public view returns (bytes32) {
        return keccak256(
            abi.encode(
                DOMAIN_TYPEHASH,
                keccak256(bytes(DOMAIN_NAME)),
                keccak256(bytes(DOMAIN_VERSION)),
                block.chainid,
                address(this)
            )
        );
    }

    /// @notice The signature body for delegating a key. Open to callers, so that the maker node signs exactly what
    /// the chain will check instead of assembling the domain its own way.
    function quoteKeyDigest(address provider, address key, uint256 nonce_) public view returns (bytes32) {
        bytes32 structHash = keccak256(abi.encode(QUOTE_KEY_TYPEHASH, provider, key, nonce_));
        return keccak256(abi.encodePacked("\x19\x01", DOMAIN_SEPARATOR(), structHash));
    }

    /// @notice Whose quote key this is.
    function providerOf(address key) public view returns (address) {
        address provider = _providerOf[key];
        if (provider != address(0)) return provider;
        if (_records[key].exists) return key;
        return address(0);
    }

    /// @notice The provider's whole record. For an address without a record - `exists == false` and empty fields.
    function recordOf(address provider) external view returns (Record memory) {
        return _records[provider];
    }

    /// @notice The factory named by the provider in their record. Zero for an address without a record. A separate
    /// getter rather than unpacking a struct with a dynamic string: a client needs ONE address and should read it
    /// with one call.
    function factoryOf(address provider) external view returns (address) {
        return _records[provider].factory;
    }

    /// @notice A provider's quote keys as a list (for a page and an indexer).
    function keysOf(address provider) external view returns (address[] memory) {
        return _keys[provider];
    }

    /// @notice How many keys the provider has. Separate from `keysOf`, so the array is not pulled just for the length.
    function keyCountOf(address provider) external view returns (uint256) {
        return _keys[provider].length;
    }

    /// @notice Register or update your own record. The provider is the caller: identity is non-transferable.
    /// @dev `endpoint` is OPTIONAL and may be EMPTY: only its length is checked (against MAX_ENDPOINT_BYTES). The
    /// registry records identity and a factory, not reachability - discovery is moving off chain - so a maker may
    /// leave the address empty, while a maker who wants to be reachable directly may still publish one.
    function set(string calldata endpoint, bytes32 metaHash, uint32 protocolVersion, address factory) external {
        if (bytes(endpoint).length > MAX_ENDPOINT_BYTES) revert EndpointTooLong();
        if (factory == address(0)) revert ZeroFactory();
        // An address that is already a key of ANOTHER provider's record cannot open one of its own: otherwise `providerOf`
        // would return two different answers for it depending on the order of reads.
        if (_providerOf[msg.sender] != address(0)) revert AlreadyAQuoteKey();
        _records[msg.sender] = Record({
            endpoint: endpoint, metaHash: metaHash, protocolVersion: protocolVersion, factory: factory, exists: true
        });
        emit ProviderSet(msg.sender, endpoint, metaHash, protocolVersion, factory);
    }

    /// @notice Delete your record AND ALL YOUR KEYS. Instantly and completely: after that `providerOf` answers for
    /// neither the address itself nor its keys, and there is no key left to sign a quote from this provider.
    function remove() external {
        if (!_records[msg.sender].exists) revert NoRecord();
        address[] memory keys = _keys[msg.sender];
        for (uint256 i = 0; i < keys.length; i++) {
            _providerOf[keys[i]] = address(0);
            emit QuoteKeyRemoved(msg.sender, keys[i]);
        }
        delete _keys[msg.sender];
        delete _records[msg.sender];
        // The key set changed (was zeroed) - the nonce must grow. That is exactly why signatures made before
        // `remove` do not come back to life after a repeated `set` by the same address.
        nonce[msg.sender] += 1;
        emit ProviderRemoved(msg.sender);
    }

    /// @notice Add a quote key. It requires an EIP-712 signature FROM THE DELEGATED KEY over
    /// `(chainId, address of this registry, provider = msg.sender, key, nonce)`. The provider is still the caller:
    /// a key cannot be attached to a wallet that never agreed to it.
    function addQuoteKey(address key, bytes calldata proof) external {
        // The provider is always valid on their own: there is nothing to register as their own key.
        if (key == msg.sender) revert ProviderNeedNotRegister();
        if (key == address(0)) revert ZeroKey();
        if (!_records[msg.sender].exists) revert NoRecord();
        if (_providerOf[key] == msg.sender) revert KeyAlreadyAdded();
        // The key is already taken (by another provider) or is itself a provider record - in both cases
        // the key cannot belong to a second owner.
        if (providerOf(key) != address(0)) revert KeyTaken();
        if (_keys[msg.sender].length >= MAX_QUOTE_KEYS) revert TooManyKeys();

        uint256 currentNonce = nonce[msg.sender];
        if (!_proofMatches(msg.sender, key, currentNonce, proof)) revert BadProof();

        _providerOf[key] = msg.sender;
        _keys[msg.sender].push(key);
        nonce[msg.sender] = currentNonce + 1;
        emit QuoteKeyAdded(msg.sender, key);
    }

    /// @notice Remove a quote key. ONLY THE PROVIDER (`providerOf[key] == msg.sender`), instantly.
    function removeQuoteKey(address key) external {
        // The provider is looked up BY KEY rather than taken from msg.sender, and that matters: it is the check below
        // that makes revocation available only to the owner. Remove it - and a key would be deleted from ANOTHER
        // provider's set, because `_removeKey` walks the provider it found.
        address provider = _providerOf[key];
        if (provider != msg.sender) revert NotProvider();
        _removeKey(provider, key);
        nonce[provider] += 1;
        emit QuoteKeyRemoved(provider, key);
    }

    /// @dev Remove a key from the provider's set (swap-and-pop). The set is no longer than `MAX_QUOTE_KEYS`, so a
    /// linear scan here is cheaper than any indexing.
    function _removeKey(address provider, address key) private {
        address[] storage keys = _keys[provider];
        uint256 length = keys.length;
        for (uint256 i = 0; i < length; i++) {
            if (keys[i] == key) {
                keys[i] = keys[length - 1];
                keys.pop();
                _providerOf[key] = address(0);
                return;
            }
        }
        revert NotProvider();
    }

    /// @dev EIP-712 signature verification via `ecrecover`. `proof` is 65 bytes: r (32) || s (32) || v (1).
    /// The signature must recover to the DELEGATED KEY, not to the provider: a provider can otherwise attach a
    /// wallet that never consented, which is the registry-slot griefing filed in #33.
    function _proofMatches(address provider, address key, uint256 nonce_, bytes calldata proof)
        private
        view
        returns (bool)
    {
        if (proof.length != 65) return false;
        bytes32 r;
        bytes32 s;
        uint8 v;
        assembly {
            r := calldataload(proof.offset)
            s := calldataload(add(proof.offset, 32))
            v := byte(0, calldataload(add(proof.offset, 64)))
        }
        if (uint256(s) > 0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0) return false;
        // Accept both conventions for `v` (0/1 and 27/28): the maker node and the wallet may hand over either.
        if (v < V_OFFSET) v += V_OFFSET;
        if (v != V_OFFSET && v != V_ALTERNATE) return false;
        return ecrecover(quoteKeyDigest(provider, key, nonce_), v, r, s) == key;
    }
}
