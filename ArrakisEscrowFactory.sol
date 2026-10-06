// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ArrakisEscrow} from "./ArrakisEscrow.sol";
import {OrderQuote} from "./OrderQuote.sol";

/// @title ArrakisEscrowFactory - создание эскроу одного ордера
/// @notice Реестра ордеров здесь нет и не будет: список собирается из событий, поэтому клиенту не нужны
/// ни наша база, ни доступ к нашим сервисам - только адрес фабрики и блок её развёртывания.
/// @dev У ФАБРИКИ НЕТ НАСТРОЕК КОМИССИИ. Раньше ставка и получатель жили в её неизменяемых полях; теперь
/// они - часть ПОДПИСАННЫХ условий ордера (решение #76), а эскроу берёт их оттуда. Потолок ставки -
/// единственная константа - держится эскроу, а не фабрикой. Реестр мейкеров - тоже параметр ОРДЕРА
/// (решение 13), фабрика его не знает: она лишь передаёт дальше то, что подписано.
/// @dev КАССУ ФАБРИКА НЕ ЗАВОДИТ. Раньше она рождалась здесь и была одна на фабрику, а фабрика на каждого
/// мейкера размазывала комиссию интерфейса по кассам ВСЕХ мейкеров: забирать приходилось из каждой (#103).
/// Теперь адрес кассы приходит в САМОЙ котировке (поле `cashier`), как адрес реестра, и входит в `termsHash`.
/// Поэтому код фабрики не зависит от её развёртывания (нет immutable-полей), и у провайдера может быть СВОЯ
/// фабрика того же кода - клиент проверяет её код (extcodehash), см. политику интерфейса.
contract ArrakisEscrowFactory {
    /// @notice Ордер создан. Все поля - чтобы сторона сверяла ордер по цепи, а не по чату.
    event OrderCreated(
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
        bytes32 salt,
        address registry,
        address provider,
        address quoteKey
    );

    error NothingToFund();
    /// @notice Вносить вправе только названный в котировке вносивший: иначе деньги внёс бы один, а роль
    /// `locker` (право вернуть, право отметить готовность) досталась бы другому.
    error NotLocker();
    /// @notice Подпись вносившего над дайджестом котировки негодна либо восстановилась не в `locker`:
    /// условия покрыты подписью провайдера и подписью вносившего, и менять их нельзя.
    error BadDepositorSignature();

    /// @notice Разделитель домена EIP-712, под которым подписываются котировки ЭТОЙ фабрики. Ответ открыт,
    /// чтобы нода и SDK сверяли домен, не собирая его по-своему; эскроу считает его тем же кодом
    /// (`OrderQuote`), беря `msg.sender` фабрики и живой `block.chainid`.
    function DOMAIN_SEPARATOR() external view returns (bytes32) {
        return OrderQuote.domainSeparator(address(this), block.chainid);
    }

    /// @dev ФУНКЦИЙ БЕЗ ДЕНЕГ ЗДЕСЬ НЕТ: вместе с `fund()` у эскроу исчез и способ наполнить пустую
    /// оболочку, поэтому `createOrder` (без денег) убран - он создавал бы оболочку, которую нечем наполнить.
    /// @notice Создать ордер И сразу внести деньги - одной транзакцией, по ПОДПИСАННОЙ котировке.
    /// @dev Зачем одна транзакция: при двух кошелёк оценивает вторую по адресу, где кода ещё нет, и верная
    /// транзакция падает по заниженному газу. `locker` берётся ИЗ КОТИРОВКИ и обязан совпасть с `msg.sender`:
    /// деньги вернёт именно тому, кто их внёс, а подпись провайдера при этом покрывает адрес вносившего.
    function createOrderAndFund(
        OrderQuote.Quote calldata quote,
        bytes32 sigR,
        bytes32 sigS,
        uint8 sigV,
        bytes32 commitHalfLocker,
        bytes32 edPointLocker,
        bytes32 edViewPointLocker
    ) external payable returns (address escrow) {
        if (msg.value == 0) revert NothingToFund();
        if (quote.locker != msg.sender) revert NotLocker();
        escrow = _create(quote, sigR, sigS, sigV, commitHalfLocker, edPointLocker, edViewPointLocker);
        emit OrderCreated(
            escrow, quote.locker, quote.claimer,
            commitHalfLocker, quote.commitHalfClaimer, edPointLocker, quote.edPointClaimer, edViewPointLocker,
            quote.amount, quote.readyBy, quote.t1, quote.salt,
            quote.registry, quote.provider, quote.quoteKey
        );
    }

    /// @notice Предсказать адрес ордера, не создавая его.
    /// @dev Состав аргументов обязан совпадать с конструктором ArrakisEscrow БАЙТ В БАЙТ: от этого зависит
    /// адрес, на который ссылаются файл восстановления и проверки. Подпись входит в init-код (её проверяет
    /// эскроу при рождении), поэтому предсказание считают по ТОЙ ЖЕ подписи, что поедет в создание.
    function predict(
        OrderQuote.Quote calldata quote,
        bytes32 sigR,
        bytes32 sigS,
        uint8 sigV,
        bytes32 commitHalfLocker,
        bytes32 edPointLocker,
        bytes32 edViewPointLocker
    ) external view returns (address) {
        bytes32 initCodeHash = keccak256(
            abi.encodePacked(
                type(ArrakisEscrow).creationCode,
                abi.encode(
                    quote, sigR, sigS, sigV,
                    commitHalfLocker, edPointLocker, edViewPointLocker
                )
            )
        );
        return address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), address(this), quote.salt, initCodeHash)))));
    }

    /// @notice Создать ордер И внести деньги, когда ВНОСЯЩИЙ восстановлен ИЗ ЕГО ПОДПИСИ над ДАЙДЖЕСТОМ
    /// КОТИРОВКИ. Транзакцию вправе отправить КТО УГОДНО (issue #97, часть A).
    /// @dev ПОЧЕМУ ДАЙДЖЕСТ КОТИРОВКИ, А НЕ ВТОРОЙ НАБОР ПОЛЕЙ: `locker` уже внутри котировки, поэтому
    /// подпись вносившего связывает ТРАНЗИТИВНО всё - условия, комиссию провайдера, адрес реестра, адрес
    /// кассы, срок и соль. Домен тот же (verifyingContract = адрес этой фабрики, живой chainId): подпись,
    /// сделанная для другой сети или другой фабрики, здесь не восстановится. `markReady` и `refund`
    /// привязаны к `locker` ПО АДРЕСУ и остаются у вносившего - этот путь их не трогает.
    /// @dev ПОВТОРНУЮ ОТПРАВКУ не нужно ловить отдельно: адрес эскроу - CREATE2 по соли из подписанной
    /// котировки, и второй CREATE2 на ту же соль отвергается EVM (адрес занят).
    function createOrderAndFundByDepositor(
        OrderQuote.Quote calldata quote,
        bytes32 sigR,
        bytes32 sigS,
        uint8 sigV,
        bytes32 depositorR,
        bytes32 depositorS,
        uint8 depositorV,
        bytes32 commitHalfLocker,
        bytes32 edPointLocker,
        bytes32 edViewPointLocker
    ) external payable returns (address escrow) {
        if (msg.value == 0) revert NothingToFund();
        address depositor = OrderQuote.recover(quote, address(this), block.chainid, depositorR, depositorS, depositorV);
        if (depositor == address(0) || depositor != quote.locker) revert BadDepositorSignature();
        escrow = _create(quote, sigR, sigS, sigV, commitHalfLocker, edPointLocker, edViewPointLocker);
        emit OrderCreated(
            escrow, quote.locker, quote.claimer,
            commitHalfLocker, quote.commitHalfClaimer, edPointLocker, quote.edPointClaimer, edViewPointLocker,
            quote.amount, quote.readyBy, quote.t1, quote.salt,
            quote.registry, quote.provider, quote.quoteKey
        );
    }

    /// @dev Общее рождение эскроу для обоих путей. Касса - внутри котировки, отдельным аргументом её нет.
    function _create(
        OrderQuote.Quote calldata quote,
        bytes32 sigR,
        bytes32 sigS,
        uint8 sigV,
        bytes32 commitHalfLocker,
        bytes32 edPointLocker,
        bytes32 edViewPointLocker
    ) private returns (address escrow) {
        escrow = address(new ArrakisEscrow{salt: quote.salt, value: msg.value}(
            quote, sigR, sigS, sigV, commitHalfLocker, edPointLocker, edViewPointLocker
        ));
    }
}
