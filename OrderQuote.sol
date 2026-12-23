// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

/// @title OrderQuote - the signed order-quote format (EIP-712), verified ON CHAIN
///
/// WHAT IT IS AND WHY IT IS A SEPARATE FILE. An order quote is signed by the provider (with a wallet or a delegated
/// key), and when an order is born the escrow must be sure the signature was made by EXACTLY the key that belongs to
/// the declared provider. The signature format is part of the protocol, and there is ONE of it: the same field set,
/// the same domain and the same order are computed by the node and the SDK
/// (rfq/lib/quoteEip712Spec.mjs, sdk/src/quoteEip712Spec.mjs). The same format is written here in
/// Solidity, because the CHAIN verifies it, not a library.
///
/// WHY THE FORMAT IS EXTRACTED FROM THE ESCROW. The digest is needed in TWO places: the escrow itself (verification
/// at birth) and the checks (comparison against an independent viem-computed vector). An internal escrow function
/// would be reachable neither by a check nor by a future Solidity SDK, and there must be no second copy of the formula.
///
/// WHAT IS BOUND BY THE CONTRACT, NOT BY MEMORY. The EIP-712 domain (chainId + factory address), the provider
/// address, the quote-key address, the registry address, the order conditions (locker, claimer, amount, deadlines,
/// salt, the claimer's commitment and point, the depositor's half commitment and two Monero points), the fee (rate,
/// value in wei, recipient), the quote's validity and the nonce.
///
/// THE SIGNATURE ON THE WIRE IS 65 bytes r || s || v, v in {27, 28}; the escrow receives it as THREE WORDS (r, s, v)
/// rather than as bytes: static arguments drag no offset into the init-code abi encoding, so the order address
/// (CREATE2) stays a function of the conditions and the signature alone.
library OrderQuote {
    /// @notice The signed set. Its fields and their types are part of the protocol: a rearrangement gives ANOTHER digest,
    /// and every issued quote stops verifying at once.
    struct Quote {
        address provider;
        address quoteKey;
        address registry;
        /// @notice The fee cashier: the address named in the SIGNED order conditions. It arrives in the order/quote just
        /// like the registry address and is part of `termsHash`. The factory no longer mints the cashier: otherwise the
        /// interface fee would be smeared across every maker's cashier (decision #103).
        address cashier;
        address locker;
        address claimer;
        uint256 amount;
        uint64 readyBy;
        uint64 t1;
        bytes32 salt;
        bytes32 commitHalfClaimer;
        bytes32 edPointClaimer;
        uint256 chainId;
        uint256 feeBps;
        uint256 fee;
        address feeRecipient;
        uint64 validUntil;
        uint256 nonce;
        /// @notice The XMR side of the deal, IN ATOMIC UNITS (1 XMR = 1e12): the amount the level walk gives for this
        /// order (#110 step 3). It is bound exactly like the asset amount above and, at order birth, the chain verifies
        /// it as part of the same digest - so the provider's signature covers the XMR the customer is shown.
        uint256 xmrAmount;
        /// @notice The tip the escrow pays to WHOEVER SENDS `claim`, out of the payout and in the same transaction
        /// (#18). Zero keeps the former behaviour. It is part of the signed set, so a provider cannot raise it after
        /// the taker has seen the quote.
        uint256 claimTip;
        /// @notice The depositor's half commitment and two Monero points. They used to travel beside the quote,
        /// outside the signature; a taker could hand one set to the maker and fund another escrow with a decoy
        /// set. These fields are appended to the signed set, so one quote names exactly one escrow.
        bytes32 commitHalfLocker;
        bytes32 edPointLocker;
        bytes32 edViewPointLocker;
    }

    /// @dev The EIP-712 domain type. This is PROTOCOL: it must match the type in the node's spec byte for byte.
    bytes32 internal constant DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    /// @dev The message type. Field order is as in the node spec's ORDER_QUOTE_FIELDS, with no spaces after commas.
    bytes32 internal constant ORDER_QUOTE_TYPEHASH = keccak256(
        "OrderQuote(address provider,address quoteKey,address registry,address cashier,address locker,address claimer,"
        "uint256 amount,uint64 readyBy,uint64 t1,bytes32 salt,bytes32 commitHalfClaimer,bytes32 edPointClaimer,"
        "uint256 chainId,uint256 feeBps,uint256 fee,address feeRecipient,uint64 validUntil,uint256 nonce,uint256 xmrAmount,"
        "uint256 claimTip,bytes32 commitHalfLocker,bytes32 edPointLocker,bytes32 edViewPointLocker)"
    );
    /// @dev The domain name and version are part of the quote protocol.
    string internal constant DOMAIN_NAME = "NinseiEscrowFactory";
    string internal constant DOMAIN_VERSION = "1";

    /// @dev Half the order of the secp256k1 curve: signatures with a higher s are considered NON-CANONICAL. Banning a high
    /// s removes malleability, that is, the uniqueness of a signature per (key, digest) pair. This also matters because
    /// the order address depends on the signature BYTES: two forms of one signature would give two addresses.
    uint256 private constant SECP256K1N_DIV_2 = 0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0;

    /// @dev The two recovery ids accepted by `ecrecover`; `v` below this offset is the 0/1 convention.
    uint8 private constant V_OFFSET = 27;
    uint8 private constant V_ALTERNATE = 28;

    /// @notice The domain separator. chainId and verifyingContract are LIVE: a signature made for another network
    /// or another contract gives a different digest and does not recover.
    function domainSeparator(address verifyingContract, uint256 chainId) internal pure returns (bytes32) {
        return keccak256(
            abi.encode(
                DOMAIN_TYPEHASH,
                keccak256(bytes(DOMAIN_NAME)),
                keccak256(bytes(DOMAIN_VERSION)),
                chainId,
                verifyingContract
            )
        );
    }

    /// @notice The hash of the signature body: keccak256(abi.encode(...)) of the type and the fields - the EIP-712 shape.
    function structHash(Quote memory quote) internal pure returns (bytes32) {
        return keccak256(
            abi.encode(
                ORDER_QUOTE_TYPEHASH,
                quote.provider,
                quote.quoteKey,
                quote.registry,
                quote.cashier,
                quote.locker,
                quote.claimer,
                quote.amount,
                quote.readyBy,
                quote.t1,
                quote.salt,
                quote.commitHalfClaimer,
                quote.edPointClaimer,
                quote.chainId,
                quote.feeBps,
                quote.fee,
                quote.feeRecipient,
                quote.validUntil,
                quote.nonce,
                quote.xmrAmount,
                quote.claimTip,
                quote.commitHalfLocker,
                quote.edPointLocker,
                quote.edViewPointLocker
            )
        );
    }

    /// @notice The digest the wallet signs. Change anything here and the recovered address changes.
    function digest(Quote memory quote, address verifyingContract, uint256 chainId) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked("\x19\x01", domainSeparator(verifyingContract, chainId), structHash(quote)));
    }

    /// @notice Who signed the quote. Zero means "the signature is unfit": wrong shape, high s, or recovery yielded the
    /// zero address. The refusal must be named by the caller, never accepted silently.
    function recover(Quote memory quote, address verifyingContract, uint256 chainId, bytes32 r, bytes32 s, uint8 v)
        internal
        pure
        returns (address)
    {
        // ONLY THE CANONICAL 27/28 FORM. Normalising 0/1 to 27/28 would give one signed quote two valid wire forms:
        // the raw `sigV` is part of the clone's init code, so `(r, s, 27)` and `(r, s, 0)` would produce two escrow
        // addresses from one signature (#53 item 2). The SDK and the node already send 27/28.
        if (v != V_OFFSET && v != V_ALTERNATE) return address(0);
        if (uint256(s) > SECP256K1N_DIV_2) return address(0);
        if (r == bytes32(0) || s == bytes32(0)) return address(0);
        return ecrecover(digest(quote, verifyingContract, chainId), v, r, s);
    }
}
