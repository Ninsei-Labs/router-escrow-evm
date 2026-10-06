// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ArrakisEscrow} from "../ArrakisEscrow.sol";
import {ArrakisEscrowFactory} from "../ArrakisEscrowFactory.sol";
import {ArrakisFeeVault} from "../ArrakisFeeVault.sol";
import {ArrakisMakerRegistry} from "../ArrakisMakerRegistry.sol";
import {OrderQuote} from "../OrderQuote.sol";

/// @dev Минимальный интерфейс чит-кодов Foundry. Объявлен здесь, а не взят из forge-std, осознанно:
/// правило «ноль зависимостей» касается и тестов - лишний submodule в репозитории не нужен.
interface Vm {
    function deal(address who, uint256 amount) external;
    function warp(uint256 timestamp) external;
    function prank(address who) external;
    /// @dev Нужен там, где важно не «упало вообще», а ТОЧНАЯ причина отказа.
    function expectRevert(bytes4 selector) external;
    /// @dev Подпись котировки в тесте: ключ маркера, дайджест EIP-712 -> (v, r, s). Порядок возврата
    /// именно такой у Foundry.
    function sign(uint256 privateKey, bytes32 digest) external pure returns (uint8 v, bytes32 r, bytes32 s);
    /// @dev Адрес ключа. Нужен, чтобы не печатать адрес рядом с ключом и не рассинхронизировать их.
    function addr(uint256 privateKey) external pure returns (address);
}

/// @dev РЕЕСТР-СТЕНД: отвечает `providerOf(key)` и больше ничего. Эскроу не «знает» реестры, поэтому в
/// проверках он говорит с этим контрактом ровно так же, как с настоящим: тот же единственный вызов.
contract TestRegistry {
    mapping(address => address) private _providerOf;

    function setProviderOf(address key, address provider) external { _providerOf[key] = provider; }
    function providerOf(address key) external view returns (address) { return _providerOf[key]; }
}

/// @dev Атакующий: он `claimer`, получает ETH и в этот момент пытается войти в контракт снова.
/// Повторный забор обязан быть отвергнут: взять дважды нельзя. Владельцем ключа не является - котировку
/// называет он, а подписывает делегированный ключ (см. testReentrantClaimerCannotTakeTwice).
contract ReentrantClaimer {
    ArrakisEscrow public escrow;
    bytes32 public half;
    bool public claimAgainReverted;
    bool private entered;

    function setEscrow(ArrakisEscrow escrow_) external { escrow = escrow_; }
    function setHalf(bytes32 half_) external { half = half_; }

    receive() external payable {
        if (entered) return;
        entered = true;
        try escrow.claim(half) { claimAgainReverted = false; } catch { claimAgainReverted = true; }
    }
}

/// @dev Получатель, который НЕ принимает нативный актив: ни `receive()`, ни `fallback()`.
/// Им проверяется граница I9 из аудита и §13 дока 52: перевод идёт `call` с проверкой `ok`, поэтому такой
/// получатель останавливает расчёт - если платить ему НАПРЯМУЮ. Именно поэтому комиссия идёт в кассу.
contract RefusingTaker {
}

/// @dev Касса-ДВОЙНИК (#122): у неё ЕСТЬ `depositFor`, но код другой, и вызов ОТКАТЫВАЕТ. Именно такой
/// кассой вносивший валил `claim` мейкера: упавшая транзакция несла половину в calldata, вторая сторона
/// собирала ключ и забирала XMR, а ETH возвращался через `refund`. Эскроу обязан отвергнуть её по хешу кода.
contract RevertingCashier {
    function depositFor(address) external payable { revert("this cashier always reverts"); }
}

