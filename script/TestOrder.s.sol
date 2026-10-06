// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ArrakisEscrow} from "../ArrakisEscrow.sol";
import {ArrakisEscrowFactory} from "../ArrakisEscrowFactory.sol";
import {OrderQuote} from "../OrderQuote.sol";

/// @dev Минимальный интерфейс чит-кодов Foundry. Объявлен здесь, а не взят из forge-std: в проекте
/// намеренно ноль внешних зависимостей, и скрипт не исключение.
interface Vm {
    function startBroadcast() external;
    function stopBroadcast() external;
    function envAddress(string calldata name) external view returns (address);
    function envBytes32(string calldata name) external view returns (bytes32);
    function envUint(string calldata name) external view returns (uint256);
}

/// @notice Тестовый ордер в тестовой сети по ВНЕШНЕЙ подписи: predict -> createOrderAndFund -> остаток.
///
/// ПОЧЕМУ ПОДПИСЬ ПРИХОДИТ СНАРУЖИ, А НЕ СЧИТАЕТСЯ ЗДЕСЬ. Котировку подписывает ключ провайдера, и
/// держать его в скрипте деплоя нельзя: подпись - отдельное действие ноды (rfq/orderQuoteV6.mjs). Скрипт
/// лишь повторяет ордер по уже подписанным полям и проверяет, что `predict` сошёлся с созданным адресом.
///
/// Переменные окружения (все обязательны, кроме FEE_RECIPIENT):
///   FACTORY, REGISTRY, PROVIDER, QUOTE_KEY, LOCKER, CLAIMER, AMOUNT_WEI, READY_BY, T1,
///   FEE_BPS, FEE_RECIPIENT, SALT, SIG_R, SIG_S, SIG_V,
///   COMMIT_HALF_LOCKER, ED_POINT_LOCKER, ED_VIEW_POINT_LOCKER
contract TestOrder {
    Vm private constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    function _quote() private view returns (OrderQuote.Quote memory q) {
        q.provider = vm.envAddress("PROVIDER");
        q.quoteKey = vm.envAddress("QUOTE_KEY");
        q.registry = vm.envAddress("REGISTRY");
        q.locker = vm.envAddress("LOCKER");
        q.claimer = vm.envAddress("CLAIMER");
        q.amount = vm.envUint("AMOUNT_WEI");
        q.readyBy = uint64(vm.envUint("READY_BY"));
        q.t1 = uint64(vm.envUint("T1"));
        q.salt = vm.envBytes32("SALT");
        q.commitHalfClaimer = vm.envBytes32("COMMIT_HALF_CLAIMER");
        q.edPointClaimer = vm.envBytes32("ED_POINT_CLAIMER");
        q.chainId = block.chainid;
        q.feeBps = vm.envUint("FEE_BPS");
        q.fee = q.amount * q.feeBps / 10000;
        q.feeRecipient = vm.envAddress("FEE_RECIPIENT");
        q.validUntil = uint64(vm.envUint("VALID_UNTIL"));
        q.nonce = vm.envUint("NONCE");
    }

    function run() external returns (address escrowAddress, address predicted) {
        ArrakisEscrowFactory factory = ArrakisEscrowFactory(vm.envAddress("FACTORY"));
        OrderQuote.Quote memory q = _quote();
        bytes32 sigR = vm.envBytes32("SIG_R");
        bytes32 sigS = vm.envBytes32("SIG_S");
        uint8 sigV = uint8(vm.envUint("SIG_V"));
        bytes32 commitHalfLocker = vm.envBytes32("COMMIT_HALF_LOCKER");
        bytes32 edPointLocker = vm.envBytes32("ED_POINT_LOCKER");
        bytes32 edViewPointLocker = vm.envBytes32("ED_VIEW_POINT_LOCKER");

        // ПОДПИСЬ ПРОВЕРЯЕТСЯ ЗДЕСЬ ЗАРАНЕЕ: адрес фабрики для домена - её же адрес, поэтому восстановление
        // до отправки говорит, что эскроу примет эту же котировку. Ошибка в поле обнаружится ДО транзакции.
        require(
            OrderQuote.recover(q, address(factory), block.chainid, sigR, sigS, sigV) == q.quoteKey,
            "the supplied signature does not recover to QUOTE_KEY for this factory"
        );

        predicted = factory.predict(q, sigR, sigS, sigV, commitHalfLocker, edPointLocker, edViewPointLocker);
        // ВЕЛИЧИНА ВЗНОСА СЛЕДУЕТ ИЗ НАПРАВЛЕНИЯ: покупка (провайдер забирает ETH) требует `amount + fee`
        // (комиссию платит пользователь-вносивший сверху), продажа (провайдер вносит) - ровно `amount`.
        bool feeOnTop = (q.claimer == q.provider);
        uint256 need = feeOnTop ? q.amount + q.fee : q.amount;

        vm.startBroadcast();
        escrowAddress = factory.createOrderAndFund{value: need}(
            q, sigR, sigS, sigV, commitHalfLocker, edPointLocker, edViewPointLocker
        );
        vm.stopBroadcast();
        require(escrowAddress == predicted, "escrow address mismatch: predict() and createOrderAndFund() disagree");
        ArrakisEscrow escrow = ArrakisEscrow(payable(escrowAddress));
        require(escrow.provider() == q.provider && escrow.quoteKey() == q.quoteKey, "the order must carry the quote's origin");
    }
}
