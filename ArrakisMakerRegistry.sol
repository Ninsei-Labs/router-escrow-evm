// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title ArrakisMakerRegistry - открытый реестр мейкеров: ответ на ОДИН вопрос - чей это ключ котировок
///
/// ЧТО ЭТО. Реестр отвечает ровно на один вопрос: «чей это ключ, которым подписана котировка», - и ответ
/// этот проверяем ЦЕПЬЮ. Личность провайдера - его EVM-адрес, а принадлежность ключа котировок доказывается
/// подписью EIP-712 от кошелька провайдера. Протокол к реестру не обращается: адреса реестров называются
/// в условиях ордера, поэтому реестров может быть сколько угодно, и любой может развернуть свой.
/// Разбор замысла - .hermes/docs/60-maker-registry-and-quotes.md (решения #76 и #77).
///
/// ЧЕГО ЗДЕСЬ НЕТ И НЕ БУДЕТ. Нет владельца, нет admin-функций, нет прокси, нет апгрейда, нет паузы,
/// нет залога, нет репутации и нет глобальной ставки. Провайдер регистрируется сам и платит газ сам.
/// Отбор мейкеров - это политика ИНТЕРФЕЙСА (список допущенных), а не реестра.
///
/// ЗАЧЕМ НУЖНО ДЕЛЕГИРОВАНИЕ. Кошелёк провайдера - вечный подписант и владелец записи, и для соло-мейкера
/// `quoteKey == provider`, то есть он не делает ничего лишнего. Делегированный ключ нужен тому, кто не
/// хочет держать средства (и главный ключ кошелька) на машине, которая круглосуточно подписывает котировки.
/// Такой ключ можно добавить (по подписи кошелька) и отозвать (только кошельком) - мгновенно.
///
/// СРОКОВ ГОДНОСТИ У КЛЮЧЕЙ НЕТ (решение владельца). Срок не покупает ничего: ущерб ограничен временем
/// жизни самой котировки (минуты), деньги двигает кошелёк, а истёкший в неудачный момент ключ - это отказ
/// торговли. Гигиена ключей - политика интерфейса, а не протокола. Отсюда: отзыв мгновенный и заменяет
/// любой срок.
contract ArrakisMakerRegistry {
    /// @notice Записи нет: `set` не вызывался (или провайдер удалился через `remove`). Провайдер и все
    /// действия над его ключами начинаются с регистрации.
    error NoRecord();
    /// @notice Ключ `key` совпадает с вызывающим: провайдер и так всегда годен, регистрировать нечего.
    /// Так соло-мейкер не тратит на это транзакцию, а лишняя запись «я - свой ключ» не появляется.
    error ProviderNeedNotRegister();
    /// @notice Нулевой адрес не может быть ключом котировок: `providerOf(address(0))` обязан быть нулём,
    /// иначе нулевой адрес «принадлежал» бы провайдеру и ломал бы чтение по умолчанию.
    error ZeroKey();
    /// @notice Провайдер уже добавил этот ключ.
    error KeyAlreadyAdded();
    /// @notice Ключ уже принадлежит другому провайдеру (или является чьей-то записью провайдера).
    /// Ключ не может принадлежать двум провайдерам: иначе `providerOf(key)` перестал бы быть функцией.
    error KeyTaken();
    /// @notice Потолок ключей у одного провайдера - `MAX_QUOTE_KEYS`. Это граница газа на обход набора.
    error TooManyKeys();
    /// @notice Подпись не сходится с кошельком провайдера: не тот подписант, не тот нонс, либо подпись
    /// сделана для другого `chainId` или другого адреса реестра.
    error BadProof();
    /// @notice Убрать ключ может только сам провайдер (`providerOf[key] == msg.sender`).
    error NotProvider();
    /// @notice Строка `endpoint` длиннее потолка.
    error EndpointTooLong();
    /// @notice Адрес - ключ котировок другого провайдера, он не может сам завести запись:
    /// тогда `providerOf[key]` был бы неоднозначен.
    error AlreadyAQuoteKey();
    /// @notice Фабрика не названа. Провайдер обязан назвать фабрику (свою или нашу), но НЕ обязан иметь
    /// свою: запись без фабрики не даёт клиенту чем проверить ордер, поэтому она отвергается (#103).
    error ZeroFactory();

    /// @notice Провайдер завёл или обновил запись. Несёт все поля, чтобы клиент собрал запись из событий.
    /// @dev `factory` - ФАБРИКА, КОТОРУЮ НАЗВАЛ ПРОВАЙДЕР (свою или нашу). Реестр её НЕ БЛАГОСЛОВЛЯЕТ и не
    /// проверяет: он лишь фиксирует, какую провайдер назвал своей. Отбор фабрик - политика интерфейса (#103).
    event ProviderSet(address indexed provider, string endpoint, bytes32 metaHash, uint32 protocolVersion, address factory);
    /// @notice Провайдер удалил запись. Перед этим на каждый его ключ эмитится `QuoteKeyRemoved`.
    event ProviderRemoved(address indexed provider);
    /// @notice Ключ котировок добавлен провайдеру.
    event QuoteKeyAdded(address indexed provider, address indexed key);
    /// @notice Ключ котировок убран (продуктивно, через `removeQuoteKey`, или при `remove`).
    event QuoteKeyRemoved(address indexed provider, address indexed key);

    /// @notice Запись провайдера. `exists` отделено от полей: пустая строка и нулевые поля - это либо
    /// «нет записи», либо «запись с пустым эндпоинтом», и различать их обязан реестр, а не клиент.
    struct Record {
        string endpoint;
        bytes32 metaHash;
        uint32 protocolVersion;
        /// @notice Фабрика, которую провайдер назвал своей. Реестр её только ЗАПИСЫВАЕТ: не благословляет,
        /// не требует уникальности и не проверяет код. Обязательности своей фабрики нет - можно назвать нашу.
        address factory;
        bool exists;
    }

    /// @notice Потолок числа ключей котировок у одного провайдера. Он же - граница газа на обход набора
    /// в `remove()`: набор не может расти, значит стоимость очистки ограничена.
    uint256 public constant MAX_QUOTE_KEYS = 8;

    /// @notice Потолок длины `endpoint` в байтах.
    /// @dev ГАЗ РЕГИСТРАЦИИ ОБЯЗАН БЫТЬ ОГРАНИЧЕН. Запись пишется одной транзакцией и потом читается КАЖДЫМ
    /// клиентом и индексором; владельца, который вычистил бы патологическую строку, у реестра нет. Строка в
    /// тысячи байт - это не «дорого для провайдера», а неограниченная память у всех, кто собирает состояние
    /// по событиям. 256 байт покрывают любой реальный эндпоинт (URL или multiaddr с запасом).
    uint256 public constant MAX_ENDPOINT_BYTES = 256;

    /// @dev Домен EIP-712. `chainId` и `verifyingContract` берутся ЖИВЫМИ при каждой проверке, а не
    /// кэшируются при развёртывании: подпись обязана отвергаться после смены сети (форк) и не годиться
    /// для другого адреса реестра, и кэш доказал бы это лишь наполовину.
    bytes32 private constant DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    /// @dev Тип сообщения подписи: провайдер делегирует КОНКРЕТНЫЙ ключ на КОНКРЕТНОМ нонсе.
    bytes32 private constant QUOTE_KEY_TYPEHASH =
        keccak256("QuoteKey(address provider,address key,uint256 nonce)");
    /// @dev Имя и версия домена - часть стандарта EIP-712; вместе с адресом реестра и цепью они дают
    /// подписи собственный домен.
    string private constant DOMAIN_NAME = "ArrakisMakerRegistry";
    string private constant DOMAIN_VERSION = "1";

    /// @notice Записи провайдеров.
    mapping(address => Record) private _records;
    /// @notice Ключи котировок провайдера (не более MAX_QUOTE_KEYS).
    mapping(address => address[]) private _keys;
    /// @notice Обратный поиск: ключ -> провайдер. Заполнен только для ДЕЛЕГИРОВАННЫХ ключей;
    /// сам провайдер в этой таблице не состоит - его подтверждает запись (см. `providerOf`).
    mapping(address => address) private _providerOf;
    /// @notice Нонс провайдера: монотонно растёт при КАЖДОМ изменении набора ключей. Он и есть защита от
    /// реплея: подпись без нонса снова добавила бы отозванный ключ (подпись-то верная), а с нонсом -
    /// после отзыва не проходит, потому что реестр сверяет подпись с ТЕКУЩИМ нонсом.
    /// Он не сбрасывается при `remove()`: иначе подписи, сделанные до удаления записи, ожили бы при
    /// повторной регистрации того же адреса.
    mapping(address => uint256) public nonce;

    /// @notice Домен EIP-712 этого реестра. Считается живым: меняется вместе с `block.chainid`.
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

    /// @notice Тело подписи на делегирование ключа. Открыто вызывающему, чтобы нода-мейкер подписывала
    /// ровно то, что проверит цепь, и не собирала домен по-своему.
    function quoteKeyDigest(address provider, address key, uint256 nonce_) public view returns (bytes32) {
        bytes32 structHash = keccak256(abi.encode(QUOTE_KEY_TYPEHASH, provider, key, nonce_));
        return keccak256(abi.encodePacked("\x19\x01", DOMAIN_SEPARATOR(), structHash));
    }

    /// @notice Чей это ключ котировок.
    /// @dev Три ответа и ни одного лишнего: для делегированного ключа - его провайдер; для адреса с
    /// записью - он сам; иначе нулевой адрес. Адрес без записи СЕБЯ НЕ ПОДТВЕРЖДАЕТ, даже если его
    /// спросить про него самого: иначе любой адрес был бы мейкером без единой транзакции.
    function providerOf(address key) public view returns (address) {
        address provider = _providerOf[key];
        if (provider != address(0)) return provider;
        if (_records[key].exists) return key;
        return address(0);
    }

    /// @notice Запись провайдера целиком. Для адреса без записи - `exists == false` и пустые поля.
    function recordOf(address provider) external view returns (Record memory) {
        return _records[provider];
    }

    /// @notice Фабрика, названная провайдером в записи. Ноль для адреса без записи. Отдельный геттер, а не
    /// разбор структуры с dynamic-строкой: клиенту нужен ОДИН адрес, и читать его он должен одним вызовом.
    function factoryOf(address provider) external view returns (address) {
        return _records[provider].factory;
    }

    /// @notice Ключи котировок провайдера списком (для страницы и индексатора).
    function keysOf(address provider) external view returns (address[] memory) {
        return _keys[provider];
    }

    /// @notice Сколько ключей у провайдера. Отдельно от `keysOf`, чтобы не тянуть массив ради длины.
    function keyCountOf(address provider) external view returns (uint256) {
        return _keys[provider].length;
    }

    /// @notice Зарегистрировать или обновить свою запись. Провайдер - вызывающий: личность непередаваема.
    /// @dev Обновление НЕ трогает набор ключей и НЕ двигает нонс: меняются только поля записи. Нонс растёт
    /// при изменении набора ключей, а не записи, иначе подпись, сделанная после `set`, гасла бы на пустом
    /// месте.
    /// @param factory фабрика, которую провайдер называет своей. Обязательна: без неё клиенту нечем
    /// проверить ордер. Реестр её НЕ благословляет и НЕ проверяет - только фиксирует названную (#103).
    function set(string calldata endpoint, bytes32 metaHash, uint32 protocolVersion, address factory) external {
        if (bytes(endpoint).length > MAX_ENDPOINT_BYTES) revert EndpointTooLong();
        if (factory == address(0)) revert ZeroFactory();
        // Адрес, который уже является ключом ЧУЖОЙ записи, не может завести свою: иначе `providerOf`
        // вернул бы для него два разных ответа в зависимости от порядка чтения.
        if (_providerOf[msg.sender] != address(0)) revert AlreadyAQuoteKey();
        _records[msg.sender] = Record({
            endpoint: endpoint,
            metaHash: metaHash,
            protocolVersion: protocolVersion,
            factory: factory,
            exists: true
        });
        emit ProviderSet(msg.sender, endpoint, metaHash, protocolVersion, factory);
    }

    /// @notice Удалить свою запись И ВСЕ СВОИ КЛЮЧИ. Мгновенно и целиком: после этого `providerOf` не
    /// отвечает ни за сам адрес, ни за его ключи, и подписать котировку от этого провайдера нечем.
    function remove() external {
        if (!_records[msg.sender].exists) revert NoRecord();
        address[] memory keys = _keys[msg.sender];
        for (uint256 i = 0; i < keys.length; i++) {
            _providerOf[keys[i]] = address(0);
            emit QuoteKeyRemoved(msg.sender, keys[i]);
        }
        delete _keys[msg.sender];
        delete _records[msg.sender];
        // Набор ключей изменился (обнулился) - нонс обязан вырасти. Именно поэтому подписи, сделанные до
        // `remove`, не оживают после повторного `set` тем же адресом.
        nonce[msg.sender] += 1;
        emit ProviderRemoved(msg.sender);
    }

    /// @notice Добавить ключ котировок. Требует подписи EIP-712 ОТ КОШЕЛЬКА ПРОВАЙДЕРА над
    /// `(chainId, адрес этого реестра, provider = msg.sender, key, nonce)`.
    /// @dev Провайдер = `msg.sender`: делегировать ключ может только сам кошелёк. Повторный вход без
    /// нонса позволял бы после отзыва ключа снова предъявить ту же подпись - поэтому подпись связана с
    /// ТЕКУЩИМ нонсом, а нонс растёт на каждое изменение набора.
    function addQuoteKey(address key, bytes calldata proof) external {
        // Провайдер и так всегда годен: регистрировать себя как свой же ключ нечего.
        if (key == msg.sender) revert ProviderNeedNotRegister();
        if (key == address(0)) revert ZeroKey();
        if (!_records[msg.sender].exists) revert NoRecord();
        if (_providerOf[key] == msg.sender) revert KeyAlreadyAdded();
        // Ключ уже занят (у другого провайдера) или сам является записью провайдера - в обоих случаях
        // ключ не может принадлежать второму владельцу.
        if (providerOf(key) != address(0)) revert KeyTaken();
        if (_keys[msg.sender].length >= MAX_QUOTE_KEYS) revert TooManyKeys();

        uint256 currentNonce = nonce[msg.sender];
        if (!_proofMatches(msg.sender, key, currentNonce, proof)) revert BadProof();

        _providerOf[key] = msg.sender;
        _keys[msg.sender].push(key);
        nonce[msg.sender] = currentNonce + 1;
        emit QuoteKeyAdded(msg.sender, key);
    }

    /// @notice Убрать ключ котировок. ТОЛЬКО ПРОВАЙДЕР (`providerOf[key] == msg.sender`), мгновенно.
    /// @dev Сам отозванный ключ этого сделать не может: `providerOf[key]` - это провайдер, а не ключ.
    /// Нонс растёт: после отзыва старая подпись на этот ключ не должна снова его добавить.
    function removeQuoteKey(address key) external {
        // Провайдер ищется ПО КЛЮЧУ, а не берётся из msg.sender, и это существенно: именно проверка ниже
        // делает отзыв доступным только владельцу. Убери её - и ключ удалялся бы из ЧУЖОГО набора, потому
        // что `_removeKey` идёт по найденному провайдеру.
        address provider = _providerOf[key];
        if (provider != msg.sender) revert NotProvider();
        _removeKey(provider, key);
        nonce[provider] += 1;
        emit QuoteKeyRemoved(provider, key);
    }

    /// @dev Убрать ключ из набора провайдера (swap-and-pop). Набор не длиннее `MAX_QUOTE_KEYS`, поэтому
    /// линейный поиск здесь дешевле любой индексации.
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

    /// @dev Проверка подписи EIP-712 через `ecrecover`. `proof` - 65 байт: r (32) || s (32) || v (1).
    /// @dev Низкий `s` (EIP-2) обязателен: иначе одну подпись можно предъявить в двух видах. Для реплея это
    /// ничего не меняет (нонс всё равно сверяется), но malleability не нужна реестру ни в каком виде.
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
        // Принимаем оба соглашения о `v` (0/1 и 27/28): нода-мейкер и кошелёк могут отдать любое.
        if (v < 27) v += 27;
        if (v != 27 && v != 28) return false;
        return ecrecover(quoteKeyDigest(provider, key, nonce_), v, r, s) == provider;
    }
}
