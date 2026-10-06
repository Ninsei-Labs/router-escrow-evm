// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {OrderQuote} from "./OrderQuote.sol";
import {ArrakisFeeVault} from "./ArrakisFeeVault.sol";

/// @notice Что эскроу спрашивает у РЕЕСТРА, названного в условиях ордера: чей это ключ котировок.
/// @dev Минимальный интерфейс объявлен здесь, а не вынесен в отдельный файл: эскроу не «знает» реестры,
/// он умеет ровно один вызов и исполняет то, что подписано в условиях (решение 13). Реестров может быть
/// сколько угодно, и любой разворачивает свой без правок протокола.
interface IMakerRegistry {
    function providerOf(address key) external view returns (address);
}

/// @notice Что эскроу спрашивает у КАССЫ: зачислить комиссию получателю. Отправлять сразу нельзя -
/// получатель, не принимающий ETH, сломал бы забор (док 52 §13).
interface IFeeVault {
    function depositFor(address recipient) external payable;
}

/// @title ArrakisEscrow - эскроу одной сделки XMR<->EVM
///
/// ЧТО ЭТО. Один контракт = один ордер. Одна сторона вносит нативный ETH, вторая забирает его,
/// предъявив СВОЮ половину ключа траты Monero. Половина при этом становится публичной - именно на этом
/// держится связь с Monero-ногой: из двух половин стороны собирают ключ к совместному адресу.
/// Разбор: .hermes/docs/27-half-release-by-settlement.md.
///
/// ЧЕГО ЗДЕСЬ НЕТ. Нет owner'а, нет admin-функций, нет апгрейда, нет прокси, нет оракула, нет паузы.
/// Реестр мейкеров - НЕ настройка контракта: он приходит в условиях ордера и входит в termsHash.
///
/// ПОДПИСАННАЯ КОТИРОВКА ПРОВЕРЯЕТСЯ ЗДЕСЬ, А НЕ В КЛИЕНТЕ. При рождении ордера эскроу восстанавливает
/// подписанта EIP-712-котировки (формат - OrderQuote.sol, тот же, что у ноды и SDK), требует, чтобы это был
/// ровно названный в котировке ключ, и чтобы этот ключ по РЕЕСТРУ ИЗ УСЛОВИЙ принадлежал заявленному
/// провайдеру: providerOf(quoteKey) == provider. Без этого подпись удостоверяла бы сама себя.
///
/// ГЛАВНОЕ РЕШЕНИЕ: ПОЛОВИНУ ОТДАЁТ ТА ФУНКЦИЯ, КОТОРАЯ ДВИГАЕТ ETH. Раньше половина лежала в контракте
/// зашифрованной и вскрывалась получателем сразу - отсюда была гонка, которую не лечили никакие сроки.
/// Теперь половина не передаётся заранее: её публикует сам расчёт. `claim` публикует половину того, кто
/// забирает ETH; `refund` - половину того, кто его вносил. Отсюда свойство: без своей половины никто не
/// может забрать Monero, а взять ETH и не отдать Monero нельзя, потому что половина уходит наружу ровно
/// вместе с ETH.
///
/// СРОКА ДВА, И В КАЖДЫЙ МОМЕНТ ВАЛИДНО РОВНО ОДНО ДЕЙСТВИЕ (правило Athanor/COMIT, issue #88).
/// - `readyBy`: до него `locker` либо отмечает `ready` ("XMR вижу"), ЛИБО возвращает свои ETH, пока
///   отметки нет. Это единственное окно, где решает ВНЁСШИЙ: он обязан отметить приход или выйти.
///   `claim` здесь разрешён ТОЛЬКО при поставленном `ready`.
/// - от `readyBy` до `t1`: `claim` открыт И БЕЗ `ready` - вторая сторона забирает ETH своей половиной,
///   если внёсший не пошевелился. Возврата в этом окне нет ни у кого.
/// - с `t1`: `claim` запрещён, `refund` открыт кому угодно (роль watchtower), и получатель всегда `locker`.
/// ОКНА НЕ ПЕРЕСЕКАЮТСЯ НИ В ОДНУ СЕКУНДУ: `claim` требует `ready || now >= readyBy`, а `refund` открыт
/// лишь при `!ready` ДО `readyBy` либо после `t1`; пересечение вернуло бы спор, который решает газ.
///
/// ПОЧЕМУ ЗАБОР ОТКРЫТ ПО ВРЕМЕНИ ПОСЛЕ `readyBy`, ХОТЯ КОНТРАКТ НЕ ВИДИТ MONERO. Проверить, что XMR
/// отправлены, контракт не может. Поэтому забирающий в принципе может взять ETH, не отправив ни аттома XMR.
/// Этот риск ПРИНЯТ СОЗНАТЕЛЬНО, но только как следствие молчания внёсшего: взять ETH, ничего не отправив,
/// можно ЛИШЬ если внёсший НЕ вернул свои ETH до `readyBy`. Это его обязанность (та же, что в Athanor и
/// COMIT), и обе наши стороны её исполняют: пользователь видит предупреждение до оплаты и его клиент
/// возвращает ETH сам, а нода-мейкер всегда онлайн. Взамен снят тупик: раньше молчащий внёсший запирал XMR
/// второй стороны до `t1` и, если не возвращался, навсегда.
///
/// ВАЖНОЕ СВОЙСТВО, КОТОРОЕ ЭТО НЕ ЛОМАЕТ. `claim` публикует половину ЗАБИРАЮЩЕГО. Значит вернувшийся
/// позже внёсший (например, пользователь с файлом восстановления) соберёт по ней ключ траты и всё равно
/// выведет свои XMR. В COMIT при `punish` XMR теряются - здесь нет.
///
/// ЧЕГО КОНТРАКТ ПО-ПРЕЖНЕМУ НЕ ГАРАНТИРУЕТ. Он не проверяет СВЯЗЬ половины с Monero-адресом: ed25519 в
/// EVM отсутствует как примитив. Связь подтверждает доказательство DLEQ, которое проверяет та сторона,
/// которая рискует, ДО своего действия (доки 20 §12 и 28). Контракт здесь держит деньги по правилам и
/// делает обязательства неизменяемыми; он не арбитр корректности половины.
contract ArrakisEscrow {
    /// @notice Обязательства не совпали с предъявленной половиной.
    error BadHalf();
    /// @notice Условия ордера несовместимы (нулевое обязательство, нулевая точка, сроки).
    error BadTerms();
    /// @notice Подпись котировки негодна: не тот ключ, не та форма, высокое s.
    error BadSignature();
    /// @notice Касса комиссии не названа в котировке: комиссию некуда зачислить.
    error BadCashier();
    /// @notice Реестр из условий ордера не ответил `providerOf` (нет кода либо ответ не адрес).
    error BadRegistry();
    /// @notice Ключ, подписавший котировку, по реестру принадлежит НЕ заявленному провайдеру.
    error WrongProvider();
    /// @notice Срок годности котировки истёк.
    error QuoteExpired();
    /// @notice Котировка подписана для другой сети.
    error BadChain();
    /// @notice Комиссия в котировке не согласована со ставкой/суммой, либо получатель пуст при ненулевой ставке.
    error BadFee();
    /// @notice По условиям ордера нельзя понять, кто пользователь интерфейса: провайдер не является ни
    /// вносившим, ни забирающим. Тогда неизвестно, с чьей стороны брать комиссию, - и ордер отвергается.
    error CannotTellWhoPays();
    /// @notice Кто внёс ETH. Только он отмечает `ready`; ему же ETH возвращается всегда.
    error NotLocker();
    /// @notice До `readyBy` забрать без поставленного `ready` нельзя (после `readyBy` - можно).
    error NotReady();
    /// @notice Срок отметки `ready` прошёл.
    error ReadyWindowClosed();
    /// @notice Окно забора закрыто (`t1` наступил).
    error ClaimWindowClosed();
    /// @notice Возврат ещё закрыт (`t1` не наступил).
    error TooEarly();
    /// @notice Ордер уже закрыт: забран или возвращён.
    error AlreadyClosed();
    /// @notice Ордер ещё ОТКРЫТ: спасать нечего, пока он открыт - деньги двигают только `claim` и `refund`.
    error NotClosed();
    /// @notice Внесено не ровно требуемое (сумма ордера, а в покупке - она же плюс комиссия).
    error WrongAmount(uint256 expected, uint256 got);
    /// @notice Не внесено ни аттома.
    error NotFunded();
    /// @notice На эскроу нет ETH помимо обычных путей - спасать нечего.
    error NothingToRescue();
    /// @notice Адрес не является токеном: нет кода, либо его ответ не разобран (баланс не 32 байта).
    error BadToken();
    /// @notice Перевод ETH не прошёл.
    error TransferFailed();
    /// @notice Ставка комиссии выше потолка.
    error FeeTooHigh(uint256 bps);

    /// @notice ЕДИНСТВЕННЫЙ потолок ставки комиссии в базисных пунктах: 200 = 2%. Больше нигде не дублируется.
    /// @dev Ставка теперь приходит из ПОДПИСАННЫХ условий ордера, а не из настройки контракта, поэтому
    /// потолок обязан стоять там, где комиссия берётся, - в эскроу. Опечатка в разряде (3000 вместо 300)
    /// стоила бы трети сделки; 2% ограничивают ущерб и оставляют политике комиссии запас внутри потолка.
    uint16 public constant MAX_FEE_BPS = 200;

    /// @notice x-координата базовой точки G на secp256k1. Нужна приёму `ecrecover`, которым цепь проверяет,
    /// что раскрытая половина отвечает обязательству-ТОЧКЕ (#123).
    uint256 private constant SECP_GX =
        0x79BE667EF9DCBBAC55A06295CE870B07029BFCDB2DCE28D959F2815B16F81798;
    /// @notice Порядок группы secp256k1: по нему приводится `half·gx` в приёме `ecrecover`.
    uint256 private constant SECP_N =
        0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;

    /// @notice Кто внёс ETH. Только он может вернуть до t1; ему же они возвращаются всегда.
    address payable public immutable locker;
    /// @notice Кто забирает ETH, предъявив свою половину.
    address payable public immutable claimer;

    /// @notice Обязательство на половину того, кто внёс ETH: `keccak256(x || y)` от secp256k1-точки
    /// `half·G`, то есть АДРЕС этой точки. Не `keccak256(половина)`: обязательство держит ТОЧКУ, и цепь при
    /// раскрытии проверяет её приёмом `ecrecover` (`halfMatchesCommit`), а не совпадение хеша числа (#123).
    bytes32 public immutable commitHalfLocker;
    /// @notice Обязательство на половину того, кто забирает ETH: тот же `keccak256` от точки `half·G`.
    bytes32 public immutable commitHalfClaimer;

    /// @notice Публичная точка ed25519 половины, внёсшего ETH (P_a). Нужна стороне для сборки адреса.
    bytes32 public immutable edPointLocker;
    /// @notice Публичная точка ed25519 половины забирающего (P_b).
    bytes32 public immutable edPointClaimer;
    /// @notice Публичная точка ed25519 половины ПРОСМОТРА внёсшего (V_a).
    /// @dev Нужна забирающему, чтобы собрать общий адрес Monero ИЗ ПОЛЕЙ ОРДЕРА: адрес есть сумма четырёх
    /// точек - половин траты и половин просмотра. Публична она ровно настолько же, насколько публичен сам
    /// адрес. Раскрывать чужую половину траты для этого не требуется.
    bytes32 public immutable edViewPointLocker;

    /// @notice Точная сумма взноса: расхождение после раскрытия половины необратимо.
    uint256 public immutable amount;
    /// @notice До этого момента `locker` вправе отметить `ready` ИЛИ вернуть ETH, пока отметки нет.
    /// @dev С `readyBy` забор открыт всякому забирающему и БЕЗ отметки - вплоть до `t1`.
    uint64 public immutable readyBy;
    /// @notice С этого момента забор закрыт, а возврат открыт кому угодно.
    uint64 public immutable t1;

    /// @notice Адрес реестра мейкеров ИЗ УСЛОВИЙ ОРДЕРА (не настройка контракта). Входит в termsHash.
    address public immutable registry;
    /// @notice Адрес провайдера, заявленный в котировке. Проверен по реестру при рождении ордера.
    address public immutable provider;
    /// @notice Адрес ключа, которым подписана котировка (у соло-мейкера совпадает с провайдером).
    address public immutable quoteKey;
    /// @notice Срок годности котировки в СЕКУНДАХ - той же шкале, что сроки ордера (readyBy, t1),
    /// окна и block.timestamp. Единица одна на весь контракт: пересчёт между шкалами здесь и был бы
    /// единственным местом, где ошибка на тысячу проходит незамеченной.
    uint64 public immutable validUntil;
    /// @notice Нонс котировки: защита от повторного предъявления той же подписи.
    uint256 public immutable nonce;

    /// @notice Ставка комиссии в базисных пунктах (30 = 0.30%). Из ПОДПИСАННЫХ условий ордера.
    uint16 public immutable feeBps;
    /// @notice Кто получает комиссию. Из подписанных условий; комиссия зачисляется ему в кассу.
    address payable public immutable feeRecipient;
    /// @notice Комиссия в wei. Посчитана ОДИН РАЗ при создании, округление ВНИЗ, и входит в termsHash.
    uint256 public immutable fee;
    /// @notice КТО ПЛАТИТ КОМИССИЮ ЗАВИСИТ ОТ НАПРАВЛЕНИЯ, и это зафиксировано при рождении.
    /// @dev true - покупка (провайдер забирает ETH): комиссия платится СВЕРХУ взноса пользователя-вносившего,
    /// забирающий получает ровно `amount`. false - продажа (провайдер вносит ETH): комиссия ВЫЧИТАЕТСЯ из
    /// выплаты пользователю-забирающему, он получает `amount - fee`. В обоих случаях комиссию платит
    /// пользователь интерфейса, а не провайдер.
    bool public immutable feeOnTop;

    /// @notice Касса комиссии: сюда ЗАЧИСЛЯЕТСЯ комиссия, отсюда получатель забирает её сам.
    address public immutable cashier;

    /// @notice Деньги внесены. Всегда true: ордер рождается зафондированным.
    bool public funded;
    /// @notice Внёсший ETH подтвердил, что видит XMR. Без этого забор невозможен.
    bool public ready;
    /// @notice Забран по половине.
    bool public claimed;
    /// @notice Возвращён.
    bool public refunded;

    /// @notice Половина, раскрытая расчётом: для заметания Monero. Читается из события и из состояния.
    bytes32 public revealedHalf;
    /// @notice Кто раскрыл эту половину: true - забирающий по `claim`, false - внёсший по `refund`.
    bool public revealedByClaimer;

    /// @notice Половина раскрыта расчётом. Из неё вторая сторона собирает ключ траты.
    event HalfRevealed(bytes32 half, bool byClaimer);
    /// @notice Ордер создан. Все поля - чтобы сторона могла сверить ордер, не пересказывая его в чате.
    /// @dev Провайдер и ключ подписи - в событии: отзыв ключа задним числом ничего не отмывает (решение 11).
    event OrderTerms(
        address indexed escrow, address indexed locker, address indexed claimer,
        bytes32 commitHalfLocker, bytes32 commitHalfClaimer,
        bytes32 edPointLocker, bytes32 edPointClaimer,
        bytes32 edViewPointLocker,
        uint256 amount, uint64 readyBy, uint64 t1,
        address registry, address provider, address quoteKey,
        uint16 feeBps, uint256 fee, address feeRecipient
    );
    /// @notice Отметка готовности: с этого момента забор разрешён.
    event Ready(address indexed by);
    /// @notice Лишнее, попавшее в эскроу ПОМИМО обычных путей, отправлено внёсшему ETH.
    /// @dev Одно событие на оба пути спасения: `token == address(0)` - нативный ETH, иначе адрес токена.
    event StrayRescued(address indexed token, address indexed to, uint256 amount);

    /// @param quote подписанный набор условий ордера (формат - OrderQuote.sol)
    /// @param sigR подпись котировки, r (32)
    /// @param sigS подпись котировки, s (32); обязан быть низким (EIP-2)
    /// @param sigV подпись котировки, v: 0/1 либо 27/28
    /// @param commitHalfLocker_ keccak256 половины внёсшего
    /// @param edPointLocker_ публичная точка ed25519 половины внёсшего (P_a)
    /// @param edViewPointLocker_ публичная точка ed25519 половины ПРОСМОТРА внёсшего (V_a)
    /// @dev Касса комиссии приходит в САМОЙ котировке (поле `cashier`) и входит в `termsHash`: она - часть
    /// подписанных условий ордера, а не настройка фабрики (#103).
    ///
    /// КОНСТРУКТОР PAYABLE: создание и внесение - одна транзакция. Иначе кошелёк оценивает вторую
    /// транзакцию по адресу, где кода ещё нет, и верная транзакция падает по заниженному газу.
    constructor(
        OrderQuote.Quote memory quote,
        bytes32 sigR,
        bytes32 sigS,
        uint8 sigV,
        bytes32 commitHalfLocker_,
        bytes32 edPointLocker_,
        bytes32 edViewPointLocker_
    ) payable {
        // 1) ПОДПИСЬ. verifyingContract - msg.sender, то есть ФАБРИКА, которая создаёт ордер: подпись,
        //    сделанная для другого адреса фабрики, здесь не восстановится. chainId - живой.
        address signer = OrderQuote.recover(quote, msg.sender, block.chainid, sigR, sigS, sigV);
        if (signer == address(0) || signer != quote.quoteKey) revert BadSignature();
        // 2) ПРОИСХОЖДЕНИЕ КЛЮЧА - ПО РЕЕСТРУ ИЗ УСЛОВИЙ. Без этой сверки подпись удостоверяет сама себя:
        //    любой ключ назвал бы себя провайдером. Реестр отвечает только «чей это ключ».
        if (quote.registry == address(0)) revert BadRegistry();
        (bool okReg, bytes memory regReply) = quote.registry.staticcall(
            abi.encodeWithSelector(IMakerRegistry.providerOf.selector, quote.quoteKey)
        );
        if (!okReg || regReply.length != 32) revert BadRegistry();
        if (abi.decode(regReply, (address)) != quote.provider) revert WrongProvider();
        // 3) СРОК ГОДНОСТИ КОТИРОВКИ - В СЕКУНДАХ, КАК И block.timestamp. Никакого приведения шкал:
        //    единственная единица времени (секунды) убирает место, где ошибка на тысячу жила молча.
        if (uint256(quote.validUntil) < block.timestamp || quote.validUntil == 0) revert QuoteExpired();
        // 4) СЕТЬ. Связана и в домене, и в теле; расхождение отвергается названной причиной, а не общим
        //    «подпись не сошлась».
        if (quote.chainId != block.chainid) revert BadChain();
        // 4b) КАССА КОМИССИИ - ИЗ ПОДПИСАННЫХ УСЛОВИЙ ОРДЕРА, а не настройка фабрики (#103). Пустой адрес
        //     означал бы, что зачислять комиссию некуда: отказ, а не «зачислим в никуда».
        if (quote.cashier == address(0)) revert BadCashier();
        // 4c) КАССА ОБЯЗАНА БЫТЬ ЭКЗЕМПЛЯРОМ КАНОНИЧЕСКОЙ ArrakisFeeVault (#122). Адрес кассы называет
        //     сторона (покупатель в покупке, нода в продаже), и одной проверки «не ноль» не хватало: чужой
        //     контракт с методом `depositFor`, который ОТКАТЫВАЕТ, валил `claim`. А упавший `claim` всё равно
        //     попадает в блок - вместе с половиной забирающего в calldata; вторая сторона собирала ключ и
        //     забирала XMR, а ETH после `t1` возвращался вносившему через `refund`. Отказ чужого кода не
        //     должен мешать забору и раскрытию - поэтому касса, не равная по КОДУ канонической, отвергается
        //     ЗДЕСЬ, на рождении ордера, до всяких денег и до подписи котировки. У ArrakisFeeVault нет
        //     конструктора и immutable-полей, поэтому хеш её кода одинаков у всех экземпляров, а `depositFor`
        //     откатывает только на нулевом получателе (при `fee > 0` он запрещён проверкой `BadFee`).
        if (quote.cashier.codehash != keccak256(type(ArrakisFeeVault).runtimeCode)) revert BadCashier();
        // 5) УСЛОВИЯ ОРДЕРА. Ордер без обязательства или точки - сломанная сделка. Сроки обязаны быть
        //    согласованы: readyBy строго раньше t1, иначе вернулось бы окно, где забор и возврат валидны разом.
        if (quote.locker == address(0) || quote.claimer == address(0) || quote.claimer == quote.locker) revert BadTerms();
        if (quote.commitHalfClaimer == bytes32(0) || quote.edPointClaimer == bytes32(0)) revert BadTerms();
        if (commitHalfLocker_ == bytes32(0) || edPointLocker_ == bytes32(0)) revert BadTerms();
        // ТОЧКА ПРОСМОТРА ТОЖЕ ОБЯЗАТЕЛЬНА: без неё адрес Monero по ордеру не собрать.
        if (edViewPointLocker_ == bytes32(0)) revert BadTerms();
        if (quote.amount == 0) revert BadTerms();
        if (quote.readyBy == 0 || quote.t1 <= quote.readyBy) revert BadTerms();
        // 6) КОМИССИЯ - ИЗ ПОДПИСАННЫХ УСЛОВИЙ, И ЕЁ ФОРМУЛА ОДНА. Ставка не выше потолка; величина в wei
        //    обязана совпасть с формулой amount * bps / 10000 (округление вниз); пустой получатель при
        //    ненулевой ставке - сломанный ордер (комиссия сгорела бы).
        if (quote.feeBps > MAX_FEE_BPS) revert FeeTooHigh(quote.feeBps);
        if (quote.fee != quote.amount * quote.feeBps / 10000) revert BadFee();
        if (quote.feeBps != 0 && quote.feeRecipient == address(0)) revert BadFee();
        // 7) КТО ПЛАТИТ. Комиссию всегда платит ПОЛЬЗОВАТЕЛЬ ИНТЕРФЕЙСА - сторона, которой НЕ является
        //    провайдер. Провайдер в котировке известен; сторона ордера, совпавшая с ним, и есть провайдер.
        //    Забирает ETH провайдер - это покупка (комиссия сверху взноса); вносит ETH провайдер - продажа
        //    (комиссия вычитается из выплаты). Провайдер не назван ни там, ни там - понять нечего, отказ.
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
            address(this), quote.locker, quote.claimer,
            commitHalfLocker_, quote.commitHalfClaimer, edPointLocker_, quote.edPointClaimer, edViewPointLocker_,
            quote.amount, quote.readyBy, quote.t1,
            quote.registry, quote.provider, quote.quoteKey,
            uint16(quote.feeBps), quote.fee, quote.feeRecipient
        );

        // ВНЕСЕНИЕ ПРОИСХОДИТ ЗДЕСЬ И ТОЛЬКО ЗДЕСЬ. Отдельной функции внесения нет: двухшаговый путь
        // («создать пустым, внести вторым вызовом») и был единственным источником запирания денег.
        // ВНОСИТСЯ РОВНО ТО, ЧТО СЛЕДУЕТ ИЗ НАПРАВЛЕНИЯ: покупка - `amount + fee` (комиссия сверху, её
        // платит пользователь), продажа - `amount` (комиссия удержится из выплаты при `claim`).
        uint256 required = feeOnTop ? quote.amount + quote.fee : quote.amount;
        if (msg.value != required) revert WrongAmount(required, msg.value);
        funded = true;
        emit Ready(address(0));   // отметка о внесении: ready здесь НЕ ставится, это разные вещи
    }

    /// @notice Отметить готовность: "XMR вижу". Только внёсший и только до `readyBy`.
    /// @dev Это ФЛАГ, а не путь денег: он ничего не платит и никому не начисляет. Ложная отметка вредит
    /// тому, кто её поставил: забирающий получит ETH, а половина станет публичной - и он доберёт Monero.
    function markReady() external {
        if (msg.sender != locker) revert NotLocker();
        if (!funded) revert NotFunded();
        if (claimed || refunded) revert AlreadyClosed();
        if (block.timestamp >= readyBy) revert ReadyWindowClosed();
        if (ready) revert AlreadyClosed();
        ready = true;
        emit Ready(msg.sender);
    }

    /// @notice Раскрытая половина отвечает ОБЯЗАТЕЛЬСТВУ-ТОЧКЕ: `half·G` на secp256k1 даёт адрес из commit.
    /// @dev ПРИЁМ ВИТАЛИКА («you can kinda abuse ecrecover to do ecmul in secp256k1 today»):
    /// `ecrecover(0, 27, gx, half·gx mod n)` возвращает адрес публичного ключа `half·G`, то есть умножение
    /// точки на скаляр БЕЗ арифметики на кривой. Так цепь проверяет не «хеш сошёлся», а «половина ТА САМАЯ»:
    /// раньше `keccak256(half)` принимал любое число с совпавшим хешем, и вносящий ETH мог закоммитить
    /// `keccak256(мусор)`, вернуть этим мусором ETH, заперев XMR второй стороны (#123). Обязательство
    /// связывает половину с secp256k1-точкой, а точку с ed25519-точкой и адресом Monero связывает DLEQ -
    /// доказательство, которое рискующая сторона проверяет ДО платежа. Разбор: .hermes/docs/55-redeploy-pending.md.
    function halfMatchesCommit(bytes32 half, bytes32 commit) private pure returns (bool) {
        address q = ecrecover(0, 27, bytes32(SECP_GX), bytes32(mulmod(uint256(half), SECP_GX, SECP_N)));
        return uint160(uint256(commit)) == uint160(q);
    }

    /// @notice Забрать ETH, предъявив СВОЮ половину. До `readyBy` - только при `ready`, после - и без него,
    /// но всегда до `t1`.
    /// @dev ЗАБОР БЕЗ `ready` - ЭТО И ЕСТЬ РЕШЕНИЕ issue #88. Отметку `ready` вправе поставить только
    /// внёсший и только до `readyBy`; если он этого не сделал и не вернул свои ETH, вторая сторона берёт
    /// ETH своей половиной, не дожидаясь `t1`. Так молчащий внёсший больше не запирает XMR контрагента.
    /// @dev Половина сохраняется в состоянии ДО перевода: она и есть публичное доказательство, связывающее
    /// EVM-ногу с Monero-ногой.
    function claim(bytes32 halfClaimer) external {
        if (claimed || refunded) revert AlreadyClosed();
        // `ready || now >= readyBy`: ДО readyBy отметка обязательна, ПОСЛЕ - нет. До t1 - всегда.
        if (!ready && block.timestamp < readyBy) revert NotReady();
        if (block.timestamp >= t1) revert ClaimWindowClosed();
        if (!halfMatchesCommit(halfClaimer, commitHalfClaimer)) revert BadHalf();

        claimed = true;
        revealedHalf = halfClaimer;
        revealedByClaimer = true;
        emit HalfRevealed(halfClaimer, true);

        // ВЫПЛАТА ЗАВИСИТ ОТ НАПРАВЛЕНИЯ, знание о котором зафиксировано при рождении.
        //   покупка (feeOnTop):  эскроу держит `amount + fee`, забирающий получает `amount`.
        //   продажа (!feeOnTop): эскроу держит `amount`, забирающий получает `amount - fee`.
        // В ОБОИХ СЛУЧАЯХ комиссия уходит получателю, а заплаченное забирающим - это ровно то, что подписано.
        uint256 payout = feeOnTop ? amount : amount - fee;
        (bool okClaimer, ) = claimer.call{value: payout}("");
        if (!okClaimer) revert TransferFailed();

        // КОМИССИЯ НЕ ОТПРАВЛЯЕТСЯ, А ЗАЧИСЛЯЕТСЯ В КАССУ: получатель, не принимающий ETH, иначе сломал бы
        // забор целиком. Касса принимает ETH всегда, а получатель забирает своё сам (`withdraw`).
        uint256 feeOut = fee;
        if (feeOut != 0) {
            IFeeVault(cashier).depositFor{value: feeOut}(feeRecipient);
        }
    }

    /// @notice Вернуть ETH ДО `readyBy`, ПОКА ОТМЕТКИ НЕТ, ИЛИ ПОСЛЕ `t1`. Предъявив свою половину; вызов
    /// вправе отправить кто угодно.
    /// @dev ДВА ОКНА, И ОБА НЕ ПЕРЕСЕКАЮТСЯ С `claim`. (1) ДО `readyBy` без отметки: внёсший, не увидевший
    /// XMR, обязан выйти из сделки сам - и возврат публикует его половину, по которой вторая сторона
    /// забирает свои XMR. (2) ПОСЛЕ `t1`: если забор не состоялся, вернуть может кто угодно - иначе внесшего
    /// можно было бы заморозить навсегда, и роль эту берёт на себя watchtower.
    /// @dev Кому угодно - потому что иначе внесшего можно было бы заморозить. Получатель всегда `locker`:
    /// иной получатель в контракте не зашит, поэтому вызывающий ничего не может перенаправить себе.
    function refund(bytes32 halfLocker) external {
        if (claimed || refunded) revert AlreadyClosed();
        if (block.timestamp < t1 && (block.timestamp >= readyBy || ready)) revert TooEarly();
        if (!halfMatchesCommit(halfLocker, commitHalfLocker)) revert BadHalf();

        refunded = true;
        revealedHalf = halfLocker;
        revealedByClaimer = false;
        emit HalfRevealed(halfLocker, false);

        // ВОЗВРАЩАЕТСЯ ВЕСЬ ОСТАТОК - то есть всё, что внесено. Комиссия НЕ удерживается при возврате:
        // неудавшаяся сделка не должна стоить вносившему ничего.
        (bool ok, ) = locker.call{value: address(this).balance}("");
        if (!ok) revert TransferFailed();
    }

    /// @notice Забрать ETH, попавший в эскроу ПОМИМО обычных путей. Только после закрытия, и всегда `locker`.
    /// @dev Вызывать вправе кто угодно - иначе того, кому причитается, можно заморозить, просто не вызывая
    /// функцию. Получатель при этом НЕ параметр, он зашит - `locker`. Пока ордер открыт, деньги двигают
    /// ровно два пути - `claim` и `refund`; обойти их нельзя, иначе вносивший обобрал бы забирающего.
    function rescueStrayEth() external {
        if (!claimed && !refunded) revert NotClosed();
        uint256 balance = address(this).balance;
        if (balance == 0) revert NothingToRescue();
        // СНАЧАЛА СОБЫТИЕ, ПОТОМ ПЕРЕВОД: получатель узнаёт сумму даже при повторном входе. Повторный вход
        // не страшен: состояние ордера не меняется, получатель зашит, `call` передаёт РОВНО прочитанный баланс.
        emit StrayRescued(address(0), locker, balance);
        (bool ok, ) = locker.call{value: balance}("");
        if (!ok) revert TransferFailed();
    }

    /// @notice Забрать ТОКЕНЫ, попавшие в эскроу ПОМИМО обычных путей. Те же правила, что у ETH-пути.
    /// @dev Контракт токенов не принимает и не двигает. ПОЛИТИКА: токены, присланные ТРЕТЬИМ ЛИЦОМ, уходят
    /// ВНЁСШЕМУ ETH, а не отправителю: ERC-20 не сообщает, кто перевёл средства, поэтому «вернуть тому, кто
    /// прислал» невозможно технически. Взамен получатель не параметр, и перенаправить чужое вызывающий не может.
    /// @dev ВЫЗОВЫ НИЗКОУРОВНЕВЫЕ: у контракта ноль внешних зависимостей, поэтому селекторы посчитаны явно
    /// (`balanceOf(address)` = 0x70a08231, `transfer(address,uint256)` = 0xa9059cbb). Ответы проверяются оба:
    /// баланс обязан быть РОВНО одним словом, перевод - не только успешным, но и НЕ ЛОЖНЫМ. Пустой ответ -
    /// не отказ: так ведут себя токены, вовсе не возвращающие `bool`.
    function rescueToken(address token) external {
        if (!claimed && !refunded) revert NotClosed();
        // АДРЕС БЕЗ КОДА - НЕ ТОКЕН: вызов к адресу без кода успешен и просто ничего не возвращает, а
        // предкомпилированный контракт (например SHA-256, 0x02) отвечает данными, не имея кода вовсе.
        if (token == address(0) || token.code.length == 0) revert BadToken();

        (bool okBalance, bytes memory balanceReply) = token.staticcall(
            abi.encodeWithSelector(bytes4(0x70a08231), address(this))   // balanceOf(address)
        );
        if (!okBalance || balanceReply.length != 32) revert BadToken();
        uint256 balance = abi.decode(balanceReply, (uint256));
        if (balance == 0) revert NothingToRescue();

        emit StrayRescued(token, locker, balance);

        (bool okTransfer, bytes memory transferReply) = token.call(
            abi.encodeWithSelector(bytes4(0xa9059cbb), locker, balance)  // transfer(address,uint256)
        );
        if (!okTransfer) revert TransferFailed();
        if (transferReply.length != 0 && (transferReply.length < 32 || !abi.decode(transferReply, (bool)))) {
            revert TransferFailed();
        }
    }

    /// @notice Условия ордера одним хешем: обе стороны сверяют их, не пересказывая друг другу поля.
    /// @dev Включает обязательства И ВСЕ точки ордера, в том числе точку ПРОСМОТРА внёсшего: порядок - как в OrderTerms.
    /// @dev АДРЕС РЕЕСТРА, КАССА КОМИССИИ, СТАВКА И ПОЛУЧАТЕЛЬ КОМИССИИ ВХОДЯТ В СЛЕПОК. Реестр - потому
    /// что он называет, ЧЬИМ считается ключ подписи (решение 13); касса - чтобы комиссия интерфейса не
    /// размазывалась по кассам мейкеров и её нельзя было подменить после подписи (#103); ставка и получатель -
    /// потому что комиссия подписана и не должна подсаживаться после подписи. Величина `fee` хранится числом,
    /// поэтому округление не может быть пересчитано иначе у одной из сторон.
    function termsHash() external view returns (bytes32) {
        return keccak256(abi.encode(
            locker, claimer, commitHalfLocker, commitHalfClaimer,
            edPointLocker, edPointClaimer, edViewPointLocker, amount, readyBy, t1, address(this), block.chainid,
            registry, cashier, feeBps, fee, feeRecipient
        ));
    }

    /// @notice Ставка комиссии под прежним именем узла: то же, что `feeBps()`. Оставлено, чтобы нода,
    /// читающая комиссию ордера по старому имени, не расходилась с контрактом.
    function providerFeeBps() external view returns (uint16) {
        return feeBps;
    }

    /// @notice Получатель комиссии под прежним именем узла: то же, что `feeRecipient()`.
    function providerFeeRecipient() external view returns (address payable) {
        return feeRecipient;
    }

    /// @notice Состояние одним вызовом (фронту и watchtower'у): внесено, забрано, возвращено, остаток.
    function status() external view returns (bool isFunded, bool isClaimed, bool isRefunded, uint256 balance) {
        return (funded, claimed, refunded, address(this).balance);
    }
}