/// @dev Минимальный ERC-20 для проверки ТОКЕННОЙ спасательной функции: ровно то, что она вызывает, -
/// `balanceOf` и `transfer`. Внешних библиотек нет: у тестов, как и у контракта, ноль зависимостей.
contract TestToken {
    mapping(address => uint256) public balanceOf;

    function mint(address to, uint256 amount) external { balanceOf[to] += amount; }

    function transfer(address to, uint256 amount) external returns (bool) {
        if (balanceOf[msg.sender] < amount) return false;
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

/// @dev Токен, который ЛЖЁТ: `transfer` отвечает `false` вместо перевода. Спасательная обязана считать это
/// отказом - иначе она объявила бы успех, ничего не отправив.
contract LyingToken {
    function balanceOf(address) external pure returns (uint256) { return 1 ether; }
    function transfer(address, uint256) external pure returns (bool) { return false; }
}

/// @dev `balanceOf` есть, а `transfer` НЕТ вовсе: вызов упрётся в отсутствующий селектор (реверт), и это
/// тоже отказ, а не молчание.
contract TokenWithoutTransfer {
    function balanceOf(address) external pure returns (uint256) { return 1 ether; }
}

contract ArrakisEscrowTest {
    Vm private constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    /// @dev Кошелёк провайдера (майкера): он же подписант котировок в соло-случае. Ключ взят тот же, что
    /// в tools/check-quote-eip712.mjs, чтобы вектор оттуда проверялся и здесь.
    uint256 private constant PROVIDER_PK = 0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d;
    /// @dev Ключ ВНОСЯЩЕГО ПО ПОДПИСИ (issue #97, часть A): им подписывается ДАЙДЖЕСТ КОТИРОВКИ, и фабрика
    /// восстанавливает его в `locker`. Ключ взят из памяти Anvil - контур, не деньги.
    uint256 private constant DEPOSITOR_PK = 0x5de4111afa1a4b94908f83103eb1f1706367c2e68ca870fc3fb9a804cdab365a;
    /// @dev Делегированный ключ котировок (другая пара, тоже из проверки формата).
    uint256 private constant DELEG_PK = 0x8b3a350cf5c34c9194ca85829a2df0ec3153be0318b5e2d3348e872092edffba;

    address payable private constant LOCKER = payable(address(0xA11CE));       // пользователь в покупке
    address payable private constant USER = payable(address(0xB0B));          // пользователь в продаже
    address payable private constant STRANGER = payable(address(0x5EE));
    /// @dev Получатель комиссии. Отдельный адрес, а не стороны ордера: иначе начисление комиссии нельзя
    /// было бы отличить от выплаты по ордеру и проверка стала бы ничего не значащей.
    address payable private constant FEE_TO = payable(address(0xFEE));
    uint16 private constant FEE_BPS = 30;      // 0.30%

    uint256 private constant AMOUNT = 1 ether;
    /// @dev Лишнее, попавшее в эскроу ПОМИМО обычных путей: на нём проверяются спасательные функции.
    uint256 private constant EXTRA = 0.1 ether;
    /// @dev Сумма токенов на эскроу в токенных проверках (18 знаков, как у обычного ERC-20).
    uint256 private constant TOKEN_AMOUNT = 1_000 ether;
    uint64 private constant READY_BY = 1_000_000;
    uint64 private constant T1 = 2_000_000;
    /// @dev Момент между READY_BY и T1: окно ЗАБОРА. Здесь claim валиден и БЕЗ отметки (issue #88).
    uint64 private constant MID = 1_500_000;
    /// @dev Срок годности котировки - В СЕКУНДАХ, в ТОЙ ЖЕ шкале, что сроки ордера и block.timestamp.
    /// Единица времени у контракта одна; заведомо дальше T1.
    uint64 private constant VALID_UNTIL = 2_000_000_000;

    /// @dev ПОЛОВИНЫ - ЭТО СКАЛЯРЫ, а обязательство теперь берётся ОТ ТОЧКИ `half·G` (#123), а не от числа.
    /// Значения малы и заведомо меньше порядков обеих групп; именно они предъявляются в `claim`/`refund`.
    bytes32 private constant HALF_LOCKER = bytes32(uint256(0x0123456789abcdef));
    bytes32 private constant HALF_CLAIMER = bytes32(uint256(0xfedcba9876543210));
    /// @dev Обязательства этих половин - `keccak256(x||y)` от их secp256k1-точек `half·G`. Посчитаны ВНЕ
    /// Solidity (в ноде те же точки даёт `publicHalves`): умножить точку на скаляр в языке теста нечем, а
    /// контракт умеет это только через `ecrecover`. Сторож связки - сам тест: обязательство обязано
    /// открываться предъявлением половины и НЕ открываться ничем другим.
    bytes32 private constant COMMIT_LOCKER  = 0x51f8364c03d3f901c3e9416144057253ee4dcf5795cd0af380dc6b385e2c82e8;
    bytes32 private constant COMMIT_CLAIMER = 0xa96ba402ae8273e288246a9f6f18350bfffca8a7a803c4302a43f151961aca33;
    bytes32 private constant PT_LOCKER = keccak256("ed-point-locker");
    bytes32 private constant PT_CLAIMER = keccak256("ed-point-claimer");
    /// @dev Точка ПРОСМОТРА внёсшего: без неё забирающий не соберёт адрес Monero из полей ордера.
    bytes32 private constant PT_VIEW_LOCKER = keccak256("ed-view-point-locker");

    address private registry;
    ArrakisFeeVault private vault;

    /// @dev Обязательство-точка для ИЗВЕСТНЫХ тестовых половин. Отдельная функция, чтобы 40 прежних мест
    /// проверки не переписывать: их смысл («обязательство соответствует выведенной половине») сохранён, а
    /// формула теперь одна на весь проект - `keccak256` от secp256k1-точки.
    function commitOf(bytes32 half) private pure returns (bytes32) {
        if (half == HALF_LOCKER) return COMMIT_LOCKER;
        if (half == HALF_CLAIMER) return COMMIT_CLAIMER;
        revert("no committed point for this half");
    }

    function providerAddr() private view returns (address) { return vm.addr(PROVIDER_PK); }
    function delegAddr() private view returns (address) { return vm.addr(DELEG_PK); }
    function depositorAddr() private view returns (address) { return vm.addr(DEPOSITOR_PK); }

    function setUp() public {
        // РЕЕСТР-СТЕНД: соло-мейкер (провайдер = его же ключ) зарегистрирован. Эскроу спрашивает именно
        // этот реестр, потому что адрес реестра назван в УСЛОВИЯХ ордера, а не в настройке контракта.
        registry = address(new TestRegistry());
        TestRegistry(registry).setProviderOf(providerAddr(), providerAddr());
        vault = new ArrakisFeeVault();
    }

    // --- сборка подписанной котировки -----------------------------------------------------

    function mkQuote(
        address provider_, address quoteKey_, address locker_, address claimer_,
        uint256 amt, uint256 bps, address recipient_, uint64 validUntil_, uint256 nonce_
    ) private view returns (OrderQuote.Quote memory q) {
        q.provider = provider_;
        q.quoteKey = quoteKey_;
        q.registry = registry;
        // КАССА КОМИССИИ - ЧАСТЬ ПОДПИСАННЫХ УСЛОВИЙ ОРДЕРА (#103), а не настройка фабрики.
        q.cashier = address(vault);
        q.locker = locker_;
        q.claimer = claimer_;
        q.amount = amt;
        q.readyBy = READY_BY;
        q.t1 = T1;
        q.salt = keccak256(abi.encodePacked("salt", nonce_));
        q.commitHalfClaimer = commitOf(HALF_CLAIMER);
        q.edPointClaimer = PT_CLAIMER;
        q.chainId = block.chainid;
        q.feeBps = bps;
        q.fee = amt * bps / 10000;          // та же формула, что у контракта: amount * bps / 10000, вниз
        q.feeRecipient = recipient_;
        q.validUntil = validUntil_;
        q.nonce = nonce_;
    }

    /// @dev ПОКУПКА: провайдер забирает ETH (он `claimer`), пользователь вносит (он `locker`).
    function buyQuote(uint256 amt, uint256 bps, address recipient_) private view returns (OrderQuote.Quote memory) {
        return mkQuote(providerAddr(), providerAddr(), LOCKER, providerAddr(), amt, bps, recipient_, VALID_UNTIL, 1);
    }

    /// @dev ПРОДАЖА: провайдер вносит ETH (он `locker`), пользователь забирает (он `claimer`).
    function sellQuote(uint256 amt, uint256 bps, address recipient_) private view returns (OrderQuote.Quote memory) {
        return mkQuote(providerAddr(), providerAddr(), providerAddr(), USER, amt, bps, recipient_, VALID_UNTIL, 2);
    }

    function signWith(OrderQuote.Quote memory q, uint256 pk) private returns (bytes32 r, bytes32 s, uint8 v) {
        (v, r, s) = vm.sign(pk, OrderQuote.digest(q, address(this), block.chainid));
    }

    function sign(OrderQuote.Quote memory q) private returns (bytes32 r, bytes32 s, uint8 v) {
        return signWith(q, PROVIDER_PK);
    }

    /// @dev Подпись ПОД ДОМЕН КОНКРЕТНОГО КОНТРАКТА: на фабрике эскроу берёт verifyingContract = msg.sender,
    /// то есть адрес САМОЙ ФАБРИКИ, а не адрес теста. Поэтому ордера, создаваемые фабрикой, подписываются
    /// её адресом.
    function signFor(OrderQuote.Quote memory q, address verifyingContract) private returns (bytes32 r, bytes32 s, uint8 v) {
        (v, r, s) = vm.sign(PROVIDER_PK, OrderQuote.digest(q, verifyingContract, block.chainid));
    }

    function createWith(OrderQuote.Quote memory q, bytes32 cHL, uint256 value) private returns (ArrakisEscrow) {
        (bytes32 r, bytes32 s, uint8 v) = sign(q);
        return new ArrakisEscrow{value: value}(
            q, r, s, v, cHL, PT_LOCKER, PT_VIEW_LOCKER
        );
    }

    /// @dev То же, но с перехватом отказа: `try` требует, чтобы вызов `new` стоял НЕПОСРЕДСТВЕННО в нём,
    /// поэтому обёртка нужна отдельной функцией, а не `try createWith(...)`.
    function tryCreate(OrderQuote.Quote memory q, bytes32 cHL, uint256 value) private returns (bool succeeded) {
        (bytes32 r, bytes32 s, uint8 v) = sign(q);
        try new ArrakisEscrow{value: value}(q, r, s, v, cHL, PT_LOCKER, PT_VIEW_LOCKER) {
            succeeded = true;
        } catch { succeeded = false; }
    }

    /// @dev Зафондированная ПОКУПКА под заданную ставку: платит тест, вносивший - LOCKER, сумма по ставке.
    function fundedBuy(uint16 bps, address recipient_) private returns (ArrakisEscrow) {
        OrderQuote.Quote memory q = buyQuote(AMOUNT, bps, recipient_);
        uint256 need = AMOUNT + AMOUNT * bps / 10000;
        vm.deal(address(this), need);
        return createWith(q, commitOf(HALF_LOCKER), need);
    }

    /// @dev Зафондированная ПРОДАЖА: провайдер вносит РОВНО сумму ордера (комиссия удержится из выплаты).
    function fundedSell(uint16 bps, address recipient_) private returns (ArrakisEscrow) {
        OrderQuote.Quote memory q = sellQuote(AMOUNT, bps, recipient_);
        vm.deal(address(this), AMOUNT);
        return createWith(q, commitOf(HALF_LOCKER), AMOUNT);
    }

    function fundedOrder() private returns (ArrakisEscrow) { return fundedBuy(0, FEE_TO); }

    // =====================================================================================
    // 1) ВЕКТОР ПОДПИСИ, ПОСЧИТАННЫЙ ДРУГОЙ БИБЛИОТЕКОЙ (viem)
    // =====================================================================================

    /// @dev ТОТ ЖЕ ФИКСИРОВАННЫЙ ВЕКТОР, ЧТО В tools/check-quote-eip712.mjs. Пересчитан ПРИ ПЕРЕХОДЕ
    /// СРОКА ГОДНОСТИ НА СЕКУНДЫ (validUntil был 1758000000000 мс, стал 1758000000 с): сам формат поля не
    /// менялся, а значение дайджеста зависит от значения - поэтому вектор обновлён, а не «должен был остаться
    /// прежним». Здесь им проверяется КОНТРАКТНАЯ формула: дайджест обязан совпасть, а подпись - восстановиться
    /// в адрес кошелька. Адрес фабрики и chainId переданы явно, потому
    /// что в боевом пути их берёт конструктор (msg.sender и block.chainid), а вектор посчитан для других.
    function testFixedVectorMatchesTheContractDigest() public {
        OrderQuote.Quote memory q = OrderQuote.Quote({
            provider: 0x70997970C51812dc3A010C7d01b50e0d17dc79C8,
            quoteKey: 0x70997970C51812dc3A010C7d01b50e0d17dc79C8,
            registry: 0xaAaAaAaaAaAaAaaAaAAAAAAAAaaaAaAaAaaAaaAa,
            cashier: 0x7777777777777777777777777777777777777777,
            locker: 0x2222222222222222222222222222222222222222,
            claimer: 0x70997970C51812dc3A010C7d01b50e0d17dc79C8,
            amount: 1000000000000000,
            readyBy: 1758000000,
            t1: 1758003600,
            salt: 0xeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee,
            commitHalfClaimer: 0xbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb,
            edPointClaimer: 0xdddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd,
            chainId: 421614,
            feeBps: 30,
            fee: 3000000000000,
            feeRecipient: 0xCcCCccccCCCCcCCCCCCcCcCccCcCCCcCcccccccC,
            validUntil: 1758000000,
            nonce: 123456789
        });
        address vectorFactory = 0x1111111111111111111111111111111111111111;
        bytes32 want = 0x2ce26b04e50e0567f7f1d82a203ae9ad5375e09b7e6b2178f0bc90cbea58a5de;
        bytes32 got = OrderQuote.digest(q, vectorFactory, 421614);
        require(got == want, "the contract digest must match the viem-computed vector");

        // Подпись ДРУГОЙ библиотеки (viem) обязана восстановиться в адрес кошелька.
        bytes32 r = 0x05abcfc9c4a546839c31dbb5c76f36cb2ecf088aae37fa77ae5ae43b816f401e;
        bytes32 s = 0x431e4311786953c50de8a3d53a2495aba96c7fdb026ae708ddf24a2fa74cfb56;
        uint8 v = 27;
        require(
            OrderQuote.recover(q, vectorFactory, 421614, r, s, v) == 0x70997970C51812dc3A010C7d01b50e0d17dc79C8,
            "the vector signature must recover to the wallet address"
        );
    }

    // =====================================================================================
    // 2) ПРОВЕРКА КОТИРОВКИ ПРИ РОЖДЕНИИ ОРДЕРА
    // =====================================================================================

    function testValidQuoteIsAccepted() public {
        ArrakisEscrow escrow = fundedOrder();
        require(escrow.provider() == providerAddr(), "the provider must be stored");
        require(escrow.quoteKey() == providerAddr(), "the signing key must be stored");
        require(escrow.registry() == registry, "the registry must be stored as an order term");
        require(escrow.feeOnTop(), "the provider claims, so the fee is paid on top (a buy)");
        (bool funded, , , uint256 balance) = escrow.status();
        require(funded && balance == AMOUNT, "the exact amount must fund the order");
    }

    /// @dev Снятие проверки подписи/ключа краснит именно это: котировка подписана НЕ названным ключом.
    function testSignatureByAnotherKeyIsRejected() public {
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        (bytes32 r, bytes32 s, uint8 v) = signWith(q, DELEG_PK);   // подписал не quoteKey
        vm.deal(address(this), AMOUNT);
        bool fails;
        try new ArrakisEscrow{value: AMOUNT}(q, r, s, v, commitOf(HALF_LOCKER), PT_LOCKER, PT_VIEW_LOCKER) {
            fails = false;
        } catch { fails = true; }
        require(fails, "a quote signed by another key must be rejected");
    }

    /// @dev ПОДМЕНА ПОЛЯ ПОСЛЕ ПОДПИСИ обязана ломать восстановление: поле внутри подписи, а не рядом.
    function testTamperedQuoteIsRejected() public {
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        (bytes32 r, bytes32 s, uint8 v) = sign(q);
        q.amount = AMOUNT + 1;                     // поле изменилось после подписи
        vm.deal(address(this), AMOUNT + 1);
        bool fails;
        try new ArrakisEscrow{value: AMOUNT + 1}(q, r, s, v, commitOf(HALF_LOCKER), PT_LOCKER, PT_VIEW_LOCKER) {
            fails = false;
        } catch { fails = true; }
        require(fails, "a tampered quote must not verify");
    }

    /// @dev ВЫСОКОЕ s (EIP-2) отвергается: иначе одна подпись ходила бы в двух формах, а от её байт
    /// зависит адрес ордера.
    function testHighSSignatureIsRejected() public {
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        (bytes32 r, bytes32 s, uint8 v) = sign(q);
        uint256 n = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;
        bytes32 sHigh = bytes32(n - uint256(s));
        uint8 vFlip = v == 27 ? 28 : 27;
        vm.deal(address(this), AMOUNT);
        bool fails;
        try new ArrakisEscrow{value: AMOUNT}(q, r, sHigh, vFlip, commitOf(HALF_LOCKER), PT_LOCKER, PT_VIEW_LOCKER) {
            fails = false;
        } catch { fails = true; }
        require(fails, "a high-s signature must be rejected");
    }

    /// @dev РЕЕСТР - ИЗ УСЛОВИЙ ОРДЕРА: он решает, чей это ключ. Снятие проверки по реестру (принять любой
    /// ключ) краснит этот тест: незнакомый ключ прошёл бы.
    function testUnknownQuoteKeyIsRejected() public {
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        q.quoteKey = delegAddr();                  // ключ не зарегистрирован
        (bytes32 r, bytes32 s, uint8 v) = signWith(q, DELEG_PK);
        vm.deal(address(this), AMOUNT);
        bool fails;
        try new ArrakisEscrow{value: AMOUNT}(q, r, s, v, commitOf(HALF_LOCKER), PT_LOCKER, PT_VIEW_LOCKER) {
            fails = false;
        } catch { fails = true; }
        require(fails, "a quote key unknown to the registry must be rejected");
    }

    /// @dev РЕЕСТР ОТВЕЧАЕТ ДРУГОГО ПРОВАЙДЕРА - тоже отказ: подпись не должна удостоверять сама себя.
    function testWrongProviderForTheKeyIsRejected() public {
        TestRegistry(registry).setProviderOf(providerAddr(), STRANGER);   // ключ принадлежит ЧУЖОМУ
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        vm.deal(address(this), AMOUNT);
        bool fails;
        fails = !tryCreate(q, commitOf(HALF_LOCKER), AMOUNT);
        require(fails, "a key that maps to another provider must be rejected");
    }

    /// @dev ПРОВАЙДЕР НЕ НАЗВАН НИ ВНЕСШИМ, НИ ЗАБИРАЮЩИМ: неизвестно, с чьей стороны брать комиссию.
    function testProviderOutsideTheOrderIsRejected() public {
        OrderQuote.Quote memory q = mkQuote(providerAddr(), providerAddr(), LOCKER, USER, AMOUNT, 0, FEE_TO, VALID_UNTIL, 3);
        vm.deal(address(this), AMOUNT);
        bool fails;
        fails = !tryCreate(q, commitOf(HALF_LOCKER), AMOUNT);
        require(fails, "an order whose provider is neither side must be rejected");
    }

    /// @dev ИСТЁКШИЙ СРОК ГОДНОСТИ отвергается, даже если подпись верна.
    function testExpiredQuoteIsRejected() public {
        // ВРЕМЯ ФИКСИРУЕМ: у Foundry по умолчанию block.timestamp = 1, и «на секунду раньше» совпало бы с
        // нулём - то есть выродилось бы в другую ветку (validUntil == 0). Явная точка отсчёта держит обе
        // половины проверки значимыми.
        vm.warp(1_000_000_000);
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        q.validUntil = uint64(block.timestamp) - 1;   // на секунду раньше: шкала одна - секунды
        vm.deal(address(this), AMOUNT);
        bool fails;
        fails = !tryCreate(q, commitOf(HALF_LOCKER), AMOUNT);
        require(fails, "an expired quote must be rejected");

        // Контроль с обеих сторон: срок ровно на границе - принимается.
        OrderQuote.Quote memory ok = buyQuote(AMOUNT, 0, FEE_TO);
        ok.validUntil = uint64(block.timestamp);
        vm.deal(address(this), AMOUNT);
        ArrakisEscrow escrow = createWith(ok, commitOf(HALF_LOCKER), AMOUNT);
        require(escrow.validUntil() == uint64(block.timestamp), "on the boundary the quote must be accepted");
    }

    /// @dev КОТИРОВКА ДЛЯ ДРУГОЙ СЕТИ отвергается: chainId связан и в домене, и в теле.
    function testQuoteForAnotherChainIsRejected() public {
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        q.chainId = block.chainid + 1;
        (bytes32 r, bytes32 s, uint8 v) = sign(q);
        vm.deal(address(this), AMOUNT);
        bool fails;
        try new ArrakisEscrow{value: AMOUNT}(q, r, s, v, commitOf(HALF_LOCKER), PT_LOCKER, PT_VIEW_LOCKER) {
            fails = false;
        } catch { fails = true; }
        require(fails, "a quote signed for another chain must be rejected");
    }

    /// @dev РЕЕСТРА ПО АДРЕСУ НЕТ (нет кода): ответа `providerOf` нет, ордер создавать не на чем.
    function testRegistryWithoutCodeIsRejected() public {
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        q.registry = STRANGER;                     // адрес без кода
        (bytes32 r, bytes32 s, uint8 v) = sign(q);
        vm.deal(address(this), AMOUNT);
        bool fails;
        try new ArrakisEscrow{value: AMOUNT}(q, r, s, v, commitOf(HALF_LOCKER), PT_LOCKER, PT_VIEW_LOCKER) {
            fails = false;
        } catch { fails = true; }
        require(fails, "a registry address with no code must be rejected");
    }

    /// @dev ДЕЛЕГИРОВАННЫЙ КЛЮЧ РАБОТАЕТ ПО-НАСТОЯЩЕМУ: провайдер регистрируется в НАСТОЯЩЕМ реестре,
    /// добавляет ключ подписью кошелька, и котировка, подписанная ЭТИМ ключом, принимается.
    function testDelegatedKeyEndToEndWithTheRealRegistry() public {
        ArrakisMakerRegistry real = new ArrakisMakerRegistry();
        vm.prank(providerAddr());
        real.set("http://maker.example", bytes32(0), 6, address(0xFAB1));
        // Подпись кошелька на делегирование конкретного ключа (EIP-712 самого реестра).
        bytes32 proofDigest = real.quoteKeyDigest(providerAddr(), delegAddr(), real.nonce(providerAddr()));
        (uint8 pv, bytes32 pr, bytes32 ps) = vm.sign(PROVIDER_PK, proofDigest);
        vm.prank(providerAddr());
        real.addQuoteKey(delegAddr(), abi.encodePacked(pr, ps, pv));

        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        q.registry = address(real);
        q.provider = providerAddr();
        q.quoteKey = delegAddr();                  // котировку подписывает ДЕЛЕГИРОВАННЫЙ ключ
        (bytes32 r, bytes32 s, uint8 v) = signWith(q, DELEG_PK);
        vm.deal(address(this), AMOUNT);
        ArrakisEscrow escrow = new ArrakisEscrow{value: AMOUNT}(
            q, r, s, v, commitOf(HALF_LOCKER), PT_LOCKER, PT_VIEW_LOCKER
        );
        require(escrow.quoteKey() == delegAddr() && escrow.provider() == providerAddr(),
            "a delegated key must be accepted for the wallet that registered it");
    }

    // =====================================================================================
    // 3) УСЛОВИЯ ОРДЕРА
    // =====================================================================================

    function expectRevertOnCreate(bytes32 commitB, bytes32 ptB, bytes32 viewPt, uint256 amt, uint64 readyBy, uint64 t1) private {
        OrderQuote.Quote memory q = buyQuote(amt, 0, FEE_TO);
        q.commitHalfClaimer = commitB;
        q.edPointClaimer = ptB;
        q.readyBy = readyBy;
        q.t1 = t1;
        vm.deal(address(this), amt + 1);
        bool fails;
        fails = !tryCreate(q, bytes32(0), amt);
        require(fails, "broken terms must be rejected");
    }

    function testBadTermsRejected() public {
        bytes32 cB = commitOf(HALF_CLAIMER);
        expectRevertOnCreate(cB, PT_CLAIMER, PT_VIEW_LOCKER, 0, READY_BY, T1);        // нулевая сумма
        expectRevertOnCreate(bytes32(0), PT_CLAIMER, PT_VIEW_LOCKER, AMOUNT, READY_BY, T1);  // нет обязательства B
        expectRevertOnCreate(cB, bytes32(0), PT_VIEW_LOCKER, AMOUNT, READY_BY, T1);   // нет точки B
        expectRevertOnCreate(cB, PT_CLAIMER, bytes32(0), AMOUNT, READY_BY, T1);       // нет точки просмотра
        expectRevertOnCreate(cB, PT_CLAIMER, PT_VIEW_LOCKER, AMOUNT, 0, T1);          // нет срока готовности
        expectRevertOnCreate(cB, PT_CLAIMER, PT_VIEW_LOCKER, AMOUNT, T1, T1);         // сроки совпали
        expectRevertOnCreate(cB, PT_CLAIMER, PT_VIEW_LOCKER, AMOUNT, T1, READY_BY);   // сроки перевёрнуты

        // Контроль: корректные условия обязаны приниматься, иначе проверки выше ничего не значат.
        ArrakisEscrow ok = fundedOrder();
        require(address(ok) != address(0), "valid terms must be accepted");
    }

    function testLockerAndClaimerMustDiffer() public {
        OrderQuote.Quote memory q = mkQuote(providerAddr(), providerAddr(), LOCKER, LOCKER, AMOUNT, 0, FEE_TO, VALID_UNTIL, 4);
        vm.deal(address(this), AMOUNT);
        bool fails;
        fails = !tryCreate(q, commitOf(HALF_LOCKER), AMOUNT);
        require(fails, "claimer == locker must be rejected");
    }

    /// @dev ВНЕСЕНИЕ ЗАМЕРЯЕТСЯ ТАМ, ГДЕ ОНО ТЕПЕРЬ ЕСТЬ, - В РОЖДЕНИИ ОРДЕРА. Величина зависит от
    /// направления: покупка требует `amount + fee` (комиссию платит пользователь-вносивший сверху).
    function testCreationRequiresExactAmount() public {
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        vm.deal(address(this), AMOUNT * 2);
        bool fails;
        fails = !tryCreate(q, commitOf(HALF_LOCKER), AMOUNT - 1);
        require(fails, "a wrong amount must be rejected at creation");

        fails = !tryCreate(q, commitOf(HALF_LOCKER), 0);
        require(fails, "an unfunded order must not be creatable at all");

        ArrakisEscrow escrow = createWith(q, commitOf(HALF_LOCKER), AMOUNT);
        (bool funded, , , uint256 balance) = escrow.status();
        require(funded && balance == AMOUNT, "the exact amount must be accepted once, at creation");
    }

    // --- окна и половины (issue #88 - НЕ ТРОГАЕМ) -----------------------------------------

    function testMarkReadyOnlyLockerAndOnlyBeforeReadyBy() public {
        ArrakisEscrow escrow = fundedOrder();
        bool fails;
        vm.prank(STRANGER);
        try escrow.markReady() { fails = false; } catch { fails = true; }
        require(fails, "only the locker marks ready");

        vm.warp(READY_BY);
        vm.prank(LOCKER);
        try escrow.markReady() { fails = false; } catch { fails = true; }
        require(fails, "ready window must be closed at readyBy");

        vm.warp(READY_BY - 1);
        vm.prank(LOCKER);
        escrow.markReady();
        require(escrow.ready(), "ready must be set");
    }

    function testClaimWithoutReadyAfterReadyBy() public {
        ArrakisEscrow escrow = fundedOrder();
        vm.warp(MID);
        require(!escrow.ready(), "the stand must carry no mark");
        uint256 before = providerAddr().balance;
        escrow.claim(HALF_CLAIMER);
        require(providerAddr().balance == before + AMOUNT, "after readyBy the claimer takes the ETH without a mark");
        require(escrow.claimed(), "status must show claimed");
        require(escrow.revealedHalf() == HALF_CLAIMER, "the claimer half must be published");
        require(escrow.revealedByClaimer(), "revealed by claimer, not by refund");
        require(address(escrow).balance == 0, "escrow must be empty after the claim");
    }

    function testClaimWithoutReadyBeforeReadyByReverts() public {
        ArrakisEscrow escrow = fundedOrder();
        vm.warp(READY_BY - 1);
        bool fails;
        try escrow.claim(HALF_CLAIMER) { fails = false; } catch { fails = true; }
        require(fails, "before readyBy the claim still requires the mark");
        require(address(escrow).balance == AMOUNT, "funds must stay in escrow before readyBy");
        require(!escrow.claimed(), "the failed claim must not change the state");
    }

    function testClaimPaysClaimerAndRevealsHalf() public {
        ArrakisEscrow escrow = fundedOrder();
        vm.prank(LOCKER);
        escrow.markReady();
        vm.warp(MID);
        uint256 before = providerAddr().balance;
        escrow.claim(HALF_CLAIMER);
        require(providerAddr().balance == before + AMOUNT, "claim must pay the claimer");
        require(address(escrow).balance == 0, "escrow must be empty after claim");
        require(escrow.revealedHalf() == HALF_CLAIMER, "the claimer half must be revealed");
        require(escrow.revealedByClaimer(), "revealed by claimer");
    }

    function testClaimRejectsWrongHalf() public {
        ArrakisEscrow escrow = fundedOrder();
        vm.prank(LOCKER);
        escrow.markReady();
        vm.warp(MID);
        bool fails;
        try escrow.claim(HALF_LOCKER) { fails = false; } catch { fails = true; }
        require(fails, "half of the other side must be rejected");
        try escrow.claim(bytes32(0)) { fails = false; } catch { fails = true; }
        require(fails, "zero half must be rejected");
    }

    function testClaimAfterT1Reverts() public {
        ArrakisEscrow escrow = fundedOrder();
        vm.prank(LOCKER);
        escrow.markReady();
        vm.warp(T1);
        bool fails;
        try escrow.claim(HALF_CLAIMER) { fails = false; } catch { fails = true; }
        require(fails, "claim after t1 must be rejected");
        require(address(escrow).balance == AMOUNT, "funds must stay in escrow");
    }

    function testClaimBoundaryIsExactlyT1() public {
        ArrakisEscrow lastMoment = fundedOrder();
        ArrakisEscrow atT1 = fundedOrder();
        vm.prank(LOCKER);
        lastMoment.markReady();
        vm.prank(LOCKER);
        atT1.markReady();

        vm.warp(T1 - 1);
        lastMoment.claim(HALF_CLAIMER);
        require(lastMoment.claimed(), "claim one second before t1 must succeed");

        vm.warp(T1);
        bool fails;
        try atT1.claim(HALF_CLAIMER) { fails = false; } catch { fails = true; }
        require(fails, "claim exactly at t1 must be rejected");
        require(address(atT1).balance == AMOUNT, "funds must stay in escrow at t1");
    }

    function testRefundWindowsDoNotOverlapClaim() public {
        bool fails;
        // 1) ДО readyBy, ОТМЕТКИ НЕТ: возврат ОТКРЫТ.
        ArrakisEscrow unmarked = fundedOrder();
        vm.warp(READY_BY - 1);
        require(!unmarked.ready(), "the stand must carry no mark");
        vm.prank(STRANGER);
        unmarked.refund(HALF_LOCKER);
        require(unmarked.refunded(), "before readyBy, without a mark, the refund is open");
        require(unmarked.revealedHalf() == HALF_LOCKER, "the refund must publish the depositor half");
        require(!unmarked.revealedByClaimer(), "revealed by refund, not by claim");
        require(LOCKER.balance == AMOUNT, "the depositor must get the ETH back");
        try unmarked.claim(HALF_CLAIMER) { fails = false; } catch { fails = true; }
        require(fails, "a refunded order cannot be claimed");

        // 2) ДО readyBy, ОТМЕТКА ЕСТЬ: возврата нет НИ У КОГО.
        ArrakisEscrow marked = fundedOrder();
        vm.prank(LOCKER);
        marked.markReady();
        vm.warp(READY_BY - 1);
        vm.prank(LOCKER);
        try marked.refund(HALF_LOCKER) { fails = false; } catch { fails = true; }
        require(fails, "with the mark set, even the locker cannot refund before readyBy");
        vm.prank(STRANGER);
        try marked.refund(HALF_LOCKER) { fails = false; } catch { fails = true; }
        require(fails, "with the mark set, a stranger cannot refund before readyBy");
        require(address(marked).balance == AMOUNT, "funds must stay while the claim window runs");

        // 3) [readyBy, t1), ОТМЕТКИ НЕТ: возврата нет - здесь забирает вторая сторона.
        ArrakisEscrow sla = fundedOrder();
        vm.warp(READY_BY + 1);
        require(!sla.ready(), "the stand must carry no mark");
        vm.prank(STRANGER);
        try sla.refund(HALF_LOCKER) { fails = false; } catch { fails = true; }
        require(fails, "in [readyBy, t1) there is no refund window even without a mark");
        require(address(sla).balance == AMOUNT, "funds must stay for the claimer");
        uint256 before = providerAddr().balance;
        sla.claim(HALF_CLAIMER);
        require(providerAddr().balance == before + AMOUNT, "in [readyBy, t1) the claimer takes the ETH");
    }

    function testWindowsNeverOverlap() public {
        bool fails = false;
        // без отметки, ДО readyBy: claim НЕЛЬЗЯ, refund МОЖНО
        ArrakisEscrow a = fundedOrder();
        vm.warp(READY_BY - 1);
        try a.claim(HALF_CLAIMER) { fails = false; } catch { fails = true; }
        require(fails, "no mark, before readyBy: claim must be closed");
        vm.prank(STRANGER);
        a.refund(HALF_LOCKER);
        require(a.refunded(), "no mark, before readyBy: refund must be open");

        ArrakisEscrow b = fundedOrder();
        vm.prank(LOCKER);
        b.markReady();
        ArrakisEscrow e = fundedOrder();
        vm.prank(LOCKER);
        e.markReady();

        // с отметкой, ДО readyBy: claim МОЖНО, refund НЕЛЬЗЯ
        vm.warp(READY_BY - 1);
        vm.prank(STRANGER);
        try b.refund(HALF_LOCKER) { fails = false; } catch { fails = true; }
        require(fails, "marked, before readyBy: refund must be closed");
        b.claim(HALF_CLAIMER);
        require(b.claimed(), "marked, before readyBy: claim must be open");

        // без отметки, В [readyBy, t1): claim МОЖНО, refund НЕЛЬЗЯ
        ArrakisEscrow c = fundedOrder();
        vm.warp(MID);
        vm.prank(STRANGER);
        try c.refund(HALF_LOCKER) { fails = false; } catch { fails = true; }
        require(fails, "[readyBy, t1) without a mark: refund must be closed");
        c.claim(HALF_CLAIMER);
        require(c.claimed(), "[readyBy, t1) without a mark: claim must be open");

        // без отметки, ПОСЛЕ t1: claim НЕЛЬЗЯ, refund МОЖНО
        ArrakisEscrow d = fundedOrder();
        vm.warp(T1);
        try d.claim(HALF_CLAIMER) { fails = false; } catch { fails = true; }
        require(fails, "after t1: claim must be closed");
        vm.prank(STRANGER);
        d.refund(HALF_LOCKER);
        require(d.refunded(), "after t1: refund must be open");

        // с отметкой, ПОСЛЕ t1: claim НЕЛЬЗЯ, refund МОЖНО
        vm.warp(T1);
        try e.claim(HALF_CLAIMER) { fails = false; } catch { fails = true; }
        require(fails, "after t1 with a mark: claim must be closed");
        vm.prank(STRANGER);
        e.refund(HALF_LOCKER);
        require(e.refunded(), "after t1 with a mark: refund must be open");
    }

    function testAnybodyCanRefundAfterT1AndLockerGetsPaid() public {
        ArrakisEscrow escrow = fundedOrder();
        uint256 lockerBefore = LOCKER.balance;
        uint256 callerBefore = STRANGER.balance;
        vm.warp(T1);
        vm.prank(STRANGER);
        escrow.refund(HALF_LOCKER);
        require(LOCKER.balance == lockerBefore + AMOUNT, "refund must go to the locker");
        require(STRANGER.balance == callerBefore, "caller must not receive anything");
        require(escrow.revealedHalf() == HALF_LOCKER && !escrow.revealedByClaimer(), "the locker half must be revealed");
    }

    function testRefundRejectsWrongHalf() public {
        ArrakisEscrow escrow = fundedOrder();
        vm.warp(T1);
        bool fails;
        try escrow.refund(HALF_CLAIMER) { fails = false; } catch { fails = true; }
        require(fails, "half of the other side must be rejected");
    }

    function testClosedOrderStaysClosed() public {
        ArrakisEscrow claimedOne = fundedOrder();
        vm.prank(LOCKER);
        claimedOne.markReady();
        vm.warp(MID);
        claimedOne.claim(HALF_CLAIMER);
        vm.warp(T1);
        bool fails;
        try claimedOne.refund(HALF_LOCKER) { fails = false; } catch { fails = true; }
        require(fails, "refund after claim must be rejected");

        ArrakisEscrow refundedOne = fundedOrder();
        vm.warp(T1);
        refundedOne.refund(HALF_LOCKER);
        vm.warp(MID);
        vm.prank(LOCKER);
        try refundedOne.markReady() { fails = false; } catch { fails = true; }
        require(fails, "a closed order cannot be re-armed");
    }

    /// @dev ПОВТОРНЫЙ ВХОД не берёт дважды. Владельцем котировки назван АТАКУЮЩИЙ контракт (он `claimer`),
    /// а подписывает котировку делегированный ключ - так проверяется и защита от повторного входа, и
    /// то, что провайдером может быть контракт с отдельным ключом.
    function testReentrantClaimerCannotTakeTwice() public {
        ReentrantClaimer attacker = new ReentrantClaimer();
        TestRegistry(registry).setProviderOf(providerAddr(), address(attacker));
        OrderQuote.Quote memory q = mkQuote(address(attacker), providerAddr(), LOCKER, address(attacker), AMOUNT, 0, FEE_TO, VALID_UNTIL, 5);
        vm.deal(address(this), AMOUNT);
        ArrakisEscrow escrow = createWith(q, commitOf(HALF_LOCKER), AMOUNT);
        attacker.setEscrow(escrow);
        attacker.setHalf(HALF_CLAIMER);

        vm.prank(LOCKER);
        escrow.markReady();
        vm.warp(MID);
        escrow.claim(HALF_CLAIMER);
        require(attacker.claimAgainReverted(), "re-entrant claim must be rejected");
        require(address(escrow).balance == 0, "escrow must be empty");
    }

    /// @dev ОТКАЗ ЗАБИРАЮЩЕГО ЭТО ПО-ПРЕЖНЕМУ ОСТАНАВЛИВАЕТ РАСЧЁТ (граница I9): платёж забирающему -
    /// прямой, и кошелёк, не принимающий ETH, роняет `claim` целиком. Это отказ СТОРОНЫ СДЕЛКИ, а не
    /// комиссии: комиссия идёт в кассу и этой ветки не создаёт.
    function testRefusingTakerStopsClaim() public {
        RefusingTaker refusing = new RefusingTaker();
        TestRegistry(registry).setProviderOf(providerAddr(), address(refusing));
        OrderQuote.Quote memory q = mkQuote(address(refusing), providerAddr(), LOCKER, address(refusing), AMOUNT, 0, FEE_TO, VALID_UNTIL, 6);
        vm.deal(address(this), AMOUNT);
        ArrakisEscrow escrow = createWith(q, commitOf(HALF_LOCKER), AMOUNT);
        vm.prank(LOCKER);
        escrow.markReady();
        vm.warp(MID);
        bool fails;
        try escrow.claim(HALF_CLAIMER) { fails = false; } catch { fails = true; }
        require(fails, "a taker refusing ETH must stop the claim");
        (bool funded, bool claimed, bool refunded, uint256 balance) = escrow.status();
        require(funded && !claimed && !refunded && balance == AMOUNT, "the whole claim must be rolled back");
    }

    /// @dev ОБЩИЙ СЛУЧАЙ ГРАНИЦЫ I9: ETH отказывается принимать ВНЁСШИЙ - роняется `refund`.
    function testRefusingLockerBricksRefundAndHidesTheHalf() public {
        RefusingTaker refusingLocker = new RefusingTaker();
        // Провайдером названа САМА отказывающая сторона, а подписывает котировку делегированный ключ:
        // так реестр и проверяется - он связывает ключ подписи с адресом провайдера.
        TestRegistry(registry).setProviderOf(providerAddr(), address(refusingLocker));
        OrderQuote.Quote memory q = mkQuote(address(refusingLocker), providerAddr(), address(refusingLocker), USER, AMOUNT, 0, FEE_TO, VALID_UNTIL, 7);
        (bytes32 r, bytes32 s, uint8 v) = sign(q);
        vm.deal(address(this), AMOUNT);
        ArrakisEscrow escrow = new ArrakisEscrow{value: AMOUNT}(
            q, r, s, v, commitOf(HALF_LOCKER), PT_LOCKER, PT_VIEW_LOCKER
        );
        require(escrow.locker() == address(refusingLocker), "the refusing contract must be the locker");
        vm.warp(T1);
        bool fails;
        vm.prank(STRANGER);
        try escrow.refund(HALF_LOCKER) { fails = false; } catch { fails = true; }
        require(fails, "a locker refusing ETH must stop the refund");
        require(escrow.revealedHalf() == bytes32(0) && !escrow.revealedByClaimer(),
            "the locker half must NOT be published - the counterparty cannot assemble the key");
    }

    // =====================================================================================
    // 4) КОМИССИЯ: ИЗ УСЛОВИЙ ОРДЕРА, ПЛАТИТ ПОЛЬЗОВАТЕЛЬ, ИДЁТ В КАССУ
    // =====================================================================================

    /// @dev ПОКУПКА: комиссия платится СВЕРХУ взноса пользователя-вносившего. Забирающий получает ровно
    /// сумму ордера, комиссия ЗАЧИСЛЯЕТСЯ получателю в кассу, эскроу пуст.
    function testBuyFeeIsPaidOnTopAndCredited() public {
        uint256 fee = AMOUNT * FEE_BPS / 10000;
        ArrakisEscrow escrow = fundedBuy(FEE_BPS, FEE_TO);
        require(escrow.fee() == fee && escrow.feeBps() == FEE_BPS && escrow.feeRecipient() == FEE_TO,
            "the fee, rate and recipient must come from the order terms");
        require(escrow.feeOnTop(), "a buy pays the fee on top of the deposit");
        (bool funded, , , uint256 balance) = escrow.status();
        require(funded && balance == AMOUNT + fee, "the escrow must hold amount + fee");

        // ТОЧНО СУММА ОРДЕРА (без комиссии) НЕ ПРИНИМАЕТСЯ.
        OrderQuote.Quote memory q = buyQuote(AMOUNT, FEE_BPS, FEE_TO);
        vm.deal(address(this), AMOUNT * 2);
        bool rejected;
        rejected = !tryCreate(q, commitOf(HALF_LOCKER), AMOUNT);
        require(rejected, "the order amount alone must be rejected when a fee applies");

        vm.prank(LOCKER);
        escrow.markReady();
        vm.warp(MID);
        escrow.claim(HALF_CLAIMER);
        require(providerAddr().balance == AMOUNT, "the claimer must get exactly the order amount");
        require(vault.balanceOf(FEE_TO) == fee, "the fee must be credited to the recipient in the vault");
        require(FEE_TO.balance == 0, "nothing may be sent to the recipient directly");
        require(address(escrow).balance == 0, "the escrow must be empty after the claim");
    }

    /// @dev ПРОДАЖА: комиссия ВЫЧИТАЕТСЯ ИЗ ВЫПЛАТЫ пользователю-забирающему. Вносивший (провайдер) вносит
    /// ровно сумму ордера, забирающий получает сумму минус комиссию, разница - в кассе получателя.
    function testSellFeeIsDeductedFromPayoutAndCredited() public {
        uint256 fee = AMOUNT * FEE_BPS / 10000;
        ArrakisEscrow escrow = fundedSell(FEE_BPS, FEE_TO);
        require(!escrow.feeOnTop(), "a sell deducts the fee from the payout");
        (bool funded, , , uint256 balance) = escrow.status();
        require(funded && balance == AMOUNT, "the maker must deposit exactly the order amount");

        // СУММА, ОТЛИЧНАЯ ОТ КОТИРОВКИ, ОТВЕРГАЕТСЯ - в том числе amount + fee.
        OrderQuote.Quote memory q = sellQuote(AMOUNT, FEE_BPS, FEE_TO);
        vm.deal(address(this), AMOUNT * 2);
        bool rejected;
        rejected = !tryCreate(q, commitOf(HALF_LOCKER), AMOUNT + fee);
        require(rejected, "a sell must deposit exactly the quoted amount");

        vm.prank(providerAddr());
        escrow.markReady();
        vm.warp(MID);
        escrow.claim(HALF_CLAIMER);
        require(USER.balance == AMOUNT - fee, "the taker must receive amount - fee");
        require(vault.balanceOf(FEE_TO) == fee, "the fee must be credited to the recipient in the vault");
        require(FEE_TO.balance == 0, "nothing may be sent to the recipient directly");
        require(address(escrow).balance == 0, "the escrow must be empty after the claim");
    }

    /// @dev НУЛЕВАЯ СТАВКА - ЗАКОННАЯ, и получатель тогда не нужен.
    function testZeroFeeIsLegal() public {
        ArrakisEscrow buy = fundedBuy(0, address(0));
        // ОБА ОРДЕРА ГОТОВИМ ДО СДВИГА ВРЕМЕНИ: окно отметки закрывается на readyBy, а время в прогоне одно.
        ArrakisEscrow sell = fundedSell(0, address(0));
        require(buy.fee() == 0 && buy.feeBps() == 0, "a zero rate must mean a zero fee");
        vm.prank(LOCKER);
        buy.markReady();
        vm.prank(providerAddr());
        sell.markReady();
        vm.warp(MID);
        buy.claim(HALF_CLAIMER);
        require(providerAddr().balance == AMOUNT, "a zero fee must not change the payout");
        sell.claim(HALF_CLAIMER);
        require(USER.balance == AMOUNT, "a zero fee must not reduce the payout");
    }

    /// @dev ПОТОЛОК - ОДНА КОНСТАНТА ЭСКРОУ, 200 bps (2%). Ровно на потолке - принимается, выше - нет.
    function testFeeRateIsCappedAtTheSingleConstant() public {
        require(ArrakisEscrow(fundedOrder()).MAX_FEE_BPS() == 200, "the cap must be the agreed 2%");

        // ВНОСИМ ЗАВЕДОМО ВЕРНУЮ СУММУ (amount + fee по ставке 201): тогда единственная причина отказа -
        // потолок. Иначе отказ приходил бы от неверного взноса, и снятие потолка выглядело бы зелёным.
        OrderQuote.Quote memory over = buyQuote(AMOUNT, 201, FEE_TO);
        uint256 overNeed = AMOUNT + AMOUNT * 201 / 10000;
        vm.deal(address(this), overNeed * 2);
        bool fails;
        fails = !tryCreate(over, commitOf(HALF_LOCKER), overNeed);
        require(fails, "a rate above the cap must be rejected");

        ArrakisEscrow atCap = fundedBuy(200, FEE_TO);
        require(atCap.feeBps() == 200, "exactly at the cap must be accepted");
    }

    /// @dev ВЕЛИЧИНА КОМИССИИ В КОТИРОВКЕ СВЕРЯЕТСЯ С ФОРМУЛОЙ: подписанное `fee` не может расходиться
    /// со ставкой на ту же сумму.
    function testFeeAmountMustMatchTheRate() public {
        OrderQuote.Quote memory q = buyQuote(AMOUNT, FEE_BPS, FEE_TO);
        q.fee = q.fee + 1;
        vm.deal(address(this), AMOUNT * 2);
        bool fails;
        fails = !tryCreate(q, commitOf(HALF_LOCKER), AMOUNT);
        require(fails, "a fee that disagrees with the rate must be rejected");
    }

    /// @dev ПУСТОЙ ПОЛУЧАТЕЛЬ ПРИ НЕНУЛЕВОЙ СТАВКЕ - сломанный ордер.
    function testZeroRecipientWithNonZeroRateIsRejected() public {
        OrderQuote.Quote memory q = buyQuote(AMOUNT, FEE_BPS, address(0));
        vm.deal(address(this), AMOUNT * 2);
        bool fails;
        fails = !tryCreate(q, commitOf(HALF_LOCKER), AMOUNT);
        require(fails, "a non-zero fee with the zero recipient must be rejected");
    }

    /// @dev НЕУДАВШАЯСЯ СДЕЛКА НЕ СТОИТ НИЧЕГО: возврат отдаёт всё внесённое, касса не трогается.
    function testRefundIsFreeAndLeavesTheVaultUntouched() public {
        uint256 fee = AMOUNT * FEE_BPS / 10000;
        ArrakisEscrow escrow = fundedBuy(FEE_BPS, FEE_TO);
        vm.warp(T1);
        vm.prank(STRANGER);
        escrow.refund(HALF_LOCKER);
        require(LOCKER.balance == AMOUNT + fee, "the depositor must get the amount AND the fee back");
        require(vault.balanceOf(FEE_TO) == 0, "no fee may be taken from a swap that did not happen");
    }

    /// @dev КОМИССИЯ ЗАПЕЧАТАНА В СЛЕПКЕ УСЛОВИЙ ВМЕСТЕ С РЕЕСТРОМ: сверяется не «два ордера дали разные
    /// хеши» (это верно для ЛЮБЫХ двух эскроу - в формулу входит адрес), а хеш ЖИВОГО ордера с хешем,
    /// посчитанным здесь из его полей.
    function testRegistryRateAndRecipientAreSealedInTermsHash() public {
        uint256 fee = AMOUNT * FEE_BPS / 10000;
        ArrakisEscrow escrow = fundedBuy(FEE_BPS, FEE_TO);

        bytes32 want = keccak256(abi.encode(
            LOCKER, providerAddr(), commitOf(HALF_LOCKER), commitOf(HALF_CLAIMER),
            PT_LOCKER, PT_CLAIMER, PT_VIEW_LOCKER, AMOUNT, READY_BY, T1, address(escrow), block.chainid,
            registry, address(vault), uint16(FEE_BPS), fee, FEE_TO
        ));
        bytes32 otherRegistry = keccak256(abi.encode(
            LOCKER, providerAddr(), commitOf(HALF_LOCKER), commitOf(HALF_CLAIMER),
            PT_LOCKER, PT_CLAIMER, PT_VIEW_LOCKER, AMOUNT, READY_BY, T1, address(escrow), block.chainid,
            STRANGER, uint16(FEE_BPS), fee, FEE_TO
        ));
        bytes32 otherRate = keccak256(abi.encode(
            LOCKER, providerAddr(), commitOf(HALF_LOCKER), commitOf(HALF_CLAIMER),
            PT_LOCKER, PT_CLAIMER, PT_VIEW_LOCKER, AMOUNT, READY_BY, T1, address(escrow), block.chainid,
            registry, address(vault), uint16(FEE_BPS + 1), fee, FEE_TO
        ));
        bytes32 otherRecipient = keccak256(abi.encode(
            LOCKER, providerAddr(), commitOf(HALF_LOCKER), commitOf(HALF_CLAIMER),
            PT_LOCKER, PT_CLAIMER, PT_VIEW_LOCKER, AMOUNT, READY_BY, T1, address(escrow), block.chainid,
            registry, address(vault), uint16(FEE_BPS), fee, STRANGER
        ));

        require(escrow.termsHash() == want, "the snapshot must cover the registry, the rate, the fee and the recipient");
        require(escrow.termsHash() != otherRegistry, "another registry must hash differently");
        require(escrow.termsHash() != otherRate, "another rate must hash differently");
        require(escrow.termsHash() != otherRecipient, "another recipient must hash differently");
    }

    /// @dev ТОЧКА ПРОСМОТРА ВНЁСШЕГО ЗАПЕЧАТАНА В СЛЕПКЕ - проверка с зубами (та же логика, что раньше).
    function testViewPointLockerIsSealedInTermsHash() public {
        ArrakisEscrow escrow = fundedOrder();
        bytes32 otherView = keccak256("other-view-point");
        bytes32 own = keccak256(abi.encode(
            LOCKER, providerAddr(), commitOf(HALF_LOCKER), commitOf(HALF_CLAIMER),
            PT_LOCKER, PT_CLAIMER, PT_VIEW_LOCKER, AMOUNT, READY_BY, T1, address(escrow), block.chainid,
            registry, address(vault), uint16(0), uint256(0), FEE_TO
        ));
        bytes32 other = keccak256(abi.encode(
            LOCKER, providerAddr(), commitOf(HALF_LOCKER), commitOf(HALF_CLAIMER),
            PT_LOCKER, PT_CLAIMER, otherView, AMOUNT, READY_BY, T1, address(escrow), block.chainid,
            registry, address(vault), uint16(0), uint256(0), FEE_TO
        ));
        require(own != other, "the encoding must react to the view point");
        require(escrow.edViewPointLocker() == PT_VIEW_LOCKER, "the view point must be stored in the order");
        require(escrow.termsHash() == own, "the snapshot must cover the view point (V_a)");
        require(escrow.termsHash() != other, "an order differing only in the view point must hash differently");
    }

    /// @dev ПРЕЖНИЕ ИМЕНА СТАВКИ/ПОЛУЧАТЕЛЯ (их читает нода) отвечают тем же, что и основные.
    function testProviderFeeAliases() public {
        ArrakisEscrow escrow = fundedBuy(FEE_BPS, FEE_TO);
        require(escrow.providerFeeBps() == escrow.feeBps(), "the alias must repeat the rate");
        require(escrow.providerFeeRecipient() == escrow.feeRecipient(), "the alias must repeat the recipient");
    }

    // =====================================================================================
    // 5) КАССА: БЕЗ ВЛАДЕЛЬЦА, ПО ПОЛУЧАТЕЛЯМ, ВЫВОД - САМИМ ПОЛУЧАТЕЛЕМ
    // =====================================================================================

    /// @dev ПОЛУЧАТЕЛЬ, НЕ ПРИНИМАЮЩИЙ ETH, НЕ ЛОМАЕТ ЗАБОР (док 52 §13): комиссия ЗАЧИСЛЯЕТСЯ в кассу, а
    /// не отправляется. Ломающий прогон - заменить зачисление на немедленную отправку - краснит этот тест.
    function testRefusingRecipientDoesNotBreakTheClaim() public {
        RefusingTaker refusing = new RefusingTaker();
        uint256 fee = AMOUNT * FEE_BPS / 10000;
        ArrakisEscrow escrow = fundedBuy(FEE_BPS, payable(address(refusing)));
        vm.prank(LOCKER);
        escrow.markReady();
        vm.warp(MID);
        escrow.claim(HALF_CLAIMER);
        require(providerAddr().balance == AMOUNT, "the claimer must be paid in full");
        require(vault.balanceOf(address(refusing)) == fee, "the fee must be credited even though the wallet refuses");

        // И забрать её такой получатель не может - но это НЕ трогает ни один ордер.
        vm.prank(address(refusing));
        bool fails;
        try vault.withdraw() { fails = false; } catch { fails = true; }
        require(fails, "a refusing wallet cannot withdraw");
        require(vault.balanceOf(address(refusing)) == fee, "a failed withdrawal must leave the accrual intact");
    }

    /// @dev ВЫВОД - САМИМ ПОЛУЧАТЕЛЕМ: только он и только своё.
    function testRecipientWithdrawsItsOwnAccrualOnly() public {
        uint256 fee = AMOUNT * FEE_BPS / 10000;
        ArrakisEscrow escrow = fundedBuy(FEE_BPS, FEE_TO);
        vm.prank(LOCKER);
        escrow.markReady();
        vm.warp(MID);
        escrow.claim(HALF_CLAIMER);

        // Посторонний и другой получатель забрать чужое не могут.
        vm.prank(STRANGER);
        bool fails;
        try vault.withdraw() { fails = false; } catch { fails = true; }
        require(fails, "a stranger must not withdraw");
        require(vault.balanceOf(FEE_TO) == fee, "the accrual must stay with its recipient");

        vm.prank(FEE_TO);
        vault.withdraw();
        require(FEE_TO.balance == fee, "the recipient must receive exactly its accrual");
        require(vault.balanceOf(FEE_TO) == 0, "the accrual must be zeroed");
        require(address(vault).balance == 0, "the vault must be empty");
    }

    /// @dev ДВЕ СДЕЛКИ - ДВА НАЧИСЛЕНИЯ ОДНОМУ ПОЛУЧАТЕЛЮ: касса суммирует по получателю, а не по ордеру.
    function testVaultAccumulatesAcrossOrders() public {
        uint256 fee = AMOUNT * FEE_BPS / 10000;
        ArrakisEscrow first = fundedBuy(FEE_BPS, FEE_TO);
        ArrakisEscrow second = fundedBuy(FEE_BPS, FEE_TO);
        vm.prank(LOCKER);
        first.markReady();
        vm.prank(LOCKER);
        second.markReady();
        vm.warp(MID);
        first.claim(HALF_CLAIMER);
        second.claim(HALF_CLAIMER);
        require(vault.balanceOf(FEE_TO) == 2 * fee, "the vault must accumulate per recipient");
    }

    // =====================================================================================
    // 6) СПАСЕНИЕ ЛИШНЕГО (без изменений логики)
    // =====================================================================================

    function expectEthRescueRevert(bytes4 selector, address caller, ArrakisEscrow escrow) private {
        vm.prank(caller);
        vm.expectRevert(selector);
        escrow.rescueStrayEth();
    }

    function expectTokenRescueRevert(bytes4 selector, address caller, ArrakisEscrow escrow, address token) private {
        vm.prank(caller);
        vm.expectRevert(selector);
        escrow.rescueToken(token);
    }

    function testRescueRefusedWhileOrderIsOpen() public {
        ArrakisEscrow escrow = fundedOrder();
        vm.prank(LOCKER);
        escrow.markReady();
        uint256 lockerBefore = LOCKER.balance;
        vm.deal(address(escrow), AMOUNT + EXTRA);
        require(address(escrow).balance == AMOUNT + EXTRA, "the stand must hold stray ETH");
        expectEthRescueRevert(ArrakisEscrow.NotClosed.selector, STRANGER, escrow);
        require(address(escrow).balance == AMOUNT + EXTRA, "the stray ETH must stay in escrow");
        require(LOCKER.balance == lockerBefore, "the locker must not receive a single wei");

        vm.warp(MID);
        uint256 before = providerAddr().balance;
        escrow.claim(HALF_CLAIMER);
        require(providerAddr().balance == before + AMOUNT, "the claimer must receive exactly the order amount");
        require(address(escrow).balance == EXTRA, "the stray ETH must wait for the rescue path");

        uint256 lockerBeforeRescue = LOCKER.balance;
        vm.prank(STRANGER);
        escrow.rescueStrayEth();
        require(LOCKER.balance == lockerBeforeRescue + EXTRA, "the stray ETH must go to the locker");
        require(address(escrow).balance == 0, "escrow must be empty after the rescue");
    }

    function testRescueAfterRefundGoesToLocker() public {
        ArrakisEscrow escrow = fundedOrder();
        vm.warp(T1);
        vm.prank(STRANGER);
        escrow.refund(HALF_LOCKER);
        require(LOCKER.balance == AMOUNT, "refund must have paid the locker");
        vm.deal(address(escrow), EXTRA);
        uint256 lockerBefore = LOCKER.balance;
        uint256 callerBefore = STRANGER.balance;
        vm.prank(STRANGER);
        escrow.rescueStrayEth();
        require(LOCKER.balance == lockerBefore + EXTRA, "the stray ETH must go to the locker");
        require(STRANGER.balance == callerBefore, "the caller must not receive anything");
    }

    function testRescueAfterClaimGoesToLocker() public {
        ArrakisEscrow escrow = fundedOrder();
        vm.prank(LOCKER);
        escrow.markReady();
        vm.warp(MID);
        escrow.claim(HALF_CLAIMER);
        require(address(escrow).balance == 0, "claim must have emptied the escrow");
        vm.deal(address(escrow), EXTRA);
        uint256 lockerBefore = LOCKER.balance;
        vm.prank(providerAddr());
        escrow.rescueStrayEth();
        require(LOCKER.balance == lockerBefore + EXTRA, "after a claim the stray ETH must go to the locker");
    }

    function testRescueWithNothingReverts() public {
        ArrakisEscrow escrow = fundedOrder();
        vm.warp(T1);
        escrow.refund(HALF_LOCKER);
        expectEthRescueRevert(ArrakisEscrow.NothingToRescue.selector, STRANGER, escrow);
    }

    function testTokenRescueRefusedWhileOrderIsOpen() public {
        TestToken token = new TestToken();
        ArrakisEscrow escrow = fundedOrder();
        vm.prank(LOCKER);
        escrow.markReady();
        token.mint(address(escrow), TOKEN_AMOUNT);
        expectTokenRescueRevert(ArrakisEscrow.NotClosed.selector, STRANGER, escrow, address(token));
        require(token.balanceOf(address(escrow)) == TOKEN_AMOUNT, "the tokens must stay in escrow");
        require(token.balanceOf(LOCKER) == 0, "the locker must not receive a single atom");
        vm.warp(MID);
        uint256 before = providerAddr().balance;
        escrow.claim(HALF_CLAIMER);
        require(providerAddr().balance == before + AMOUNT, "the claimer must still be paid in full");
    }

    function testTokenRescueAfterCloseGoesToLocker() public {
        TestToken token = new TestToken();
        ArrakisEscrow escrow = fundedOrder();
        vm.warp(T1);
        vm.prank(STRANGER);
        escrow.refund(HALF_LOCKER);
        require(LOCKER.balance == AMOUNT, "refund must have paid the locker");
        token.mint(address(escrow), TOKEN_AMOUNT);
        uint256 callerBefore = token.balanceOf(STRANGER);
        vm.prank(STRANGER);
        escrow.rescueToken(address(token));
        require(token.balanceOf(LOCKER) == TOKEN_AMOUNT, "the tokens must go to the locker");
        require(token.balanceOf(STRANGER) == callerBefore, "the caller must not receive anything");
    }

    function testTokenRescueRejectsNonToken() public {
        ArrakisEscrow escrow = fundedOrder();
        vm.warp(T1);
        escrow.refund(HALF_LOCKER);
        expectTokenRescueRevert(ArrakisEscrow.BadToken.selector, STRANGER, escrow, address(0));
        expectTokenRescueRevert(ArrakisEscrow.BadToken.selector, STRANGER, escrow, STRANGER);
        RefusingTaker noBalance = new RefusingTaker();
        expectTokenRescueRevert(ArrakisEscrow.BadToken.selector, STRANGER, escrow, address(noBalance));
        expectTokenRescueRevert(ArrakisEscrow.BadToken.selector, STRANGER, escrow, address(0x02));
    }

    function testTokenRescueRefusesLyingToken() public {
        ArrakisEscrow escrow = fundedOrder();
        vm.warp(T1);
        escrow.refund(HALF_LOCKER);
        expectTokenRescueRevert(ArrakisEscrow.TransferFailed.selector, STRANGER, escrow, address(new LyingToken()));
        expectTokenRescueRevert(ArrakisEscrow.TransferFailed.selector, STRANGER, escrow, address(new TokenWithoutTransfer()));
    }

    function testTokenRescueWithNothingReverts() public {
        TestToken token = new TestToken();
        ArrakisEscrow escrow = fundedOrder();
        vm.warp(T1);
        escrow.refund(HALF_LOCKER);
        expectTokenRescueRevert(ArrakisEscrow.NothingToRescue.selector, STRANGER, escrow, address(token));
    }

    // =====================================================================================
    // 7) ФАБРИКА
    // =====================================================================================

    function testFactoryPredictsAndFundsInOneTx() public {
        ArrakisEscrowFactory factory = new ArrakisEscrowFactory();
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        q.locker = address(this);                 // на фабрике вносит msg.sender
        q.salt = keccak256("order-1");
        // ПОДПИСЬ ПОД ДОМЕН ФАБРИКИ: эскроу берёт verifyingContract = msg.sender, то есть адрес фабрики.
        (bytes32 r, bytes32 s, uint8 v) = signFor(q, address(factory));

        address predicted = factory.predict(q, r, s, v, commitOf(HALF_LOCKER), PT_LOCKER, PT_VIEW_LOCKER);
        vm.deal(address(this), AMOUNT);
        address created = factory.createOrderAndFund{value: AMOUNT}(
            q, r, s, v, commitOf(HALF_LOCKER), PT_LOCKER, PT_VIEW_LOCKER
        );
        require(created == predicted, "predict must match createOrderAndFund");

        ArrakisEscrow escrow = ArrakisEscrow(payable(created));
        (bool funded, , , uint256 balance) = escrow.status();
        require(funded && balance == AMOUNT, "one-transaction funding must work");
        require(escrow.edPointClaimer() == PT_CLAIMER, "the claimer point must be stored");
        // КОМИССИЯ ЗАЧИСЛЯЕТСЯ В КАССУ ИЗ УСЛОВИЙ, А НЕ В КАССУ ФАБРИКИ: фабрика кассы не заводит вовсе.
        require(escrow.cashier() == address(vault), "the escrow must take the cashier from the quote's terms");
    }

    /// @dev ВНОСИТЬ ВПРАВЕ ТОЛЬКО НАЗВАННЫЙ В КОТИРОВКЕ ВНЕСШИЙ: иначе деньги внесёт один, а роль `locker`
    /// досталась бы другому.
    function testFactoryRejectsFunderThatIsNotTheQuotedLocker() public {
        ArrakisEscrowFactory factory = new ArrakisEscrowFactory();
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);   // q.locker == LOCKER, а вносит тест
        (bytes32 r, bytes32 s, uint8 v) = sign(q);
        vm.deal(address(this), AMOUNT);
        bool fails;
        try factory.createOrderAndFund{value: AMOUNT}(q, r, s, v, commitOf(HALF_LOCKER), PT_LOCKER, PT_VIEW_LOCKER) {
            fails = false;
        } catch { fails = true; }
        require(fails, "only the quoted locker may fund the order");
    }

    function testFactoryRejectsZeroValue() public {
        ArrakisEscrowFactory factory = new ArrakisEscrowFactory();
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        q.locker = address(this);
        (bytes32 r, bytes32 s, uint8 v) = sign(q);
        bool fails;
        try factory.createOrderAndFund(q, r, s, v, commitOf(HALF_LOCKER), PT_LOCKER, PT_VIEW_LOCKER) {
            fails = false;
        } catch { fails = true; }
        require(fails, "zero value must be rejected");
    }

    function testSameTermsGiveSameAddress() public {
        ArrakisEscrowFactory factory = new ArrakisEscrowFactory();
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        q.locker = address(this);
        q.salt = keccak256("order-3");
        (bytes32 r, bytes32 s, uint8 v) = signFor(q, address(factory));
        vm.deal(address(this), AMOUNT * 2);
        address first = factory.createOrderAndFund{value: AMOUNT}(q, r, s, v, commitOf(HALF_LOCKER), PT_LOCKER, PT_VIEW_LOCKER);
        address same = factory.predict(q, r, s, v, commitOf(HALF_LOCKER), PT_LOCKER, PT_VIEW_LOCKER);
        require(first == same, "the same terms give the same address");
        require(ArrakisEscrow(payable(first)).termsHash() != bytes32(0), "terms must be non-zero");
    }

    /// @dev ВНОСЯЩИЙ ПО ПОДПИСИ (issue #97, часть A): транзакцию шлёт КТО УГОДНО, а вносившим записан тот,
    /// кто подписал ДАЙДЖЕСТ КОТИРОВКИ. Проверяется и положительный путь, и отказы: чужая подпись, подпись
    /// под другую фабрику, повторная отправка. `markReady`/`refund` остаются у `locker` по адресу.
    function testFactoryByDepositorSignatureAnyoneCanSend() public {
        ArrakisEscrowFactory factory = new ArrakisEscrowFactory();
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        q.locker = depositorAddr();
        q.salt = keccak256("depositor-order-1");
        (bytes32 r, bytes32 s, uint8 v) = signFor(q, address(factory));
        (uint8 dv, bytes32 dr, bytes32 ds) = vm.sign(DEPOSITOR_PK, OrderQuote.digest(q, address(factory), block.chainid));

        address predicted = factory.predict(q, r, s, v, commitOf(HALF_LOCKER), PT_LOCKER, PT_VIEW_LOCKER);
        vm.deal(STRANGER, AMOUNT);
        vm.prank(STRANGER);                       // ОТПРАВИТЕЛЬ - НЕ ВНОСЯЩИЙ
        address created = factory.createOrderAndFundByDepositor{value: AMOUNT}(
            q, r, s, v, dr, ds, dv, commitOf(HALF_LOCKER), PT_LOCKER, PT_VIEW_LOCKER
        );
        require(created == predicted, "the depositor path must give the same predicted address");
        ArrakisEscrow escrow = ArrakisEscrow(payable(created));
        require(escrow.locker() == depositorAddr(), "the signer must be recorded as the depositor");

        // ПОВТОРНАЯ ОТПРАВКА: второй CREATE2 на ту же соль отвергается EVM (адрес занят).
        vm.deal(STRANGER, AMOUNT);
        vm.prank(STRANGER);
        bool repeated;
        try factory.createOrderAndFundByDepositor{value: AMOUNT}(
            q, r, s, v, dr, ds, dv, commitOf(HALF_LOCKER), PT_LOCKER, PT_VIEW_LOCKER
        ) { repeated = false; } catch { repeated = true; }
        require(repeated, "a repeated send must not create a second order");

        // РОЛЬ ВНОСИВШЕГО ОСТАЁТСЯ У ПОДПИСАВШЕГО: он, и только он, отмечает готовность.
        vm.prank(STRANGER);
        bool strangerReady;
        try escrow.markReady() { strangerReady = false; } catch { strangerReady = true; }
        require(strangerReady, "a stranger must not mark ready");
        vm.prank(depositorAddr());
        escrow.markReady();
        vm.warp(MID);
        vm.prank(providerAddr());
        escrow.claim(HALF_CLAIMER);
        require(providerAddr().balance == AMOUNT, "the provider must be paid");
    }

    function testFactoryByDepositorRefusesForeignSignatures() public {
        ArrakisEscrowFactory factory = new ArrakisEscrowFactory();
        ArrakisEscrowFactory other = new ArrakisEscrowFactory();
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        q.locker = depositorAddr();
        q.salt = keccak256("depositor-order-2");
        (bytes32 r, bytes32 s, uint8 v) = signFor(q, address(factory));

        // 1) ПОДПИСЬ ЧУЖИМ КЛЮЧОМ: подписал провайдер, а вносившим назван depositor.
        (uint8 wv, bytes32 wr, bytes32 ws) = vm.sign(PROVIDER_PK, OrderQuote.digest(q, address(factory), block.chainid));
        vm.deal(address(this), AMOUNT);
        bool foreignKey;
        try factory.createOrderAndFundByDepositor{value: AMOUNT}(
            q, r, s, v, wr, ws, wv, commitOf(HALF_LOCKER), PT_LOCKER, PT_VIEW_LOCKER
        ) { foreignKey = false; } catch { foreignKey = true; }
        require(foreignKey, "a depositor signature from another key must be refused");

        // 2) ПОДПИСЬ ДЛЯ ДРУГОЙ ФАБРИКИ: домен другой (verifyingContract), здесь не восстановится.
        (uint8 ov, bytes32 orr, bytes32 os_) = vm.sign(DEPOSITOR_PK, OrderQuote.digest(q, address(other), block.chainid));
        vm.deal(address(this), AMOUNT);
        bool foreignFactory;
        try factory.createOrderAndFundByDepositor{value: AMOUNT}(
            q, r, s, v, orr, os_, ov, commitOf(HALF_LOCKER), PT_LOCKER, PT_VIEW_LOCKER
        ) { foreignFactory = false; } catch { foreignFactory = true; }
        require(foreignFactory, "a depositor signature for another factory must be refused");
    }

    /// @dev КАССА ВХОДИТ В termsHash. Слепок сверяется с ЗЕРКАЛОМ формулы: сними кассу из termsHash в
    /// контракте - и это равенство перестанет держаться (ломающий прогон ловит именно эту правку).
    function testCashierIsBoundIntoTermsHash() public {
        ArrakisEscrowFactory factory = new ArrakisEscrowFactory();
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        q.locker = address(this);
        q.salt = keccak256("cashier-order");
        // КАССА ТЕПЕРЬ ОБЯЗАНА БЫТЬ КАНОНИЧЕСКОЙ ArrakisFeeVault (#122), поэтому «другая касса» - это
        // ВТОРОЙ экземпляр того же кода: адрес другой, код тот же, termsHash всё равно обязан отличаться.
        ArrakisFeeVault otherVault = new ArrakisFeeVault();
        q.cashier = address(otherVault);
        (bytes32 r, bytes32 s, uint8 v) = signFor(q, address(factory));
        vm.deal(address(this), AMOUNT);
        address created = factory.createOrderAndFund{value: AMOUNT}(q, r, s, v, commitOf(HALF_LOCKER), PT_LOCKER, PT_VIEW_LOCKER);
        ArrakisEscrow escrow = ArrakisEscrow(payable(created));
        require(escrow.cashier() == address(otherVault), "the quote's cashier must be stored");

        bytes32 expected = keccak256(abi.encode(
            q.locker, providerAddr(), commitOf(HALF_LOCKER), commitOf(HALF_CLAIMER),
            PT_LOCKER, PT_CLAIMER, PT_VIEW_LOCKER, AMOUNT, READY_BY, T1, created, block.chainid,
            registry, address(otherVault), uint16(0), uint256(0), FEE_TO
        ));
        require(escrow.termsHash() == expected, "cashier must be inside termsHash");
    }

    function testDifferentPointsGiveDifferentTerms() public {
        ArrakisEscrowFactory factory = new ArrakisEscrowFactory();
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        q.locker = address(this);
        q.salt = keccak256("order-4");
        (bytes32 r, bytes32 s, uint8 v) = signFor(q, address(factory));
        vm.deal(address(this), AMOUNT * 2);
        address first = factory.createOrderAndFund{value: AMOUNT}(q, r, s, v, commitOf(HALF_LOCKER), PT_LOCKER, PT_VIEW_LOCKER);
        OrderQuote.Quote memory q2 = buyQuote(AMOUNT, 0, FEE_TO);
        q2.locker = address(this);
        q2.salt = keccak256("order-5");
        (bytes32 r2, bytes32 s2, uint8 v2) = signFor(q2, address(factory));
        address other = factory.createOrderAndFund{value: AMOUNT}(q2, r2, s2, v2, commitOf(HALF_LOCKER), keccak256("other-point"), PT_VIEW_LOCKER);
        require(first != other, "different points must give different addresses");
        require(
            ArrakisEscrow(payable(first)).termsHash() != ArrakisEscrow(payable(other)).termsHash(),
            "different points must give different terms"
        );
    }

    /// @dev ОБРАТНОЕ НАПРАВЛЕНИЕ (XMR -> ETH): эскроу фондирует ПРОВАЙДЕР, а забирает ПОЛЬЗОВАТЕЛЬ.
    /// Контракт для этого менять не нужно - у него РОЛИ, а не направление. Комиссию платит пользователь
    /// ВЫЧЕТОМ ИЗ ВЫПЛАТЫ (см. testSellFeeIsDeductedFromPayoutAndCredited).
    function testReverseRolesProviderFundsUserClaims() public {
        ArrakisEscrow escrow = fundedSell(0, FEE_TO);
        require(escrow.locker() == providerAddr(), "the provider must be the locker");
        require(escrow.claimer() == USER, "the user must be the claimer");

        vm.warp(READY_BY - 100);
        bool earlyClaim;
        vm.prank(USER);
        try escrow.claim(HALF_CLAIMER) { earlyClaim = false; } catch { earlyClaim = true; }
        require(earlyClaim, "claim must wait for ready");

        vm.prank(providerAddr());
        escrow.markReady();
        vm.warp(MID);
        vm.prank(USER);
        escrow.claim(HALF_CLAIMER);
        require(USER.balance == AMOUNT, "the user must be paid");
        require(escrow.revealedHalf() == HALF_CLAIMER && escrow.revealedByClaimer(), "the claimer half must be published");
    }

    function testReverseRolesRefundPublishesProviderHalf() public {
        ArrakisEscrow escrow = fundedSell(0, FEE_TO);
        vm.warp(T1);
        vm.prank(STRANGER);
        escrow.refund(HALF_LOCKER);
        require(providerAddr().balance == AMOUNT, "the provider must get the ETH back");
        require(escrow.revealedHalf() == HALF_LOCKER && !escrow.revealedByClaimer(), "the provider's half must be published");
    }

    // =====================================================================================
    // 15) #122: КАССА ИЗ УСЛОВИЙ - ЧУЖОЙ КОД НЕ ДОЛЖЕН ВАЛИТЬ ЗАБОР
    // =====================================================================================

    /// @dev Снятие проверки codehash в конструкторе краснит ЭТОТ тест: касса-двойник (тот же `depositFor`,
    /// другой код) была бы принята в ордер, а её откат валил бы `claim` - с половиной забирающего в calldata.
    function testCashierWithForeignCodeIsRejectedAtCreation() public {
        OrderQuote.Quote memory q = buyQuote(AMOUNT, FEE_BPS, FEE_TO);
        q.cashier = address(new RevertingCashier());        // метод тот же, код - чужой
        uint256 need = AMOUNT + AMOUNT * FEE_BPS / 10000;
        vm.deal(address(this), need);
        bool fails = !tryCreate(q, commitOf(HALF_LOCKER), need);
        require(fails, "a cashier whose code is not the canonical vault must be rejected at creation");
    }

    /// @dev Тот же отказ для адреса БЕЗ КОДА: код-хеш EOA не равен хешу кода кассы.
    function testCashierWithoutCodeIsRejected() public {
        OrderQuote.Quote memory q = buyQuote(AMOUNT, FEE_BPS, FEE_TO);
        q.cashier = STRANGER;                               // адрес без кода
        uint256 need = AMOUNT + AMOUNT * FEE_BPS / 10000;
        vm.deal(address(this), need);
        bool fails = !tryCreate(q, commitOf(HALF_LOCKER), need);
        require(fails, "a cashier without code must be rejected");
    }

    /// @dev КОНТРОЛЬ И ГЛАВНОЕ СЛЕДСТВИЕ: каноническая касса принимается, и `claim` с ненулевой комиссией
    /// проходит, а комиссия ЗАЧИСЛЯЕТСЯ. Чужой кассы в ордере теперь быть не может - отказ чужого кода
    /// не мешает ни забору, ни раскрытию половины.
    function testCanonicalVaultIsAcceptedAndClaimCreditsIt() public {
        ArrakisEscrow escrow = fundedBuy(FEE_BPS, FEE_TO);
        uint256 fee = AMOUNT * FEE_BPS / 10000;
        uint256 pushBefore = FEE_TO.balance;
        vm.warp(MID);                                    // окно забора: claim валиден и без отметки (#88)
        escrow.claim(HALF_CLAIMER);
        require(escrow.revealedHalf() == HALF_CLAIMER, "the claim must reveal the half");
        require(vault.balanceOf(FEE_TO) == fee, "the canonical vault must be credited with the fee");
        require(FEE_TO.balance == pushBefore, "the fee must be credited, not pushed");
    }

    // =====================================================================================
    // 16) #123: ОБЯЗАТЕЛЬСТВО-ТОЧКА - МУСОРНАЯ ПОЛОВИНА БОЛЬШЕ НЕ ОТКРЫВАЕТ ЭСКРОУ
    // =====================================================================================

    /// @dev ГЛАВНЫЙ ТЕСТ #123. Вносящий ETH кладёт обязательство `keccak256(МУСОР)` и точку НАСТОЯЩУЮ.
    /// СТАРЫЙ контракт (сверка `keccak256(half) == commit`) принял бы возврат мусорной половиной, вернул ETH
    /// и запер XMR второй стороны. Новый сверяет ТОЧКУ приёмом `ecrecover` - у мусора её нет. Возврат
    /// проверки к старой формуле краснит ЭТОТ тест: возврат пройдёт.
    function testJunkHalfThatMatchedTheOldKeccakCommitDoesNotRefund() public {
        bytes32 junk = bytes32(uint256(0xdeadbeef));
        bytes32 oldStyle = keccak256(abi.encodePacked(junk));   // ровно то, что принял бы СТАРЫЙ контракт
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        vm.deal(address(this), AMOUNT);
        ArrakisEscrow escrow = createWith(q, oldStyle, AMOUNT); // создание связь не проверяет - в этом и была дыра
        bool fails;
        try escrow.refund(junk) { fails = false; } catch { fails = true; }
        require(fails, "a half that only matched the old keccak commitment must not open the escrow");
        (bool funded, bool claimed, bool refunded, ) = escrow.status();
        require(funded && !claimed && !refunded, "the escrow must stay open: no refund happened");
    }

    /// @dev CLAIM-зеркало: мусорная половина забирающего (в старом стиле) не забирает ETH.
    function testJunkClaimerHalfThatMatchedTheOldKeccakCommitDoesNotClaim() public {
        bytes32 junk = bytes32(uint256(0xfeed));
        OrderQuote.Quote memory q = buyQuote(AMOUNT, 0, FEE_TO);
        q.commitHalfClaimer = keccak256(abi.encodePacked(junk)); // старый стиль обязательства
        vm.deal(address(this), AMOUNT);
        ArrakisEscrow escrow = createWith(q, commitOf(HALF_LOCKER), AMOUNT);
        vm.warp(MID);
        bool fails;
        try escrow.claim(junk) { fails = false; } catch { fails = true; }
        require(fails, "a junk claimer half must not claim");
    }

    /// @dev КОНТРОЛЬ: честная половина (чья точка даёт обязательство) возврат открывает и публикуется.
    function testCommittedPointHalfRefunds() public {
        ArrakisEscrow escrow = fundedBuy(0, FEE_TO);
        escrow.refund(HALF_LOCKER);
        require(escrow.revealedHalf() == HALF_LOCKER && !escrow.revealedByClaimer(),
            "the committed half must refund and be published");
    }

    /// @dev Половина ДРУГОЙ стороны обязательству-точке не отвечает - отказ (та же ветка `BadHalf`).
    function testHalfOfTheOtherSideIsRejected() public {
        ArrakisEscrow escrow = fundedBuy(0, FEE_TO);
        bool fails;
        try escrow.refund(HALF_CLAIMER) { fails = false; } catch { fails = true; }
        require(fails, "the other side's half must not refund");
    }

}
