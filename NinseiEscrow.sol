// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {OrderQuote} from "./OrderQuote.sol";

/// @notice What the escrow asks the REGISTRY named in the order conditions: whose quote key this is.
/// @dev The minimal interface is declared here rather than in a separate file: the escrow does not "know"
/// registries, it can make exactly one call and executes what is signed in the conditions (decision 13).
/// There can be any number of registries, and anyone deploys their own without protocol changes.
interface IMakerRegistry {
    function providerOf(address key) external view returns (address);
}

/// @notice What the escrow asks the FACTORY that called `initialize`: the one fee vault of this factory.
/// @dev The quote still carries the cashier field, so it stays inside the signature and `termsHash`; the factory
/// says which address is the real one, and the escrow requires the two to agree. A code hash alone is not enough:
/// a contract with canonical runtime code can carry crafted storage and make `depositFor` revert after the payout.
interface ICashierSource {
    function cashier() external view returns (address);
}

/// @notice What the escrow asks the CASHIER: credit the fee to the recipient. Sending it directly is not
/// allowed - a recipient that does not accept ETH would break the claim (doc 52 §13).
interface IFeeVault {
    function depositFor(address recipient) external payable;
}

/// @title NinseiEscrow - the escrow of a single XMR<->EVM deal
///
/// WHAT IT IS. One order = one contract. Since issue #114 that contract is a CLONE: the factory deploys ONE
/// implementation of this code and then, per order, a minimal proxy (EIP-1167) of it. The clone keeps its own
/// storage (its state) and its own balance (its money) while the CODE is shared - a copy of ~45 bytes of proxy
/// per order instead of a whole contract. The order conditions are NOT stored: they are appended to the
/// clone's own runtime code by the factory, so reading a field is a read of `address(this).code`, not an
/// SLOAD, and the birth of an order writes no condition to storage. That is the whole reason the conditions
/// live in the code: it keeps `createOrderAndFund` cheap while keeping every getter a getter.
///
/// THE ADDRESS IS STILL THE CONDITIONS. The clone is created with CREATE2, and the conditions (the quote, the
/// signature, and the depositor's three fields inside the quote) are part of the init code - exactly as they were part of the full
/// contract's init code before. `predict` therefore keeps working, and two different conditions still give two
/// different addresses.
///
/// WHAT IT IS NOT. No owner, no admin functions, no upgrade, no upgradeable proxy: the implementation address
/// is fixed and checked by the factory (and by clients) against a code hash. No oracle, no pause.
///
/// THE SIGNED QUOTE IS VERIFIED AT BIRTH, NOT IN THE CLIENT. `initialize` recovers the signer of the EIP-712
/// quote (the format in OrderQuote.sol, the same as on the node and in the SDK), requires it to be exactly the
/// key named in the quote, and requires that key, by the REGISTRY FROM THE CONDITIONS, to belong to the
/// declared provider: providerOf(quoteKey) == provider. Without this the signature would vouch for itself.
///
/// THE CENTRAL DECISION: THE FUNCTION THAT MOVES THE ETH IS THE ONE THAT RELEASES THE HALF. `claim` publishes
/// the half of whoever takes the ETH; `refund` - of whoever deposited it. Hence the property: without their own
/// half nobody can take the Monero, and taking the ETH without giving the Monero is impossible, because the
/// half leaves exactly together with the ETH.
///
/// THERE ARE TWO DEADLINES (the Athanor/COMIT rule, issue #88). Between `readyBy` and `t1` an UNMARKED order
/// can be both claimed and declined: these are different outcomes (claim pays the claimer, decline returns the
/// whole balance to the locker), and the first transaction that lands settles the order. The other windows are
/// disjoint, so outside that interval no two money-moving calls can both succeed.
/// - `readyBy`: before it the `locker` either marks `ready` ("I see the XMR") OR refunds their ETH while there
///   is no mark. `claim` here is allowed ONLY with `ready` set.
/// - from `readyBy` to `t1`: `claim` is open EVEN WITHOUT `ready` - the second side takes the ETH with their
///   half if the depositor did not move. There is no refund in this window for anyone.
/// - from `t1`: `claim` is closed, `refund` is open to anyone (the watchtower role), and the recipient is always `locker`.
/// - THE CLAIMER MAY `decline` WHILE NO `ready` MARK IS SET: the whole balance returns to the `locker` (the fee
///   included) and no half is revealed. It is the claimer's counterpart of a refusal and is FORBIDDEN once
///   `ready` is set, so a claimer that has already sent XMR cannot strand it.
///   THE NODE'S SIDE OF THAT RULE IS ITS OWN RECORD, NOT A SEARCH OF THE WALLET: it writes the txid of its payout
///   together with the SIGNED TRANSACTION before relaying and afterwards looks up exactly that txid. No record
///   means no payout was made; a recorded txid the wallet does not know means neither a decline nor a payment
///   until that same transaction is re-broadcast (see `decline` below).
/// THE WINDOWS DO NOT OVERLAP BY A SINGLE SECOND.
///
/// WHY THE CLAIM IS OPEN BY TIME AFTER `readyBy`, EVEN THOUGH THE CONTRACT CANNOT SEE MONERO. The contract
/// cannot verify that XMR was sent. So the claimer could in principle take the ETH without sending a single
/// atom of XMR. This risk is ACCEPTED DELIBERATELY, but only as a consequence of the depositor's silence:
/// taking the ETH without sending anything is possible ONLY if the depositor did NOT refund their ETH before
/// `readyBy`. That is their duty (the same as in Athanor and COMIT).
///
/// WHAT THE CONTRACT STILL DOES NOT GUARANTEE. It does not verify that the half is TIED to the Monero address:
/// ed25519 is absent from the EVM as a primitive. That tie is confirmed by a DLEQ proof, checked by the side
/// that carries the risk, BEFORE acting (docs 20 §12 and 28).
///
/// THE DIRECT CALL TO THIS CODE IS REFUSED (issue #114, correction 1). The implementation is deployed once and
/// never initialized; the escrow in an order is its clone. Were the implementation callable directly, a caller
/// would reach the condition reader with `address(this)` being the implementation itself - and `_word` would
/// return bytes of its own runtime tail. `onlyClone` closes that door: every external entry point requires the
/// running contract to be a clone of the exact expected shape. The check proves the code shape, not where the
/// clone came from; clients establish authenticity against the real factory and deployment manifest. The
/// implementation (a full contract, never 877 bytes) is rejected by construction. Reading conditions through
/// `code` is exactly why this guard is needed.
contract NinseiEscrow {
    /// @notice The commitments did not match the presented half.
    error BadHalf();
    /// @notice The order conditions are incompatible (zero commitment, zero point, deadlines).
    error BadTerms();
    /// @notice The quote signature is unfit: wrong key, wrong shape, high s.
    error BadSignature();
    /// @notice No fee cashier is named in the quote: there is nowhere to credit the fee.
    error BadCashier();
    /// @notice The registry from the order conditions did not answer `providerOf` (no code, or the answer is not an address).
    error BadRegistry();
    /// @notice The key that signed the quote belongs, by the registry, to NOT the declared provider.
    error WrongProvider();
    /// @notice The quote's validity has expired.
    error QuoteExpired();
    /// @notice The quote was signed for another network.
    error BadChain();
    /// @notice The fee in the quote does not agree with the rate/amount, or the recipient is empty with a non-zero rate.
    error BadFee();
    /// @notice The order conditions make it impossible to tell who the interface user is: the provider is neither
    /// the locker nor the claimer. Then it is unknown from which side to take the fee - and the order is rejected.
    error CannotTellWhoPays();
    /// @notice Who deposited the ETH. Only they set `ready`; the ETH is always refunded to them too.
    error NotLocker();
    /// @notice Only the claimer may decline an open order: they alone bear the consequence of not sending XMR.
    error NotClaimer();
    /// @notice Declining is FORBIDDEN once `ready` is set: the locker has confirmed the XMR, so a decline would
    /// refund the ETH while that XMR is already on its way and strand the claimer's own leg. The node's side is
    /// its OWN RECORD, not a search of the wallet: no record means no payout was made, and a recorded txid the
    /// wallet does not know holds the order until that same transaction is re-broadcast (see `decline` below).
    error AlreadyReady();
    /// @notice Before `readyBy` a claim without `ready` set is not allowed (after `readyBy` it is).
    error NotReady();
    /// @notice The deadline for marking `ready` has passed.
    error ReadyWindowClosed();
    /// @notice The claim window is closed (`t1` has arrived).
    error ClaimWindowClosed();
    /// @notice The refund is still closed (`t1` has not arrived).
    error TooEarly();
    /// @notice The order is already closed: claimed or refunded.
    error AlreadyClosed();
    /// @notice The order is still OPEN: there is nothing to rescue while it is open - only `claim`, `refund` and
    /// `decline` move money.
    error NotClosed();
    /// @notice The deposited amount is not exactly the required one (the order amount, plus the fee for a buy).
    error WrongAmount(uint256 expected, uint256 got);
    /// @notice Not a single atto was deposited.
    error NotFunded();
    /// @notice The escrow holds no ETH beyond the usual paths - there is nothing to rescue.
    error NothingToRescue();
    /// @notice The address is not a token: no code, or its answer cannot be parsed (the balance is not 32 bytes).
    error BadToken();
    /// @notice The ETH transfer failed.
    error TransferFailed();
    /// @notice The fee rate is above the cap.
    error FeeTooHigh(uint256 bps);
    /// @notice The quote was already sealed into this clone: `initialize` is allowed exactly once (issue #114).
    /// @dev A second `initialize` would try to overwrite the conditions of an order already born - but the
    /// conditions of a clone are its code and cannot change; the flag is the explicit refusal, not a hint.
    error AlreadyInitialized();
    /// @notice Called on the IMPLEMENTATION rather than on a clone (issue #114, correction 1). The implementation
    /// has no order: its conditions would be read from its own runtime tail. A direct call must refuse, not
    /// silently hand back guessed bytes.
    error DirectCall();

    /// @notice THE ONLY cap on the fee rate in basis points: 200 = 2%. It is not duplicated anywhere else.
    /// @dev The rate comes from the SIGNED order conditions, so the cap must sit where the fee is taken - in
    /// the escrow. A typo in a digit (3000 instead of 300) would cost a third of a deal; 2% bounds the damage.
    uint16 public constant MAX_FEE_BPS = 200;

    /// @notice The denominator of a basis-point rate. Kept as a named value so the fee formula reads as a rate
    /// calculation instead of a bare 10000.
    uint256 private constant BPS_DENOMINATOR = 1e4;

    /// @notice One ABI word. Used by the condition reader and the return-length checks for foreign calls.
    uint256 private constant WORD_SIZE = 32;

    /// @notice The x-coordinate of the base point G on secp256k1. Needed by the `ecrecover` trick with which the
    /// chain checks that a revealed half answers the commitment-POINT (#123).
    uint256 private constant SECP_GX = 0x79BE667EF9DCBBAC55A06295CE870B07029BFCDB2DCE28D959F2815B16F81798;
    /// @notice The order of the secp256k1 group: `half.gx` is reduced by it in the `ecrecover` trick.
    uint256 private constant SECP_N = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;

    // ============================================================================================
    // THE CLONE LAYOUT (issue #114). The factory writes the order conditions into the clone's runtime
    // code: after the 45-byte EIP-1167 proxy comes the ABI encoding of
    // `(quote, sigR, sigS, sigV)` - 26 words. The clone
    // reads them back by copying from its own code. There is no second copy of the conditions, and nothing
    // about them is written to storage.
    // ============================================================================================

    /// @notice The size of the minimal EIP-1167 proxy this escrow is appended to.
    uint256 private constant CLONE_PROXY_SIZE = 45;
    /// @notice How many 32-byte words of conditions the factory appends: 23 (the signed quote) + 3 (the signature).
    uint256 private constant CONDITION_WORDS = 26;
    /// @notice The exact runtime size of a clone. `onlyClone` compares against it, so a running contract whose
    /// code is not a clone of this exact shape (first of all, the implementation itself) is refused.
    uint256 private constant CLONE_CODE_SIZE = CLONE_PROXY_SIZE + CONDITION_WORDS * WORD_SIZE;

    // Condition word offsets inside the appended blob. The order is the field order of OrderQuote.Quote
    // followed by the signature and the depositor's fields - abi.encode of a struct with only static members
    // is the plain concatenation of their 32-byte words.
    uint256 private constant W_PROVIDER = 0;
    uint256 private constant W_QUOTE_KEY = 1;
    uint256 private constant W_REGISTRY = 2;
    uint256 private constant W_CASHIER = 3;
    uint256 private constant W_LOCKER = 4;
    uint256 private constant W_CLAIMER = 5;
    uint256 private constant W_AMOUNT = 6;
    uint256 private constant W_READY_BY = 7;
    uint256 private constant W_T1 = 8;
    uint256 private constant W_SALT = 9;
    uint256 private constant W_COMMIT_HALF_CLAIMER = 10;
    uint256 private constant W_ED_POINT_CLAIMER = 11;
    uint256 private constant W_CHAIN_ID = 12;
    uint256 private constant W_FEE_BPS = 13;
    uint256 private constant W_FEE = 14;
    uint256 private constant W_FEE_RECIPIENT = 15;
    uint256 private constant W_VALID_UNTIL = 16;
    uint256 private constant W_NONCE = 17;
    uint256 private constant W_XMR_AMOUNT = 18;
    /// @dev The signed claim tip (#18) sits after `xmrAmount`, so it takes word 19 and the signature and the locker's
    /// fields move one word up. The order here is the order of `abi.encode(quote, sigR, sigS, sigV, ...)`.
    uint256 private constant W_CLAIM_TIP = 19;
    /// @dev The depositor's fields joined the signed quote: they are words 20-22, followed by the signature.
    uint256 private constant W_COMMIT_HALF_LOCKER = 20;
    uint256 private constant W_ED_POINT_LOCKER = 21;
    uint256 private constant W_ED_VIEW_POINT_LOCKER = 22;
    uint256 private constant W_SIG_R = 23;
    uint256 private constant W_SIG_S = 24;
    uint256 private constant W_SIG_V = 25;

    /// @notice Sealed at birth: `initialize` ran (or is running) on this clone and the conditions are final.
    /// @dev It is the ONLY thing written at birth besides `funded`; the conditions themselves are never written.
    bool private _initialized;

    /// @notice The money is deposited. Always true: the order is born funded.
    bool public funded;
    /// @notice The ETH depositor confirmed they see the XMR. Without this a claim is impossible.
    bool public ready;
    /// @notice Claimed with a half.
    bool public claimed;
    /// @notice Refunded.
    bool public refunded;

    /// @notice The half revealed by settlement: for sweeping the Monero. Read from the event and from state.
    bytes32 public revealedHalf;
    /// @notice Who revealed this half: true - the claimer via `claim`, false - the locker via `refund`.
    bool public revealedByClaimer;

    /// @notice The half is revealed by settlement. From it the other side assembles the spend key.
    event HalfRevealed(bytes32 half, bool byClaimer);
    /// @notice The order was created. All fields, so a side can check the order without retelling it in chat.
    /// @dev The provider and the signing key are in the event: a retroactive key revocation washes nothing away (decision 11).
    event OrderTerms(
        address indexed escrow,
        address indexed locker,
        address indexed claimer,
        bytes32 commitHalfLocker,
        bytes32 commitHalfClaimer,
        bytes32 edPointLocker,
        bytes32 edPointClaimer,
        bytes32 edViewPointLocker,
        uint256 amount,
        uint64 readyBy,
        uint64 t1,
        address registry,
        address provider,
        address quoteKey,
        uint16 feeBps,
        uint256 fee,
        address feeRecipient,
        uint256 claimTip
    );
    /// @notice A readiness mark: from this moment a claim is allowed.
    event Ready(address indexed by);
    /// @notice The claimer declined an open order: the whole balance returned to the locker and no half was revealed.
    /// @dev `claimer` is INDEXED, so an indexer can filter declines by the claimer without decoding the data. The
    /// event signature (and therefore topic0) does not change; only the claimer's position changes from data to
    /// topic1. Logs emitted by escrows deployed before this change still carry the address in data, so a decoder
    /// that wants the claimer must accept both layouts instead of assuming one.
    event Declined(address indexed claimer);
    /// @notice Surplus that arrived at the escrow BEYOND the usual paths has been sent to the ETH depositor.
    /// @dev One event for both rescue paths: `token == address(0)` means native ETH, otherwise a token address.
    event StrayRescued(address indexed token, address indexed to, uint256 amount);

    /// @dev REFUSES ANY CONTRACT THAT IS NOT A CLONE OF THE EXPECTED SHAPE (issue #114, correction 1): most of
    /// all, the implementation itself. Reading a condition is copying from `address(this).code`; on the
    /// implementation that copy would land in its own runtime tail and return garbage. There is no state to
    /// defend the implementation with (it is never initialized), so the shape of its code is the guard.
    /// Purpose: block direct implementation calls and malformed 877-byte code. Authenticity is not proven here;
    /// clients establish it by resolving the order through the real factory and deployment manifest.
    modifier onlyClone() {
        _checkCloneShape();
        _;
    }

    /// @dev The clone code is `proxy(45) || conditions`. Verify the exact EIP-1167 proxy header and epilogue.
    /// A length-only check would accept a hand-crafted 877-byte delegatecaller with a non-canonical shape.
    function _checkCloneShape() private view {
        if (address(this).code.length != CLONE_CODE_SIZE) revert DirectCall();

        uint256 word0;
        uint256 word1;
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            extcodecopy(address(), ptr, 0, 0x40)
            word0 := mload(ptr)
            word1 := mload(add(ptr, 0x20))
        }
        // word0: bytes 0..9 proxy prefix, bytes 10..29 implementation, bytes 30..31 first two suffix bytes.
        // forge-lint: disable-next-line(unsafe-typecast)
        if (uint80(word0 >> 176) != 0x363d3d373d3d3d363d73) revert DirectCall();
        // forge-lint: disable-next-line(unsafe-typecast)
        if (uint16(word0) != 0x5af4) revert DirectCall();
        // word1 high 13 bytes: the rest of the EIP-1167 epilogue (15 bytes split across the word boundary).
        if ((word1 >> 152) != 0x3d82803e903d91602b57fd5bf3) revert DirectCall();
    }

    /// @dev One condition word from THIS contract's runtime code. The clone's code is `proxy(45) || conditions`;
    /// word `i` sits at code offset `45 + i*32`. `address(this)` is the clone even though this code is the
    /// implementation's: we execute in the clone's context through DELEGATECALL, so `address(this).code` is the
    /// clone's code, and its length is fixed by the factory.
    function _word(uint256 i) private view returns (bytes32 w) {
        uint256 offset = CLONE_PROXY_SIZE + i * WORD_SIZE;
        assembly ("memory-safe") {
            extcodecopy(address(), 0x00, offset, 0x20)
            w := mload(0x00)
        }
    }

    // --------------------------------------------------------------------------------------------
    // The order conditions, read from the code. Same names and types as the former immutable getters, so
    // every client, the node and the SDK read an order exactly as before.
    // --------------------------------------------------------------------------------------------

    function _provider() private view returns (address) {
        return address(uint160(uint256(_word(W_PROVIDER))));
    }

    function _quoteKey() private view returns (address) {
        return address(uint160(uint256(_word(W_QUOTE_KEY))));
    }

    function _registry() private view returns (address) {
        return address(uint160(uint256(_word(W_REGISTRY))));
    }

    function _cashier() private view returns (address) {
        return address(uint160(uint256(_word(W_CASHIER))));
    }

    function _locker() private view returns (address payable) {
        return payable(address(uint160(uint256(_word(W_LOCKER)))));
    }

    function _claimer() private view returns (address payable) {
        return payable(address(uint160(uint256(_word(W_CLAIMER)))));
    }

    function _amount() private view returns (uint256) {
        return uint256(_word(W_AMOUNT));
    }

    function _readyBy() private view returns (uint64) {
        return uint64(uint256(_word(W_READY_BY)));
    }

    function _t1() private view returns (uint64) {
        return uint64(uint256(_word(W_T1)));
    }

    function _commitHalfClaimer() private view returns (bytes32) {
        return _word(W_COMMIT_HALF_CLAIMER);
    }

    function _edPointClaimer() private view returns (bytes32) {
        return _word(W_ED_POINT_CLAIMER);
    }

    function _feeBps() private view returns (uint16) {
        return uint16(uint256(_word(W_FEE_BPS)));
    }

    function _fee() private view returns (uint256) {
        return uint256(_word(W_FEE));
    }

    function _feeRecipient() private view returns (address payable) {
        return payable(address(uint160(uint256(_word(W_FEE_RECIPIENT)))));
    }

    function _validUntil() private view returns (uint64) {
        return uint64(uint256(_word(W_VALID_UNTIL)));
    }

    function _nonce() private view returns (uint256) {
        return uint256(_word(W_NONCE));
    }

    function _claimTip() private view returns (uint256) {
        return uint256(_word(W_CLAIM_TIP));
    }

    function _commitHalfLocker() private view returns (bytes32) {
        return _word(W_COMMIT_HALF_LOCKER);
    }

    function _edPointLocker() private view returns (bytes32) {
        return _word(W_ED_POINT_LOCKER);
    }

    function _edViewPointLocker() private view returns (bytes32) {
        return _word(W_ED_VIEW_POINT_LOCKER);
    }

    /// @notice WHO PAYS THE FEE DEPENDS ON THE DIRECTION, and that is fixed at birth.
    /// @dev true - a buy (the provider takes the ETH): the fee is paid ON TOP of the user-locker's deposit, and
    /// the claimer receives exactly `amount`. false - a sell (the provider deposits ETH): the fee is DEDUCTED
    /// from the payment to the user-claimer, who receives `amount - fee`. Derived, not stored: the direction is
    /// a function of the two addresses that are already in the code.
    function _feeOnTop() private view returns (bool) {
        return _claimer() == _provider();
    }

    /// @notice Who deposited the ETH. Only they set `ready`; the ETH is always refunded to them too.
    function locker() external view onlyClone returns (address payable) {
        return _locker();
    }

    /// @notice Who takes the ETH by presenting their half.
    function claimer() external view onlyClone returns (address payable) {
        return _claimer();
    }

    /// @notice The commitment to the half of whoever deposited ETH: the ADDRESS of the secp256k1 point `half.G`.
    function commitHalfLocker() external view onlyClone returns (bytes32) {
        return _commitHalfLocker();
    }

    /// @notice The commitment to the half of whoever takes the ETH: the same of the point `half.G`.
    function commitHalfClaimer() external view onlyClone returns (bytes32) {
        return _commitHalfClaimer();
    }

    /// @notice The ed25519 public point of the half of whoever deposited ETH (P_a).
    function edPointLocker() external view onlyClone returns (bytes32) {
        return _edPointLocker();
    }

    /// @notice The ed25519 public point of the claimer's half (P_b).
    function edPointClaimer() external view onlyClone returns (bytes32) {
        return _edPointClaimer();
    }

    /// @notice The ed25519 public point of the locker's VIEW half (V_a).
    function edViewPointLocker() external view onlyClone returns (bytes32) {
        return _edViewPointLocker();
    }

    /// @notice The exact deposit amount.
    function amount() external view onlyClone returns (uint256) {
        return _amount();
    }

    /// @notice Until this moment the `locker` may mark `ready` OR refund the ETH while there is no mark.
    function readyBy() external view onlyClone returns (uint64) {
        return _readyBy();
    }

    /// @notice From this moment the claim is closed and the refund is open to anyone.
    function t1() external view onlyClone returns (uint64) {
        return _t1();
    }

    /// @notice The maker registry address FROM THE ORDER CONDITIONS (not a contract setting). Part of termsHash.
    function registry() external view onlyClone returns (address) {
        return _registry();
    }

    /// @notice The provider address declared in the quote. Checked against the registry when the order is born.
    function provider() external view onlyClone returns (address) {
        return _provider();
    }

    /// @notice The address of the key that signed the quote (for a solo maker it equals the provider).
    function quoteKey() external view onlyClone returns (address) {
        return _quoteKey();
    }

    /// @notice The quote's validity IN SECONDS - the same scale as the order deadlines and block.timestamp.
    function validUntil() external view onlyClone returns (uint64) {
        return _validUntil();
    }

    /// @notice The quote nonce: protection against presenting the same signature twice.
    function nonce() external view onlyClone returns (uint256) {
        return _nonce();
    }

    /// @notice The XMR amount from the signed quote, in atomic units.
    function xmrAmount() external view onlyClone returns (uint256) {
        return uint256(_word(W_XMR_AMOUNT));
    }

    /// @notice The create2 salt from the signed quote.
    function salt() external view onlyClone returns (bytes32) {
        return _word(W_SALT);
    }

    /// @notice The fee rate in basis points (30 = 0.30%). From the SIGNED order conditions.
    function feeBps() external view onlyClone returns (uint16) {
        return _feeBps();
    }

    /// @notice Who receives the fee. From the signed conditions; the fee is credited to them in the cashier.
    function feeRecipient() external view onlyClone returns (address payable) {
        return _feeRecipient();
    }

    /// @notice The fee in wei. Computed ONCE at creation, rounded DOWN, and part of termsHash.
    function fee() external view onlyClone returns (uint256) {
        return _fee();
    }

    /// @notice The tip paid to whoever sends `claim`, out of the payout, in the same transaction (#18).
    function claimTip() external view onlyClone returns (uint256) {
        return _claimTip();
    }

    /// @notice WHO PAYS THE FEE DEPENDS ON THE DIRECTION, and that is fixed at birth.
    function feeOnTop() external view onlyClone returns (bool) {
        return _feeOnTop();
    }

    /// @notice The fee cashier: the fee is CREDITED here, and the recipient withdraws it from here themselves.
    function cashier() external view onlyClone returns (address) {
        return _cashier();
    }

    /// @dev The quote as it was signed, reassembled from the code. Needed by `initialize` to run the EIP-712
    /// recovery exactly as the full escrow's constructor did.
    function _quote() private view returns (OrderQuote.Quote memory q) {
        q.provider = _provider();
        q.quoteKey = _quoteKey();
        q.registry = _registry();
        q.cashier = _cashier();
        q.locker = _locker();
        q.claimer = _claimer();
        q.amount = _amount();
        q.readyBy = _readyBy();
        q.t1 = _t1();
        q.salt = _word(W_SALT);
        q.commitHalfClaimer = _commitHalfClaimer();
        q.edPointClaimer = _edPointClaimer();
        q.chainId = uint256(_word(W_CHAIN_ID));
        q.feeBps = uint256(_word(W_FEE_BPS));
        q.fee = _fee();
        q.feeRecipient = address(uint160(uint256(_word(W_FEE_RECIPIENT))));
        q.validUntil = _validUntil();
        q.nonce = _nonce();
        q.xmrAmount = uint256(_word(W_XMR_AMOUNT));
        q.claimTip = _claimTip();
        q.commitHalfLocker = _commitHalfLocker();
        q.edPointLocker = _edPointLocker();
        q.edViewPointLocker = _edViewPointLocker();
    }

    /// @notice THE BIRTH OF AN ORDER. Called exactly once, by the factory, in the SAME transaction that created
    /// the clone (issue #114). It plays the role the constructor used to play for a full contract: it verifies
    /// the signed quote against the registry, checks the conditions and the fee, takes the deposit and emits
    /// `OrderTerms`. The conditions are NOT arguments and are NOT stored: they are already in the clone's code,
    /// written there by the factory, and `msg.sender` is the factory - which is also the EIP-712 domain's
    /// verifying contract, exactly as before.
    /// @dev The deposit happens here and only here; there is no separate deposit function. Exactly what follows
    /// from the direction is deposited: a buy - `amount + fee`; a sell - `amount`.
    function initialize() external payable onlyClone {
        if (_initialized) revert AlreadyInitialized();
        _initialized = true;

        OrderQuote.Quote memory quote = _quote();
        bytes32 sigR = _word(W_SIG_R);
        bytes32 sigS = _word(W_SIG_S);
        uint8 sigV = uint8(uint256(_word(W_SIG_V)));
        bytes32 commitHalfLocker_ = quote.commitHalfLocker;
        bytes32 edPointLocker_ = quote.edPointLocker;
        bytes32 edViewPointLocker_ = quote.edViewPointLocker;

        // 1) SIGNATURE. verifyingContract is msg.sender, that is, the FACTORY that called `initialize`: a
        //    signature made for another factory address will not recover here. chainId is live.
        address signer = OrderQuote.recover(quote, msg.sender, block.chainid, sigR, sigS, sigV);
        if (signer == address(0) || signer != quote.quoteKey) revert BadSignature();
        // 2) THE ORIGIN OF THE KEY - BY THE REGISTRY FROM THE CONDITIONS. Without this check the signature vouches
        //    for itself: any key would call itself a provider. The registry answers only "whose key this is".
        if (quote.registry == address(0)) revert BadRegistry();
        (bool okReg, bytes memory regReply) =
            quote.registry.staticcall(abi.encodeWithSelector(IMakerRegistry.providerOf.selector, quote.quoteKey));
        if (!okReg || regReply.length != WORD_SIZE) revert BadRegistry();
        if (abi.decode(regReply, (address)) != quote.provider) revert WrongProvider();
        // 3) THE QUOTE'S VALIDITY - IN SECONDS, like block.timestamp. No scale conversions.
        if (uint256(quote.validUntil) < block.timestamp || quote.validUntil == 0) revert QuoteExpired();
        // 4) NETWORK. Bound in the domain and in the body; a mismatch is rejected with a named reason.
        if (quote.chainId != block.chainid) revert BadChain();
        // 4b) THE FEE CASHIER - FROM THE SIGNED ORDER CONDITIONS (#103). An empty address would mean there is
        //     nowhere to credit the fee: a refusal, not "we will credit it into the void".
        if (quote.cashier == address(0)) revert BadCashier();
        // 4c) THE CASHIER MUST BE THE ONE VAULT OF THE FACTORY THAT CALLED US (#53 item 1). Comparing code hashes
        //     was not enough: a contract with the canonical vault runtime can carry crafted storage and make
        //     `depositFor` revert after the payout, leaving the claimer's half in the reverted calldata. The
        //     factory deploys the vault in its constructor and answers `cashier()`; address equality binds the
        //     storage that no code hash can see.
        (bool okCashier, bytes memory cashierReply) =
            msg.sender.staticcall(abi.encodeWithSelector(ICashierSource.cashier.selector));
        if (!okCashier || cashierReply.length != WORD_SIZE) revert BadCashier();
        if (abi.decode(cashierReply, (address)) != quote.cashier) revert BadCashier();
        // 5) ORDER CONDITIONS. An order without a commitment or a point is a broken deal. The deadlines must agree:
        //    readyBy strictly before t1, otherwise a window would return where a claim and a refund are valid at once.
        if (quote.locker == address(0) || quote.claimer == address(0) || quote.claimer == quote.locker) {
            revert BadTerms();
        }
        if (quote.commitHalfClaimer == bytes32(0) || quote.edPointClaimer == bytes32(0)) revert BadTerms();
        if (commitHalfLocker_ == bytes32(0) || edPointLocker_ == bytes32(0)) revert BadTerms();
        if (edViewPointLocker_ == bytes32(0)) revert BadTerms();
        // A COMMITMENT WITH ZERO LOW 160 BITS OPENS WITH THE HALF 0. `halfMatchesCommit` compares exactly those
        // bits of `ecrecover(0, 27, Gx, 0)`, which is the zero address. Refuse such a commitment at birth, for both
        // sides, so the half 0 cannot be a valid reveal.
        if (uint160(uint256(quote.commitHalfClaimer)) == 0) revert BadTerms();
        if (uint160(uint256(commitHalfLocker_)) == 0) revert BadTerms();
        if (quote.amount == 0) revert BadTerms();
        if (quote.xmrAmount == 0) revert BadTerms();
        // AN ORDER CANNOT BE BORN INSIDE ITS OWN CLAIM WINDOW. A quote signed before `readyBy` must be created
        // before it too; otherwise it would be claimable at once without a ready mark. `validUntil` bounds the
        // signature, not the order, so it is deliberately not tied to `readyBy` here.
        if (quote.readyBy == 0 || quote.t1 <= quote.readyBy) revert BadTerms();
        if (quote.readyBy <= block.timestamp) revert BadTerms();
        // 6) THE FEE - FROM THE SIGNED CONDITIONS, WITH ONE FORMULA.
        if (quote.feeBps > MAX_FEE_BPS) revert FeeTooHigh(quote.feeBps);
        if (quote.fee != quote.amount * quote.feeBps / BPS_DENOMINATOR) revert BadFee();
        if (quote.feeBps != 0) {
            if (
                quote.feeRecipient == address(0) || quote.feeRecipient == address(this)
                    || quote.feeRecipient == quote.cashier || quote.feeRecipient == msg.sender
            ) {
                revert BadFee();
            }
        }
        // 6b) THE CLAIM TIP COMES OUT OF THE PAYOUT (#18). No share cap is imposed here: the tip follows the claim
        //     gas price, not the sale size, and the SDK checks it against the measured claim cost. The bound is
        //     only the payout itself (`amount` on a buy, `amount - fee` on a sell), so the escrow can always pay it.
        uint256 payoutAtBirth = quote.claimer == quote.provider ? quote.amount : quote.amount - quote.fee;
        if (quote.claimTip > payoutAtBirth) revert BadTerms();
        // 7) WHO PAYS. The provider takes the ETH - a buy (fee on top); the provider deposits the ETH - a sell
        //    (the fee is deduced from the payout). The provider on neither side - a refusal.
        bool providerTakesEth = (quote.claimer == quote.provider);
        bool providerGivesEth = (quote.locker == quote.provider);
        if (providerTakesEth == providerGivesEth) revert CannotTellWhoPays();

        emit OrderTerms(
            address(this),
            quote.locker,
            quote.claimer,
            commitHalfLocker_,
            quote.commitHalfClaimer,
            edPointLocker_,
            quote.edPointClaimer,
            edViewPointLocker_,
            quote.amount,
            quote.readyBy,
            quote.t1,
            quote.registry,
            quote.provider,
            quote.quoteKey,
            // Casting to uint16 is safe because `quote.feeBps <= MAX_FEE_BPS` was checked above.
            // forge-lint: disable-next-line(unsafe-typecast)
            uint16(quote.feeBps),
            quote.fee,
            quote.feeRecipient,
            quote.claimTip
        );

        // THE DEPOSIT HAPPENS HERE AND ONLY HERE, like in the former constructor: creation and deposit are one
        // transaction, so a wallet never estimates gas against a code-less address.
        uint256 required = providerTakesEth ? quote.amount + quote.fee : quote.amount;
        if (msg.value != required) revert WrongAmount(required, msg.value);
        funded = true;
        emit Ready(address(0)); // deposit marker: `ready` is NOT set here, these are different things
    }

    /// @notice Mark readiness: "I see the XMR". Only the depositor, and only before `readyBy`.
    /// @dev This is a FLAG, not a money path: it pays nothing and credits no one.
    function markReady() external onlyClone {
        if (msg.sender != _locker()) revert NotLocker();
        if (!funded) revert NotFunded();
        if (ready) revert AlreadyReady();
        if (claimed || refunded) revert AlreadyClosed();
        if (block.timestamp >= _readyBy()) revert ReadyWindowClosed();
        ready = true;
        emit Ready(msg.sender);
    }

    /// @notice The revealed half answers the commitment-POINT: `half.G` on secp256k1 gives the address in the commit.
    /// @dev VITALIK'S TRICK: `ecrecover(0, 27, gx, half.gx mod n)` returns the address of the public key `half.G`,
    /// that is, a point times a scalar WITHOUT curve arithmetic. So the chain checks not "the hash matched" but
    /// "the half is THE VERY ONE" (#123).
    function halfMatchesCommit(bytes32 half, bytes32 commit) private pure returns (bool) {
        // A REVEALED WORD AT OR ABOVE THE CURVE ORDER IS AN ALIAS, NOT A SECOND HALF. `mulmod` alone accepts both
        // `h` and `N + h`; the contract must store only the real half so every consumer can use it.
        if (uint256(half) >= SECP_N) revert BadHalf();
        address q = ecrecover(0, 27, bytes32(SECP_GX), bytes32(mulmod(uint256(half), SECP_GX, SECP_N)));
        return uint160(uint256(commit)) == uint160(q);
    }

    /// @notice Take the ETH by presenting YOUR half. Before `readyBy` - only with `ready`, after - even without it,
    /// but always before `t1`.
    function claim(bytes32 halfClaimer) external onlyClone {
        if (claimed || refunded) revert AlreadyClosed();
        if (!ready && block.timestamp < _readyBy()) revert NotReady();
        if (block.timestamp >= _t1()) revert ClaimWindowClosed();
        if (!halfMatchesCommit(halfClaimer, _commitHalfClaimer())) revert BadHalf();

        claimed = true;
        revealedHalf = halfClaimer;
        revealedByClaimer = true;
        emit HalfRevealed(halfClaimer, true);

        // buy (feeOnTop):  the escrow holds `amount + fee`, the claimer receives `amount`.
        // sell (!feeOnTop): the escrow holds `amount`, the claimer receives `amount - fee`.
        uint256 payout = _feeOnTop() ? _amount() : _amount() - _fee();
        // THE TIP IS PAID ONLY WHEN THE CLAIM SUCCEEDS, AND ONLY TO A SENDER THAT IS NOT THE CLAIMER (#18). A claimer
        // who sends the transaction keeps the whole payout; a relayer takes the tip and the claimer receives the rest.
        // No sender is bound: the claimTip is paid to whoever sends claim, not to the claimer. If the signed tip
        // equals the payout, a third-party sender takes the whole payout and the claimer receives nothing. The
        // maker signs this value, and the SDK checks it against the measured cost of the claim.
        uint256 tip = _claimTip();
        if (tip != 0 && msg.sender != _claimer()) {
            payout -= tip;
            (bool okTip,) = msg.sender.call{value: tip}("");
            if (!okTip) revert TransferFailed();
        }
        (bool okClaimer,) = _claimer().call{value: payout}("");
        if (!okClaimer) revert TransferFailed();

        // THE FEE IS NOT SENT BUT CREDITED TO THE CASHIER: otherwise a recipient that does not accept ETH would
        // break the claim entirely.
        uint256 feeOut = _fee();
        if (feeOut != 0) {
            IFeeVault(_cashier()).depositFor{value: feeOut}(_feeRecipient());
        }
    }

    /// @notice Refund the ETH BEFORE `readyBy` WHILE THERE IS NO MARK, OR AFTER `t1`. By presenting your half; anyone
    /// may send the call.
    // The recipient is the signed locker, not a caller-chosen address.
    // aderyn-fp-next-line(eth-send-unchecked-address)
    function refund(bytes32 halfLocker) external onlyClone {
        if (claimed || refunded) revert AlreadyClosed();
        if (block.timestamp < _t1() && (block.timestamp >= _readyBy() || ready)) revert TooEarly();
        if (!halfMatchesCommit(halfLocker, _commitHalfLocker())) revert BadHalf();

        refunded = true;
        revealedHalf = halfLocker;
        revealedByClaimer = false;
        emit HalfRevealed(halfLocker, false);

        // THE WHOLE BALANCE IS RETURNED - everything deposited. The fee is NOT withheld on a refund.
        (bool ok,) = _locker().call{value: address(this).balance}("");
        if (!ok) revert TransferFailed();
    }

    /// @notice THE CLAIMER DECLINES AN OPEN ORDER while no XMR has gone out: the whole balance returns to the locker.
    /// @dev ALLOWED while `!ready && !claimed && !refunded`. `refund` needs the locker's half, so a locker who went
    /// silent cannot be refunded by anyone; when the maker refuses a funded order, this is the claimer closing the
    /// order in the locker's favour. The outcome for the locker equals their own refund - the whole balance, the fee
    /// included - and NO half is revealed. The claimer can only hurt itself: had it already sent XMR and then
    /// declined, that XMR would be stranded, so the contract FORBIDS a decline once `ready` is set (the locker has
    /// confirmed the XMR). THE NODE'S RULE THAT GOES WITH IT IS ITS OWN RECORD, NOT A SEARCH OF THE WALLET: it
    /// writes the txid of its payout together with the SIGNED TRANSACTION before relaying (`transfer` with
    /// `do_not_relay`, `get_tx_metadata`, then `relay_tx`) and afterwards looks up exactly that txid. No record
    /// means no payout was made; a recorded txid the wallet does not know means NEITHER a decline NOR a payment
    /// until that same transaction is re-broadcast - it spends the same outputs, so a second payment is impossible,
    /// and if the network will not take it the deal stays open and the node reports an error to the operator.
    /// A search by the deal's Monero address is NOT this rule: an address can be reused, and a payout for an older
    /// deal would then be mistaken for this one.
    /// AFTER `t1` A DECLINE IS STILL ALLOWED. The claim window is closed, and a refund to the same `locker` is
    /// already open; the claimer can only accelerate the outcome the locker can obtain anyway, and no half is
    /// revealed. There is no harm to the locker, so no time check is added here.
    function decline() external onlyClone {
        if (msg.sender != _claimer()) revert NotClaimer();
        if (claimed || refunded) revert AlreadyClosed();
        if (ready) revert AlreadyReady();

        refunded = true;
        emit Declined(msg.sender);

        // THE WHOLE BALANCE RETURNS, the fee included - exactly as `refund` does. NO half is revealed: nobody
        // assembles a Monero key from a declined order.
        (bool ok,) = _locker().call{value: address(this).balance}("");
        if (!ok) revert TransferFailed();
    }

    /// @notice Take ETH that arrived at the escrow BEYOND the usual paths. Only after closing, and always to `locker`.
    // The recipient is the signed locker, not a caller-chosen address.
    // aderyn-fp-next-line(eth-send-unchecked-address)
    function rescueStrayEth() external onlyClone {
        if (!claimed && !refunded) revert NotClosed();
        uint256 balance = address(this).balance;
        // A non-zero balance is the whole condition. Writing it as a positive branch keeps the exact zero guard
        // without a strict equality, which Slither's taint analysis cannot tell from a manipulable threshold.
        if (balance > 0) {
            emit StrayRescued(address(0), _locker(), balance);
            (bool ok,) = _locker().call{value: balance}("");
            if (!ok) revert TransferFailed();
            return;
        }
        revert NothingToRescue();
    }

    /// @notice Take TOKENS that arrived at the escrow BEYOND the usual paths. The same rules as for the ETH path.
    /// @dev THE CALLS ARE LOW-LEVEL: `balanceOf(address)` = 0x70a08231, `transfer(address,uint256)` = 0xa9059cbb.
    function rescueToken(address token) external onlyClone {
        if (!claimed && !refunded) revert NotClosed();
        if (token == address(0) || token.code.length == 0) revert BadToken();

        (bool okBalance, bytes memory balanceReply) =
            token.staticcall(
                abi.encodeWithSelector(bytes4(0x70a08231), address(this)) // balanceOf(address)
            );
        if (!okBalance || balanceReply.length != WORD_SIZE) revert BadToken();
        uint256 balance = abi.decode(balanceReply, (uint256));
        // Keep the token path in the same positive-branch form as the ETH rescue: the zero guard is exact, and no
        // strict equality is needed to express it.
        if (balance > 0) {
            emit StrayRescued(token, _locker(), balance);

            (bool okTransfer, bytes memory transferReply) =
                token.call(
                    abi.encodeWithSelector(bytes4(0xa9059cbb), _locker(), balance) // transfer(address,uint256)
                );
            if (!okTransfer) revert TransferFailed();
            if (transferReply.length != 0 && (transferReply.length < WORD_SIZE || !abi.decode(transferReply, (bool)))) {
                revert TransferFailed();
            }
            return;
        }
        revert NothingToRescue();
    }

    /// @notice The order conditions as a single hash: both sides compare them without retelling each other the fields.
    function termsHash() external view onlyClone returns (bytes32) {
        return keccak256(
            abi.encode(
                _locker(),
                _claimer(),
                _commitHalfLocker(),
                _commitHalfClaimer(),
                _edPointLocker(),
                _edPointClaimer(),
                _edViewPointLocker(),
                _amount(),
                _readyBy(),
                _t1(),
                address(this),
                block.chainid,
                _registry(),
                _cashier(),
                _feeBps(),
                _fee(),
                _feeRecipient(),
                _claimTip(),
                uint256(_word(W_XMR_AMOUNT))
            )
        );
    }

    /// @notice The fee rate under the node's former name: the same as `feeBps()`.
    function providerFeeBps() external view onlyClone returns (uint16) {
        return _feeBps();
    }

    /// @notice The fee recipient under the node's former name: the same as `feeRecipient()`.
    function providerFeeRecipient() external view onlyClone returns (address payable) {
        return _feeRecipient();
    }

    /// @notice The state in one call (for the frontend and the watchtower): funded, claimed, refunded, balance.
    function status()
        external
        view
        onlyClone
        returns (bool isFunded, bool isClaimed, bool isRefunded, uint256 balance)
    {
        return (funded, claimed, refunded, address(this).balance);
    }
}
