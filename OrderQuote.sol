// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title OrderQuote - формат подписанной котировки ордера (EIP-712), проверяемый ЦЕПЬЮ
///
/// ЧТО ЭТО И ЗАЧЕМ ОТДЕЛЬНЫМ ФАЙЛОМ. Котировку под ордер подписывает провайдер (кошельком или
/// делегированным ключом), а эскроу при рождении ордера обязан удостовериться, что подпись сделана
/// ИМЕННО тем ключом, который принадлежит заявленному провайдеру. Формат подписи - часть протокола, и
/// он ОДИН: тот же набор полей, тот же домен, тот же порядок вычисляются нодой и SDK
/// (rfq/lib/quoteEip712Spec.mjs, sdk/src/quoteEip712Spec.mjs, версия 6). Здесь тот же формат
/// записан на Solidity, потому что проверяет его ЦЕПЬ, а не библиотека.
///
/// ПОЧЕМУ ФОРМАТ ВЫНЕСЕН ИЗ ЭСКРОУ. Дайджест нужен ДВУМ местам: самому эскроу (проверка при рождении) и
/// проверкам (сверка с независимым вектором, посчитанным viem). Внутренняя функция эскроу была бы
/// недоступна ни проверке, ни будущему SDK на Solidity, а второй копии формулы быть не должно.
///
/// ЧТО СВЯЗАНО ДОГОВОРОМ, А НЕ ПАМЯТЬЮ. Домен EIP-712 (chainId + адрес фабрики), адрес провайдера,
/// адрес ключа котировок, адрес реестра, условия ордера (вносивший, забирающий, сумма, сроки, соль,
/// обязательство и точка забирающего), комиссия (ставка, величина в wei, получатель), срок годности
/// котировки и нонс.
///
/// ПОДПИСЬ НА ПРОВОДЕ - 65 байт r || s || v, v в {27, 28}; эскроу получает её ТРЕМЯ СЛОВАМИ (r, s, v), а не
/// bytes: статические аргументы не тянут за собой смещение в abi-кодировании init-кода, поэтому адрес
/// ордера (CREATE2) остаётся функцией от одних условий и подписи.
library OrderQuote {
    /// @notice Подписанный набор. Поля и их типы - часть протокола: перестановка даёт ДРУГОЙ дайджест, и
    /// все выданные котировки разом перестают проверяться.
    struct Quote {
        address provider;
        address quoteKey;
        address registry;
        /// @notice Касса комиссии: адрес, названный в ПОДПИСАННЫХ условиях ордера. Приходит в ордер/котировку
        /// так же, как адрес реестра, и входит в `termsHash`. Фабрика кассу больше НЕ заводит: иначе комиссия
        /// интерфейса размазывалась бы по кассам всех мейкеров (решение #103).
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
    }

    /// @dev Тип домена EIP-712. Это ПРОТОКОЛ: он обязан совпадать с типом в спеке ноды байт в байт.
    bytes32 internal constant DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    /// @dev Тип сообщения. Порядок полей - как в ORDER_QUOTE_FIELDS спеки ноды, без пробелов после запятых.
    bytes32 internal constant ORDER_QUOTE_TYPEHASH =
        keccak256(
            "OrderQuote(address provider,address quoteKey,address registry,address cashier,address locker,address claimer,"
            "uint256 amount,uint64 readyBy,uint64 t1,bytes32 salt,bytes32 commitHalfClaimer,bytes32 edPointClaimer,"
            "uint256 chainId,uint256 feeBps,uint256 fee,address feeRecipient,uint64 validUntil,uint256 nonce)"
        );
    /// @dev Имя и версия домена - часть протокола котировок v6.
    string internal constant DOMAIN_NAME = "ArrakisEscrowFactory";
    string internal constant DOMAIN_VERSION = "1";

    /// @dev Половина порядка кривой secp256k1: подписи с s выше считаются НЕКАНОНИЧЕСКИМИ. Запрет высокого
    /// s убирает malleability, то есть единственность подписи на пару (ключ, дайджест). Это важно ещё и
    /// потому, что от БАЙТ подписи зависит адрес ордера: две формы одной подписи дали бы два адреса.
    uint256 private constant SECP256K1N_DIV_2 =
        0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0;

    /// @notice Разделитель домена. chainId и verifyingContract - живые: подпись, сделанная для другой сети
    /// или другого контракта, даёт другой дайджест и не восстанавливается.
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

    /// @notice Хеш тела подписи: keccak256(abi.encode(...)) от типа и полей - форма EIP-712.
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
                quote.nonce
            )
        );
    }

    /// @notice Дайджест, который подписывает кошелёк. Меняется здесь - меняется восстановленный адрес.
    function digest(Quote memory quote, address verifyingContract, uint256 chainId) internal pure returns (bytes32) {
        return keccak256(
            abi.encodePacked("\x19\x01", domainSeparator(verifyingContract, chainId), structHash(quote))
        );
    }

    /// @notice Кто подписал котировку. Ноль означает «подпись негодна»: не та форма, высокое s, либо
    /// восстановление дало нулевой адрес. Отказ обязан быть назван вызывающим, а не молча принят.
    function recover(
        Quote memory quote,
        address verifyingContract,
        uint256 chainId,
        bytes32 r,
        bytes32 s,
        uint8 v
    ) internal pure returns (address) {
        // Принимаем оба соглашения о v (0/1 и 27/28): кошелёк и библиотека могут отдать любое.
        if (v < 27) v += 27;
        if (v != 27 && v != 28) return address(0);
        if (uint256(s) > SECP256K1N_DIV_2) return address(0);
        if (r == bytes32(0) || s == bytes32(0)) return address(0);
        return ecrecover(digest(quote, verifyingContract, chainId), v, r, s);
    }
}
