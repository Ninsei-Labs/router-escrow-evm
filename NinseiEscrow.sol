// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {OrderQuote} from "./OrderQuote.sol";
import {NinseiFeeVault} from "./NinseiFeeVault.sol";

/// @notice What the escrow asks the REGISTRY named in the order conditions: whose quote key this is.
/// @dev The minimal interface is declared here rather than in a separate file: the escrow does not "know"
/// registries, it can make exactly one call and executes what is signed in the conditions (decision 13).
/// There can be any number of registries, and anyone deploys their own without protocol changes.
interface IMakerRegistry {
    function providerOf(address key) external view returns (address);
}

/// @notice What the escrow asks the CASHIER: credit the fee to the recipient. Sending it directly is not
/// allowed - a recipient that does not accept ETH would break the claim (doc 52 §13).
interface IFeeVault {
    function depositFor(address recipient) external payable;
}

/// @title NinseiEscrow - the escrow of a single XMR<->EVM deal
///
/// WHAT IT IS. One contract = one order. One side deposits native ETH, the other takes it by presenting THEIR
/// HALF of the Monero spend key. That half becomes public in the process - and that is exactly what ties the
/// EVM leg to the Monero leg: from the two halves the sides assemble the key to the shared address.
/// Analysis: .hermes/docs/27-half-release-by-settlement.md.
///
/// WHAT IS NOT HERE. No owner, no admin functions, no upgrade, no proxy, no oracle, no pause. The maker
/// registry is NOT a contract setting: it comes in the order conditions and is part of termsHash.
///
/// THE SIGNED QUOTE IS VERIFIED HERE, NOT IN THE CLIENT. When an order is born the escrow recovers the signer
/// of the EIP-712 quote (the format in OrderQuote.sol, the same as on the node and in the SDK), requires it to
/// be exactly the key named in the quote, and requires that key, by the REGISTRY FROM THE CONDITIONS, to belong
/// to the declared provider: providerOf(quoteKey) == provider. Without this the signature would vouch for itself.
///
/// THE CENTRAL DECISION: THE FUNCTION THAT MOVES THE ETH IS THE ONE THAT RELEASES THE HALF. The half used to
/// sit in the contract encrypted and be opened by the recipient at once - hence a race that no deadlines cured.
/// Now the half is not pre-transferred: settlement itself publishes it. `claim` publishes the half of whoever
/// takes the ETH; `refund` - of whoever deposited it. Hence the property: without their own half nobody can
/// take the Monero, and taking the ETH without giving the Monero is impossible, because the half leaves exactly
/// together with the ETH.
///
/// THERE ARE TWO DEADLINES, AND AT EVERY MOMENT EXACTLY ONE ACTION IS VALID (the Athanor/COMIT rule, issue #88).
/// - `readyBy`: before it the `locker` either marks `ready` ("I see the XMR") OR refunds their ETH while there
///   is no mark. This is the only window where the DEPOSITOR decides: they must either mark the arrival or exit.
///   `claim` here is allowed ONLY with `ready` set.
/// - from `readyBy` to `t1`: `claim` is open EVEN WITHOUT `ready` - the second side takes the ETH with their
///   half if the depositor did not move. There is no refund in this window for anyone.
/// - from `t1`: `claim` is closed, `refund` is open to anyone (the watchtower role), and the recipient is always `locker`.
/// THE WINDOWS DO NOT OVERLAP BY A SINGLE SECOND: `claim` requires `ready || now >= readyBy`, while `refund` is
/// open only with `!ready` BEFORE `readyBy` or after `t1`; an overlap would bring back a dispute decided by gas.
///
/// WHY THE CLAIM IS OPEN BY TIME AFTER `readyBy`, EVEN THOUGH THE CONTRACT CANNOT SEE MONERO. The contract
/// cannot verify that XMR was sent. So the claimer could in principle take the ETH without sending a single
/// atom of XMR. This risk is ACCEPTED DELIBERATELY, but only as a consequence of the depositor's silence:
/// taking the ETH without sending anything is possible ONLY if the depositor did NOT refund their ETH before
/// `readyBy`. That is their duty (the same as in Athanor and COMIT), and both of our sides carry it out: the
/// user sees a warning before paying and their client refunds the ETH itself, while the maker node is always
/// online. In exchange a deadlock is gone: previously a silent depositor locked the counterparty's XMR until
/// `t1`, and forever if they never returned.
///
/// AN IMPORTANT PROPERTY THAT THIS DOES NOT BREAK. `claim` publishes the CLAIMER's half. So a depositor who
/// comes back later (for instance, a user with a recovery file) assembles the spend key from it and still
/// withdraws their XMR. In COMIT, `punish` loses the XMR - here it does not.
///
/// WHAT THE CONTRACT STILL DOES NOT GUARANTEE. It does not verify that the half is TIED to the Monero address:
/// ed25519 is absent from the EVM as a primitive. That tie is confirmed by a DLEQ proof, checked by the side
/// that carries the risk, BEFORE acting (docs 20 §12 and 28). The contract here holds the money by the rules
/// and makes the obligations immutable; it is not an arbiter of the half's correctness.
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
    /// @notice The order is still OPEN: there is nothing to rescue while it is open - only `claim` and `refund` move money.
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

    /// @notice THE ONLY cap on the fee rate in basis points: 200 = 2%. It is not duplicated anywhere else.
    /// @dev The rate now comes from the SIGNED order conditions rather than from a contract setting, so the cap
    /// must sit where the fee is taken - in the escrow. A typo in a digit (3000 instead of 300) would cost a third
    /// of a deal; 2% bounds the damage and leaves the fee policy room inside the cap.
    uint16 public constant MAX_FEE_BPS = 200;

    /// @notice The x-coordinate of the base point G on secp256k1. Needed by the `ecrecover` trick with which the
    /// chain checks that a revealed half answers the commitment-POINT (#123).
    uint256 private constant SECP_GX = 0x79BE667EF9DCBBAC55A06295CE870B07029BFCDB2DCE28D959F2815B16F81798;
    /// @notice The order of the secp256k1 group: `half·gx` is reduced by it in the `ecrecover` trick.
    uint256 private constant SECP_N = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;

    /// @notice Who deposited the ETH. Only they set `ready`; the ETH is always refunded to them too.
    address payable public immutable locker;
    /// @notice Who takes the ETH by presenting their half.
    address payable public immutable claimer;

    /// @notice The commitment to the half of whoever deposited ETH: `keccak256(x || y)` of the secp256k1 point
    /// `half·G`, that is, the ADDRESS of that point. Not `keccak256(half)`: the commitment holds the POINT, and on
    /// reveal the chain checks it with the `ecrecover` trick (`halfMatchesCommit`), not hash equality of a number (#123).
    bytes32 public immutable commitHalfLocker;
    /// @notice The commitment to the half of whoever takes the ETH: the same `keccak256` of the point `half·G`.
    bytes32 public immutable commitHalfClaimer;

    /// @notice The ed25519 public point of the half of whoever deposited ETH (P_a). Needed by a side to assemble the address.
    bytes32 public immutable edPointLocker;
    /// @notice The ed25519 public point of the claimer's half (P_b).
    bytes32 public immutable edPointClaimer;
    /// @notice The ed25519 public point of the locker's VIEW half (V_a).
    /// @dev Needed by the claimer to assemble the shared Monero address FROM THE ORDER FIELDS: the address is the
    /// sum of four points - the spend halves and the view halves. It is exactly as public as the address itself.
    /// Revealing someone else's spend half for this is not required.
    bytes32 public immutable edViewPointLocker;

    /// @notice The exact deposit amount: a discrepancy after the half is revealed is irreversible.
    uint256 public immutable amount;
    /// @notice Until this moment the `locker` may mark `ready` OR refund the ETH while there is no mark.
    /// @dev From `readyBy` the claim is open to any claimer and WITHOUT a mark - all the way to `t1`.
    uint64 public immutable readyBy;
    /// @notice From this moment the claim is closed and the refund is open to anyone.
    uint64 public immutable t1;

    /// @notice The maker registry address FROM THE ORDER CONDITIONS (not a contract setting). It is part of termsHash.
    address public immutable registry;
    /// @notice The provider address declared in the quote. Checked against the registry when the order is born.
    address public immutable provider;
    /// @notice The address of the key that signed the quote (for a solo maker it equals the provider).
    address public immutable quoteKey;
    /// @notice The quote's validity IN SECONDS - the same scale as the order deadlines (readyBy, t1), the windows
    /// and block.timestamp. One unit for the whole contract: a conversion between scales here would be the only
    /// place where a factor-of-a-thousand error goes unnoticed.
    uint64 public immutable validUntil;
    /// @notice The quote nonce: protection against presenting the same signature twice.
    uint256 public immutable nonce;

    /// @notice The fee rate in basis points (30 = 0.30%). From the SIGNED order conditions.
    uint16 public immutable feeBps;
    /// @notice Who receives the fee. From the signed conditions; the fee is credited to them in the cashier.
    address payable public immutable feeRecipient;
    /// @notice The fee in wei. Computed ONCE at creation, rounded DOWN, and part of termsHash.
    uint256 public immutable fee;
    /// @notice WHO PAYS THE FEE DEPENDS ON THE DIRECTION, and that is fixed at birth.
    /// @dev true - a buy (the provider takes the ETH): the fee is paid ON TOP of the user-locker's deposit, and the
    /// claimer receives exactly `amount`. false - a sell (the provider deposits ETH): the fee is DEDUCTED from the
    /// payment to the user-claimer, who receives `amount - fee`. In both cases the interface user pays the fee, not the provider.
    bool public immutable feeOnTop;

    /// @notice The fee cashier: the fee is CREDITED here, and the recipient withdraws it from here themselves.
    address public immutable cashier;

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
        address feeRecipient
    );
    /// @notice A readiness mark: from this moment a claim is allowed.
    event Ready(address indexed by);
    /// @notice Surplus that arrived at the escrow BEYOND the usual paths has been sent to the ETH depositor.
    /// @dev One event for both rescue paths: `token == address(0)` means native ETH, otherwise a token address.
    event StrayRescued(address indexed token, address indexed to, uint256 amount);

    /// @param quote the signed set of order conditions (format - OrderQuote.sol)
    /// @param sigR the quote signature, r (32)
    /// @param sigS the quote signature, s (32); must be low (EIP-2)
    /// @param sigV the quote signature, v: 0/1 or 27/28
    /// @param commitHalfLocker_ keccak256 of the locker's half
    /// @param edPointLocker_ the ed25519 public point of the locker's half (P_a)
    /// @param edViewPointLocker_ the ed25519 public point of the locker's VIEW half (V_a)
    /// @dev The fee cashier comes in the QUOTE itself (field `cashier`) and is part of `termsHash`: it is part of
    /// the signed order conditions, not a factory setting (#103).
    ///
    /// THE CONSTRUCTOR IS PAYABLE: creation and deposit are one transaction. Otherwise the wallet estimates the
    /// second transaction at an address that has no code yet, and a valid transaction fails on an underestimated gas limit.
    constructor(
        OrderQuote.Quote memory quote,
        bytes32 sigR,
        bytes32 sigS,
        uint8 sigV,
        bytes32 commitHalfLocker_,
        bytes32 edPointLocker_,
        bytes32 edViewPointLocker_
    ) payable {
        // 1) SIGNATURE. verifyingContract is msg.sender, that is, the FACTORY creating the order: a signature made
        //    for another factory address will not recover here. chainId is live.
        address signer = OrderQuote.recover(quote, msg.sender, block.chainid, sigR, sigS, sigV);
        if (signer == address(0) || signer != quote.quoteKey) revert BadSignature();
        // 2) THE ORIGIN OF THE KEY - BY THE REGISTRY FROM THE CONDITIONS. Without this check the signature vouches for
        //    itself: any key would call itself a provider. The registry answers only "whose key this is".
        if (quote.registry == address(0)) revert BadRegistry();
        (bool okReg, bytes memory regReply) =
            quote.registry.staticcall(abi.encodeWithSelector(IMakerRegistry.providerOf.selector, quote.quoteKey));
        if (!okReg || regReply.length != 32) revert BadRegistry();
        if (abi.decode(regReply, (address)) != quote.provider) revert WrongProvider();
        // 3) THE QUOTE'S VALIDITY - IN SECONDS, like block.timestamp. No scale conversions: a single time unit (seconds)
        //    removes the place where a factor-of-a-thousand error lived silently.
        if (uint256(quote.validUntil) < block.timestamp || quote.validUntil == 0) revert QuoteExpired();
        // 4) NETWORK. Bound in the domain and in the body; a mismatch is rejected with a named reason, not a generic
        //    "the signature did not match".
        if (quote.chainId != block.chainid) revert BadChain();
        // 4b) THE FEE CASHIER - FROM THE SIGNED ORDER CONDITIONS, not a factory setting (#103). An empty address would
        //     mean there is nowhere to credit the fee: a refusal, not "we will credit it into the void".
        if (quote.cashier == address(0)) revert BadCashier();
        // 4c) THE CASHIER MUST BE AN INSTANCE OF THE CANONICAL NinseiFeeVault (#122). The cashier address is named by a
        //     side (the buyer in a buy, the node in a sell), and the single "not zero" check was not enough: a foreign
        //     contract with a `depositFor` that REVERTS broke `claim`. And a failed `claim` still lands in a block -
        //     together with the claimer's half in the calldata; the other side assembled the key and took the XMR, while
        //     the ETH after `t1` was refunded to the depositor via `refund`. A foreign code's refusal must not obstruct
        //     the claim and the reveal - so a cashier whose CODE is not the canonical one is rejected HERE, at order
        //     birth, before any money and before the quote signature. NinseiFeeVault has no constructor and no immutable
        //     fields, so its code hash is the same for all instances, and `depositFor` reverts only on the zero recipient
        //     (with `fee > 0` that is already forbidden by the `BadFee` check).
        if (quote.cashier.codehash != keccak256(type(NinseiFeeVault).runtimeCode)) revert BadCashier();
        // 5) ORDER CONDITIONS. An order without a commitment or a point is a broken deal. The deadlines must agree:
        //    readyBy strictly before t1, otherwise a window would return where a claim and a refund are valid at once.
        if (quote.locker == address(0) || quote.claimer == address(0) || quote.claimer == quote.locker) {
            revert BadTerms();
        }
        if (quote.commitHalfClaimer == bytes32(0) || quote.edPointClaimer == bytes32(0)) revert BadTerms();
        if (commitHalfLocker_ == bytes32(0) || edPointLocker_ == bytes32(0)) revert BadTerms();
        // THE VIEW POINT IS ALSO MANDATORY: without it the Monero address cannot be assembled from the order.
        if (edViewPointLocker_ == bytes32(0)) revert BadTerms();
        if (quote.amount == 0) revert BadTerms();
        if (quote.readyBy == 0 || quote.t1 <= quote.readyBy) revert BadTerms();
        // 6) THE FEE - FROM THE SIGNED CONDITIONS, WITH ONE FORMULA. The rate is not above the cap; the value in wei
        //    must match the formula amount * bps / 10000 (rounded down); an empty recipient with a non-zero rate is a
        //    broken order (the fee would burn).
        if (quote.feeBps > MAX_FEE_BPS) revert FeeTooHigh(quote.feeBps);
        if (quote.fee != quote.amount * quote.feeBps / 10000) revert BadFee();
        if (quote.feeBps != 0 && quote.feeRecipient == address(0)) revert BadFee();
        // 7) WHO PAYS. The fee is always paid by the INTERFACE USER - the side that is NOT the provider. The provider is
        //    known from the quote; the order side that equals them is the provider. The provider takes the ETH - a buy
        //    (fee on top of the deposit); the provider deposits the ETH - a sell (the fee is deducted from the payout).
        //    The provider is named on neither side - there is nothing to tell, a refusal.
        bool providerTakesEth = (quote.claimer == quote.provider);
        bool providerGivesEth = (quote.locker == quote.provider);
        if (providerTakesEth == providerGivesEth) revert CannotTellWhoPays();

        locker = payable(quote.locker);
        claimer = payable(quote.claimer);
        commitHalfLocker = commitHalfLocker_;
        commitHalfClaimer = quote.commitHalfClaimer;
        edPointLocker = edPointLocker_;
        edPointClaimer = quote.edPointClaimer;
        edViewPointLocker = edViewPointLocker_;
        amount = quote.amount;
        readyBy = quote.readyBy;
        t1 = quote.t1;
        registry = quote.registry;
        provider = quote.provider;
        quoteKey = quote.quoteKey;
        validUntil = quote.validUntil;
        nonce = quote.nonce;
        feeBps = uint16(quote.feeBps);
        fee = quote.fee;
        feeRecipient = payable(quote.feeRecipient);
        feeOnTop = providerTakesEth;
        cashier = quote.cashier;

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
            uint16(quote.feeBps),
            quote.fee,
            quote.feeRecipient
        );

        // THE DEPOSIT HAPPENS HERE AND ONLY HERE. There is no separate deposit function: the two-step path
        // ("create empty, deposit with a second call") was the single source of locked money.
        // EXACTLY WHAT FOLLOWS FROM THE DIRECTION IS DEPOSITED: a buy - `amount + fee` (the fee on top, paid by the
        // user), a sell - `amount` (the fee is withheld from the payout on `claim`).
        uint256 required = feeOnTop ? quote.amount + quote.fee : quote.amount;
        if (msg.value != required) revert WrongAmount(required, msg.value);
        funded = true;
        emit Ready(address(0)); // deposit marker: `ready` is NOT set here, these are different things
    }

    /// @notice Mark readiness: "I see the XMR". Only the depositor, and only before `readyBy`.
    /// @dev This is a FLAG, not a money path: it pays nothing and credits no one. A false mark harms the one who
    /// set it: the claimer will take the ETH, the half will become public - and they will collect the Monero.
    function markReady() external {
        if (msg.sender != locker) revert NotLocker();
        if (!funded) revert NotFunded();
        if (claimed || refunded) revert AlreadyClosed();
        if (block.timestamp >= readyBy) revert ReadyWindowClosed();
        if (ready) revert AlreadyClosed();
        ready = true;
        emit Ready(msg.sender);
    }

    /// @notice The revealed half answers the commitment-POINT: `half·G` on secp256k1 gives the address in the commit.
    /// @dev VITALIK'S TRICK ("you can kinda abuse ecrecover to do ecmul in secp256k1 today"):
    /// `ecrecover(0, 27, gx, half·gx mod n)` returns the address of the public key `half·G`, that is, a point times
    /// a scalar WITHOUT curve arithmetic. So the chain checks not "the hash matched" but "the half is THE VERY ONE":
    /// previously `keccak256(half)` accepted any number with a matching hash, and the ETH depositor could commit to
    /// `keccak256(garbage)`, refund the ETH with that garbage, and lock the counterparty's XMR (#123). The commitment
    /// ties the half to a secp256k1 point, and the point is tied to the ed25519 point and the Monero address by DLEQ -
    /// a proof the risk-carrying side checks BEFORE paying. Analysis: .hermes/docs/55-redeploy-pending.md.
    function halfMatchesCommit(bytes32 half, bytes32 commit) private pure returns (bool) {
        address q = ecrecover(0, 27, bytes32(SECP_GX), bytes32(mulmod(uint256(half), SECP_GX, SECP_N)));
        return uint160(uint256(commit)) == uint160(q);
    }

    /// @notice Take the ETH by presenting YOUR half. Before `readyBy` - only with `ready`, after - even without it,
    /// but always before `t1`.
    /// @dev A CLAIM WITHOUT `ready` IS THE RESOLUTION OF issue #88. Only the depositor may set the `ready` mark, and
    /// only before `readyBy`; if they did not and did not refund their ETH, the second side takes the ETH with their
    /// half without waiting for `t1`. So a silent depositor no longer locks the counterparty's XMR.
    /// @dev The half is stored in state BEFORE the transfer: it is the public proof tying the EVM leg to the Monero leg.
    function claim(bytes32 halfClaimer) external {
        if (claimed || refunded) revert AlreadyClosed();
        // `ready || now >= readyBy`: BEFORE readyBy the mark is mandatory, AFTER - it is not. Before t1 - always.
        if (!ready && block.timestamp < readyBy) revert NotReady();
        if (block.timestamp >= t1) revert ClaimWindowClosed();
        if (!halfMatchesCommit(halfClaimer, commitHalfClaimer)) revert BadHalf();

        claimed = true;
        revealedHalf = halfClaimer;
        revealedByClaimer = true;
        emit HalfRevealed(halfClaimer, true);

        // THE PAYOUT DEPENDS ON THE DIRECTION, which was fixed at birth.
        //   buy (feeOnTop):  the escrow holds `amount + fee`, the claimer receives `amount`.
        //   sell (!feeOnTop): the escrow holds `amount`, the claimer receives `amount - fee`.
        // IN BOTH CASES the fee goes to the recipient, and what the claimer paid is exactly what was signed.
        uint256 payout = feeOnTop ? amount : amount - fee;
        (bool okClaimer,) = claimer.call{value: payout}("");
        if (!okClaimer) revert TransferFailed();

        // THE FEE IS NOT SENT BUT CREDITED TO THE CASHIER: otherwise a recipient that does not accept ETH would break
        // the claim entirely. The cashier always accepts ETH, and the recipient withdraws their own (`withdraw`).
        uint256 feeOut = fee;
        if (feeOut != 0) {
            IFeeVault(cashier).depositFor{value: feeOut}(feeRecipient);
        }
    }

    /// @notice Refund the ETH BEFORE `readyBy` WHILE THERE IS NO MARK, OR AFTER `t1`. By presenting your half; anyone
    /// may send the call.
    /// @dev TWO WINDOWS, AND NEITHER OVERLAPS `claim`. (1) BEFORE `readyBy` without a mark: a depositor who does not
    /// see the XMR must exit the deal themselves - and the refund publishes their half, from which the other side
    /// takes their XMR. (2) AFTER `t1`: if the claim did not happen, anyone may refund - otherwise the depositor
    /// could be frozen forever, and the watchtower takes on that role.
    /// @dev Anyone - because otherwise the depositor could be frozen. The recipient is always `locker`: no other
    /// recipient is hard-wired in the contract, so the caller cannot redirect anything to themselves.
    function refund(bytes32 halfLocker) external {
        if (claimed || refunded) revert AlreadyClosed();
        if (block.timestamp < t1 && (block.timestamp >= readyBy || ready)) revert TooEarly();
        if (!halfMatchesCommit(halfLocker, commitHalfLocker)) revert BadHalf();

        refunded = true;
        revealedHalf = halfLocker;
        revealedByClaimer = false;
        emit HalfRevealed(halfLocker, false);

        // THE WHOLE BALANCE IS RETURNED - that is, everything deposited. The fee is NOT withheld on a refund:
        // a failed deal must cost the depositor nothing.
        (bool ok,) = locker.call{value: address(this).balance}("");
        if (!ok) revert TransferFailed();
    }

    /// @notice Take ETH that arrived at the escrow BEYOND the usual paths. Only after closing, and always to `locker`.
    /// @dev Anyone may call - otherwise the one who is owed could be frozen simply by not calling the function.
    /// The recipient here is NOT a parameter, it is hard-wired - `locker`. While the order is open, money is moved by
    /// exactly two paths - `claim` and `refund`; they cannot be bypassed, or the depositor would rob the claimer.
    function rescueStrayEth() external {
        if (!claimed && !refunded) revert NotClosed();
        uint256 balance = address(this).balance;
        if (balance == 0) revert NothingToRescue();
        // EVENT FIRST, TRANSFER SECOND: the recipient learns the amount even on reentry. Reentry is harmless: the order
        // state does not change, the recipient is hard-wired, and `call` transfers EXACTLY the balance read.
        emit StrayRescued(address(0), locker, balance);
        (bool ok,) = locker.call{value: balance}("");
        if (!ok) revert TransferFailed();
    }

    /// @notice Take TOKENS that arrived at the escrow BEYOND the usual paths. The same rules as for the ETH path.
    /// @dev The contract neither accepts nor moves tokens. POLICY: tokens sent by a THIRD PARTY go to the ETH
    /// DEPOSITOR, not to the sender: ERC-20 does not report who transferred the funds, so "return to whoever sent"
    /// is technically impossible. In exchange the recipient is not a parameter, and the caller cannot redirect someone else's.
    /// @dev THE CALLS ARE LOW-LEVEL: the contract has zero external dependencies, so the selectors are computed
    /// explicitly (`balanceOf(address)` = 0x70a08231, `transfer(address,uint256)` = 0xa9059cbb). Both answers are
    /// checked: the balance must be EXACTLY one word, and the transfer must be not only successful but NOT FALSE.
    /// An empty answer is not a refusal: that is how tokens that do not return `bool` behave.
    function rescueToken(address token) external {
        if (!claimed && !refunded) revert NotClosed();
        // AN ADDRESS WITHOUT CODE IS NOT A TOKEN: a call to a codeless address succeeds and simply returns nothing, while
        // a precompiled contract (for example SHA-256, 0x02) answers with data without having any code at all.
        if (token == address(0) || token.code.length == 0) revert BadToken();

        (bool okBalance, bytes memory balanceReply) =
            token.staticcall(
                abi.encodeWithSelector(bytes4(0x70a08231), address(this)) // balanceOf(address)
            );
        if (!okBalance || balanceReply.length != 32) revert BadToken();
        uint256 balance = abi.decode(balanceReply, (uint256));
        if (balance == 0) revert NothingToRescue();

        emit StrayRescued(token, locker, balance);

        (bool okTransfer, bytes memory transferReply) =
            token.call(
                abi.encodeWithSelector(bytes4(0xa9059cbb), locker, balance) // transfer(address,uint256)
            );
        if (!okTransfer) revert TransferFailed();
        if (transferReply.length != 0 && (transferReply.length < 32 || !abi.decode(transferReply, (bool)))) {
            revert TransferFailed();
        }
    }

    /// @notice The order conditions as a single hash: both sides compare them without retelling each other the fields.
    /// @dev Includes the commitments AND ALL the order points, including the locker's VIEW point: the order is as in OrderTerms.
    /// @dev THE REGISTRY ADDRESS, THE FEE CASHIER, THE RATE AND THE FEE RECIPIENT ARE PART OF THE DIGEST. The registry -
    /// because it names WHOSE the signing key is considered to be (decision 13); the cashier - so that the interface fee
    /// is not smeared across makers' cashiers and cannot be swapped after signing (#103); the rate and the recipient -
    /// because the fee is signed and must not be slipped in after signing. The `fee` value is stored as a number, so
    /// rounding cannot be recomputed differently by one of the sides.
    function termsHash() external view returns (bytes32) {
        return keccak256(
            abi.encode(
                locker,
                claimer,
                commitHalfLocker,
                commitHalfClaimer,
                edPointLocker,
                edPointClaimer,
                edViewPointLocker,
                amount,
                readyBy,
                t1,
                address(this),
                block.chainid,
                registry,
                cashier,
                feeBps,
                fee,
                feeRecipient
            )
        );
    }

    /// @notice The fee rate under the node's former name: the same as `feeBps()`. Kept so that a node reading an
    /// order's fee by the old name does not diverge from the contract.
    function providerFeeBps() external view returns (uint16) {
        return feeBps;
    }

    /// @notice The fee recipient under the node's former name: the same as `feeRecipient()`.
    function providerFeeRecipient() external view returns (address payable) {
        return feeRecipient;
    }

    /// @notice The state in one call (for the frontend and the watchtower): funded, claimed, refunded, balance.
    function status() external view returns (bool isFunded, bool isClaimed, bool isRefunded, uint256 balance) {
        return (funded, claimed, refunded, address(this).balance);
    }
}
