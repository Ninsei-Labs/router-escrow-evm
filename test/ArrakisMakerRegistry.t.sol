// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ArrakisMakerRegistry} from "../ArrakisMakerRegistry.sol";

/// @dev Минимальный интерфейс чит-кодов Foundry. Объявлен здесь, а не взят из forge-std, осознанно:
/// правило «ноль зависимостей» касается и тестов - лишний submodule в репозитории не нужен.
interface Vm {
    function prank(address who) external;
    function expectRevert(bytes4 selector) external;
    /// @dev Подпись EIP-712: приватный ключ -> (v, r, s) над переданным телом. ЭТИМ проверяется, что
    /// подпись сделана от настоящего кошелька, а не «выглядит подписью».
    function sign(uint256 privateKey, bytes32 digest) external returns (uint8 v, bytes32 r, bytes32 s);
    /// @dev Адрес по приватному ключу: им кошелёк провайдера и делегированный ключ получают свои адреса.
    function addr(uint256 privateKey) external returns (address);
    /// @dev Смена chainId: подпись, сделанная для другой сети, обязана отвергаться.
    function chainId(uint256 newChainId) external;
    /// @dev Журнал событий: клиент обязан уметь собрать состояние реестра по событиям, и это проверяется.
    struct Log {
        bytes32[] topics;
        bytes data;
        address emitter;
    }
    function recordLogs() external;
    function getRecordedLogs() external returns (Log[] memory);
    /// @dev Положить код контракта по фиксированному адресу: так тело подписи проверяется на векторе,
    /// который не зависит от адреса, выданного развёртыванием в этом тесте.
    function etch(address target, bytes calldata code) external;
}

/// @dev АРРАКИС-РЕЕСТР МЕЙКЕРОВ: один вопрос - чей это ключ котировок - и ответ, проверяемый цепью.
/// Проверяются: регистрация (провайдер = msg.sender), делегирование с подписью EIP-712 от кошелька,
/// отказ подписи чужого кошелька, чужого реестра и чужой сети, НЕВОЗМОЖНОСТЬ РЕПЛЕЯ старой подписи после
/// отзыва ключа, потолок 8, запрет ключа у двух провайдеров, мгновенный отзыв только кошельком и то, что
/// утёкший ключ котировок не может ни добавить, ни убрать ключи, ни завестись провайдером.
contract ArrakisMakerRegistryTest {
    Vm private constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    uint256 private constant PROVIDER_PK = 0xA11CE;
    uint256 private constant PROVIDER2_PK = 0xB0B;
    uint256 private constant LEAKED_PK = 0xC0FFEE;
    uint256 private constant STRANGER_PK = 0xDEAD;

    /// @dev Адреса кошельков получены из приватных ключей чит-кодом: подпись обязана сходиться с адресом.
    address private PROVIDER;
    address private PROVIDER2;
    /// @dev Делегированный ключ, который «утёк»: у него есть приватный ключ, то есть подписывать он умеет.
    address private LEAKED;
    address private STRANGER;

    /// @dev Ключи котировок, которыми оперируют проверки. Разные адреса - разные ключи.
    address private constant KEY1 = address(0x1111);
    address private constant KEY2 = address(0x2222);
    address private constant KEY3 = address(0x3333);
    address private constant KEY4 = address(0x4444);
    address private constant KEY5 = address(0x5555);
    address private constant KEY6 = address(0x6666);
    address private constant KEY7 = address(0x7777);
    address private constant KEY8 = address(0x8888);
    address private constant KEY9 = address(0x9999);

    string private constant ENDPOINT = "https://maker.example/rfq";
    /// @dev ФАБРИКА, которую провайдер называет своей в записи. Реестр её НЕ проверяет - только хранит.
    address private constant FACTORY = address(0xFAB1);

    ArrakisMakerRegistry private registry;

    function setUp() public {
        PROVIDER = vm.addr(PROVIDER_PK);
        PROVIDER2 = vm.addr(PROVIDER2_PK);
        LEAKED = vm.addr(LEAKED_PK);
        STRANGER = vm.addr(STRANGER_PK);
        registry = new ArrakisMakerRegistry();
    }

    // --- вспомогательное -----------------------------------------------------------------

    function setDefault(address provider, string memory endpoint) private {
        vm.prank(provider);
        registry.set(endpoint, keccak256("meta"), 6, FACTORY);
    }

    function setDefault(address provider) private {
        setDefault(provider, ENDPOINT);
    }

    /// @dev Подпись на делегирование ключа, посчитанная над доменом КОНКРЕТНОГО реестра.
    function makeProofOn(
        ArrakisMakerRegistry reg,
        uint256 pk,
        address provider,
        address key,
        uint256 nonce_
    ) private returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, reg.quoteKeyDigest(provider, key, nonce_));
        return abi.encodePacked(r, s, v);
    }

    /// @dev Подпись над доменом реестра по умолчанию, на ТЕКУЩЕМ нонсе провайдера.
    function makeProof(uint256 pk, address provider, address key) private returns (bytes memory) {
        return makeProofOn(registry, pk, provider, key, registry.nonce(provider));
    }

    /// @dev Добавить ключ так, как это делает сама нода-мейкер: подпись кошелька на текущем нонсе.
    function addKey(address provider, uint256 pk, address key) private {
        bytes memory proof = makeProof(pk, provider, key);
        vm.prank(provider);
        registry.addQuoteKey(key, proof);
    }

    function addKeys1to7(address provider, uint256 pk) private {
        addKey(provider, pk, KEY1);
        addKey(provider, pk, KEY2);
        addKey(provider, pk, KEY3);
        addKey(provider, pk, KEY4);
        addKey(provider, pk, KEY5);
        addKey(provider, pk, KEY6);
        addKey(provider, pk, KEY7);
    }

    // --- регистрация ----------------------------------------------------------------------

    function testSetCreatesRecordAndProviderConfirmsItself() public {
        require(registry.providerOf(PROVIDER) == address(0), "before set nobody confirms anything");
        setDefault(PROVIDER);

        ArrakisMakerRegistry.Record memory r = registry.recordOf(PROVIDER);
        require(r.exists, "the record must exist");
        require(keccak256(bytes(r.endpoint)) == keccak256(bytes(ENDPOINT)), "the endpoint must be stored");
        require(r.metaHash == keccak256("meta"), "the meta hash must be stored");
        require(r.protocolVersion == 6, "the protocol version must be stored");
        require(r.factory == FACTORY, "the factory named by the provider must be stored");
        require(registry.factoryOf(PROVIDER) == FACTORY, "factoryOf must answer the named factory");

        // ПРОВАЙДЕР ПОДТВЕРЖДАЕТ СЕБЯ ЗАПИСЬЮ, а адрес без записи - нет.
        require(registry.providerOf(PROVIDER) == PROVIDER, "a registered provider confirms itself");
        require(registry.providerOf(STRANGER) == address(0), "an address without a record confirms nothing");
        require(registry.providerOf(address(0)) == address(0), "the zero address confirms nothing");
        require(registry.keyCountOf(PROVIDER) == 0, "a fresh record carries no keys");
        require(registry.nonce(PROVIDER) == 0, "registration alone does not move the nonce");
    }

    /// @dev ФАБРИКА ОБЯЗАТЕЛЬНА, и пустой адрес отвергается: без неё клиенту нечем проверить код фабрики,
    /// а "обязательности СВОЕЙ фабрики нет" значит лишь, что можно назвать НАШУ - но назвать надо (#103).
    function testZeroFactoryIsRejectedAndFactoryIsRecorded() public {
        require(registry.factoryOf(STRANGER) == address(0), "an address without a record names no factory");

        vm.prank(PROVIDER);
        vm.expectRevert(ArrakisMakerRegistry.ZeroFactory.selector);
        registry.set(ENDPOINT, keccak256("meta"), 6, address(0));
        require(!registry.recordOf(PROVIDER).exists, "a rejected set must leave no record");

        // НАША фабрика как выбор провайдера: реестр её принимает, не отличая от чужой.
        address ours = address(0x0A11CE);
        vm.prank(PROVIDER);
        registry.set(ENDPOINT, keccak256("meta"), 6, ours);
        require(registry.factoryOf(PROVIDER) == ours, "the factory is read back");
        require(registry.recordOf(PROVIDER).factory == ours, "and it is part of the record");
    }

    function testSetUpdatesRecordWithoutTouchingKeysOrNonce() public {
        setDefault(PROVIDER);
        addKey(PROVIDER, PROVIDER_PK, KEY1);
        require(registry.nonce(PROVIDER) == 1, "adding a key moves the nonce");

        setDefault(PROVIDER, "https://maker.example/v2");
        ArrakisMakerRegistry.Record memory r = registry.recordOf(PROVIDER);
        require(keccak256(bytes(r.endpoint)) == keccak256(bytes("https://maker.example/v2")), "the endpoint updates");
        require(r.protocolVersion == 6, "the record fields update together");
        require(registry.providerOf(KEY1) == PROVIDER, "an update must keep the keys");
        require(registry.keyCountOf(PROVIDER) == 1, "the key count must survive an update");
        require(registry.nonce(PROVIDER) == 1, "an update does not change the key set, so the nonce stays");
    }

    /// @dev ПОТОЛОК ДЛИНЫ ЭНДПОИНТА. Он существует, чтобы газ регистрации был ограничен: запись читает
    /// каждый клиент, а владельца, который вычистил бы патологическую строку, у реестра нет.
    function testEndpointLengthIsCappedAt256Bytes() public {
        bytes memory exactly = new bytes(256);
        bytes memory over = new bytes(257);

        vm.prank(PROVIDER);
        registry.set(string(exactly), bytes32(0), 0, FACTORY);
        require(registry.recordOf(PROVIDER).exists, "exactly at the cap must be accepted");

        vm.prank(PROVIDER);
        vm.expectRevert(ArrakisMakerRegistry.EndpointTooLong.selector);
        registry.set(string(over), bytes32(0), 0, FACTORY);
        require(registry.recordOf(PROVIDER).exists, "a rejected update must not erase the record");
    }

    // --- делегирование (happy path) -------------------------------------------------------

    function testAddQuoteKeyHappyPath() public {
        setDefault(PROVIDER);
        addKey(PROVIDER, PROVIDER_PK, KEY1);

        require(registry.providerOf(KEY1) == PROVIDER, "the key must resolve to its provider");
        require(registry.providerOf(PROVIDER) == PROVIDER, "the provider still confirms itself");
        require(registry.keyCountOf(PROVIDER) == 1, "exactly one key");
        address[] memory keys = registry.keysOf(PROVIDER);
        require(keys.length == 1 && keys[0] == KEY1, "the key list must carry the key");
        require(registry.nonce(PROVIDER) == 1, "the nonce must move on every key-set change");
        require(registry.recordOf(PROVIDER).exists, "the record is untouched by delegation");
    }

    function testCapIsEightAndTheNinthKeyIsRejected() public {
        setDefault(PROVIDER);
        addKeys1to7(PROVIDER, PROVIDER_PK);
        addKey(PROVIDER, PROVIDER_PK, KEY8);
        require(registry.keyCountOf(PROVIDER) == 8, "eight keys must be accepted");
        require(registry.nonce(PROVIDER) == 8, "eight additions, eight nonce steps");

        bytes memory proof = makeProof(PROVIDER_PK, PROVIDER, KEY9);
        vm.prank(PROVIDER);
        vm.expectRevert(ArrakisMakerRegistry.TooManyKeys.selector);
        registry.addQuoteKey(KEY9, proof);
        require(registry.providerOf(KEY9) == address(0), "the ninth key must not land");
        require(registry.keyCountOf(PROVIDER) == 8, "the cap holds");

        // Отзыв освобождает место: потолок - это граница набора, а не счётчик за всю жизнь.
        vm.prank(PROVIDER);
        registry.removeQuoteKey(KEY1);
        addKey(PROVIDER, PROVIDER_PK, KEY9);
        require(registry.providerOf(KEY9) == PROVIDER, "after revocation a new key fits again");
    }

    function testProviderCannotRegisterItselfAsItsOwnKey() public {
        setDefault(PROVIDER);
        // Провайдер и так всегда годен: регистрировать себя как свой же ключ нечего.
        vm.prank(PROVIDER);
        vm.expectRevert(ArrakisMakerRegistry.ProviderNeedNotRegister.selector);
        registry.addQuoteKey(PROVIDER, "");
    }

    function testAddQuoteKeyRequiresARecord() public {
        vm.prank(STRANGER);
        vm.expectRevert(ArrakisMakerRegistry.NoRecord.selector);
        registry.addQuoteKey(KEY1, "");
        require(registry.providerOf(KEY1) == address(0), "no record means no delegation");
    }

    function testRepeatAddIsRefused() public {
        setDefault(PROVIDER);
        addKey(PROVIDER, PROVIDER_PK, KEY1);
        bytes memory proof = makeProof(PROVIDER_PK, PROVIDER, KEY1);
        vm.prank(PROVIDER);
        vm.expectRevert(ArrakisMakerRegistry.KeyAlreadyAdded.selector);
        registry.addQuoteKey(KEY1, proof);
    }

    function testKeyOwnedByAnotherProviderIsRefused() public {
        setDefault(PROVIDER);
        setDefault(PROVIDER2);
        addKey(PROVIDER, PROVIDER_PK, KEY1);

        bytes memory proof = makeProof(PROVIDER2_PK, PROVIDER2, KEY1);
        vm.prank(PROVIDER2);
        vm.expectRevert(ArrakisMakerRegistry.KeyTaken.selector);
        registry.addQuoteKey(KEY1, proof);
        require(registry.providerOf(KEY1) == PROVIDER, "the first owner keeps the key");
    }

    /// @dev Зарегистрированный провайдер - сам себе мейкер, и ключом другого провайдера он быть не может:
    /// иначе `providerOf` давал бы для одного адреса два разных ответа.
    function testRegisteredProviderCannotBecomeAKey() public {
        setDefault(PROVIDER);
        setDefault(PROVIDER2);
        bytes memory proof = makeProof(PROVIDER2_PK, PROVIDER2, PROVIDER);
        vm.prank(PROVIDER2);
        vm.expectRevert(ArrakisMakerRegistry.KeyTaken.selector);
        registry.addQuoteKey(PROVIDER, proof);
    }

    /// @dev И обратное: делегированный ключ не может сам завести запись провайдера.
    function testDelegatedKeyCannotRegisterAsProvider() public {
        setDefault(PROVIDER);
        addKey(PROVIDER, PROVIDER_PK, KEY1);
        vm.prank(KEY1);
        vm.expectRevert(ArrakisMakerRegistry.AlreadyAQuoteKey.selector);
        registry.set("https://rogue.example", bytes32(0), 0, FACTORY);
    }

    // --- подпись: чужой кошелёк, чужой реестр, чужая сеть, старый нонс ---------------------

    function testProofFromAnotherWalletIsRefused() public {
        setDefault(PROVIDER);
        // Подпись сделана, но ДРУГИМ кошельком: цепь сверяет подписанта с провайдером.
        bytes memory proof = makeProof(STRANGER_PK, PROVIDER, KEY1);
        vm.prank(PROVIDER);
        vm.expectRevert(ArrakisMakerRegistry.BadProof.selector);
        registry.addQuoteKey(KEY1, proof);
        require(registry.providerOf(KEY1) == address(0), "a foreign signature must not delegate");
    }

    /// @dev Подпись, сделанная для ДРУГОГО адреса реестра: `verifyingContract` входит в домен, поэтому
    /// подпись одного реестра не годится в другом.
    function testProofForAnotherRegistryIsRefused() public {
        setDefault(PROVIDER);
        ArrakisMakerRegistry other = new ArrakisMakerRegistry();
        bytes memory proof = makeProofOn(other, PROVIDER_PK, PROVIDER, KEY1, registry.nonce(PROVIDER));
        vm.prank(PROVIDER);
        vm.expectRevert(ArrakisMakerRegistry.BadProof.selector);
        registry.addQuoteKey(KEY1, proof);
    }

    /// @dev Подпись, сделанная ДЛЯ ДРУГОЙ СЕТИ: `chainId` живой, а не кэш, поэтому смена сети обесценивает
    /// подпись - в том числе при форке.
    function testProofForAnotherChainIdIsRefused() public {
        setDefault(PROVIDER);
        vm.chainId(11155111); // sepolia
        bytes memory proof = makeProof(PROVIDER_PK, PROVIDER, KEY1);
        vm.chainId(42161);    // arbitrum one
        vm.prank(PROVIDER);
        vm.expectRevert(ArrakisMakerRegistry.BadProof.selector);
        registry.addQuoteKey(KEY1, proof);
    }

    function testProofWithAStaleNonceIsRefused() public {
        setDefault(PROVIDER);
        addKey(PROVIDER, PROVIDER_PK, KEY1); // nonce -> 1
        // Подпись на KEY2 сделана под нонс 0, но он уже израсходован.
        bytes memory proof = makeProofOn(registry, PROVIDER_PK, PROVIDER, KEY2, 0);
        vm.prank(PROVIDER);
        vm.expectRevert(ArrakisMakerRegistry.BadProof.selector);
        registry.addQuoteKey(KEY2, proof);
    }

    /// @dev ГЛАВНАЯ ПРОВЕРКА ПРОТИВ РЕПЛЕЯ. Ключ добавлен подписью на нонсе 0, затем отозван. ТА ЖЕ
    /// подпись предъявляется снова - и обязана отвергаться, иначе отзыв ключа ничего не значил бы: ключ
    /// вернулся бы в набор той самой подписью, которую уже один раз использовали. Держится это на нонсе,
    /// который растёт на каждое изменение набора, и на сверке подписи с ТЕКУЩИМ нонсом.
    function testOldProofCannotReplayAfterKeyRevocation() public {
        setDefault(PROVIDER);
        bytes memory proof = makeProofOn(registry, PROVIDER_PK, PROVIDER, KEY1, 0);

        vm.prank(PROVIDER);
        registry.addQuoteKey(KEY1, proof);
        require(registry.providerOf(KEY1) == PROVIDER, "the key is delegated");
        require(registry.nonce(PROVIDER) == 1, "the nonce moved past the used proof");

        vm.prank(PROVIDER);
        registry.removeQuoteKey(KEY1);
        require(registry.providerOf(KEY1) == address(0), "the revoked key stops confirming");
        require(registry.nonce(PROVIDER) == 2, "revocation moves the nonce too");

        // Реплей: та же самая подпись. Нонс 0 больше не текущий - добавить ключ нельзя.
        vm.prank(PROVIDER);
        vm.expectRevert(ArrakisMakerRegistry.BadProof.selector);
        registry.addQuoteKey(KEY1, proof);
        require(registry.providerOf(KEY1) == address(0), "the replay must not resurrect the key");
        require(registry.keyCountOf(PROVIDER) == 0, "the key set stays empty");
    }

    function testProofShapeIsChecked() public {
        setDefault(PROVIDER);
        vm.prank(PROVIDER);
        vm.expectRevert(ArrakisMakerRegistry.BadProof.selector);
        registry.addQuoteKey(KEY1, "0x1234"); // не 65 байт
        vm.prank(PROVIDER);
        vm.expectRevert(ArrakisMakerRegistry.BadProof.selector);
        registry.addQuoteKey(KEY1, "");
    }

    // --- отзыв и границы прав -------------------------------------------------------------

    function testOnlyProviderCanRevokeKey() public {
        setDefault(PROVIDER);
        setDefault(PROVIDER2);
        addKey(PROVIDER, PROVIDER_PK, KEY1);

        // Посторонний (в том числе другой провайдер) отозвать чужой ключ не может.
        vm.prank(STRANGER);
        vm.expectRevert(ArrakisMakerRegistry.NotProvider.selector);
        registry.removeQuoteKey(KEY1);
        vm.prank(PROVIDER2);
        vm.expectRevert(ArrakisMakerRegistry.NotProvider.selector);
        registry.removeQuoteKey(KEY1);
        require(registry.providerOf(KEY1) == PROVIDER, "nobody but the owner may revoke");

        // Сам ключ котировок - тоже не провайдер, отозвать себя он не может.
        vm.prank(KEY1);
        vm.expectRevert(ArrakisMakerRegistry.NotProvider.selector);
        registry.removeQuoteKey(KEY1);

        // Несуществующий ключ и свой же адрес как ключ - тоже отказ.
        vm.prank(PROVIDER);
        vm.expectRevert(ArrakisMakerRegistry.NotProvider.selector);
        registry.removeQuoteKey(PROVIDER);

        // А сам провайдер - может, мгновенно.
        vm.prank(PROVIDER);
        registry.removeQuoteKey(KEY1);
        require(registry.providerOf(KEY1) == address(0), "the owner revokes");
    }

    /// @dev УТЁКШИЙ КЛЮЧ КОТИРОВОК НЕ МОЖЕТ НИЧЕГО. У него есть приватный ключ, то есть подписывать он
    /// умеет, - но провайдером он не является, а ключом уже является. Ни добавить, ни убрать, ни завести
    /// свою запись он не может.
    function testLeakedQuoteKeyCannotAddOrRemoveAnything() public {
        setDefault(PROVIDER);
        addKey(PROVIDER, PROVIDER_PK, LEAKED);
        require(registry.providerOf(LEAKED) == PROVIDER, "the leaked key is delegated to the provider");

        // Добавить другой ключ: подпись-то он сделать может, но записи у него нет.
        bytes memory proof = makeProof(LEAKED_PK, LEAKED, KEY2);
        vm.prank(LEAKED);
        vm.expectRevert(ArrakisMakerRegistry.NoRecord.selector);
        registry.addQuoteKey(KEY2, proof);
        require(registry.providerOf(KEY2) == address(0), "a leaked key adds nothing");

        // Добавить себя как ключ: он и есть ключ, а не провайдер.
        vm.prank(LEAKED);
        vm.expectRevert(ArrakisMakerRegistry.ProviderNeedNotRegister.selector);
        registry.addQuoteKey(LEAKED, "");

        // Убрать чужой ключ и себя - он не провайдер.
        addKey(PROVIDER, PROVIDER_PK, KEY2);
        vm.prank(LEAKED);
        vm.expectRevert(ArrakisMakerRegistry.NotProvider.selector);
        registry.removeQuoteKey(KEY2);
        vm.prank(LEAKED);
        vm.expectRevert(ArrakisMakerRegistry.NotProvider.selector);
        registry.removeQuoteKey(LEAKED);
        require(registry.providerOf(KEY2) == PROVIDER, "the provider keeps its keys");

        // Удалить запись провайдера - у него нет своей записи.
        vm.prank(LEAKED);
        vm.expectRevert(ArrakisMakerRegistry.NoRecord.selector);
        registry.remove();
        require(registry.providerOf(LEAKED) == PROVIDER, "the provider record survives a leaked key");
    }

    function testRevocationIsImmediate() public {
        setDefault(PROVIDER);
        addKey(PROVIDER, PROVIDER_PK, KEY1);
        require(registry.providerOf(KEY1) == PROVIDER, "the key works");
        // Никаких задержек и двух шагов: отзыв действует в той же транзакции.
        vm.prank(PROVIDER);
        registry.removeQuoteKey(KEY1);
        require(registry.providerOf(KEY1) == address(0), "revocation takes effect at once");
        require(registry.keyCountOf(PROVIDER) == 0, "the key set is empty at once");
    }

    function testRemoveClearsKeysAndZeroesProviderOf() public {
        setDefault(PROVIDER);
        addKey(PROVIDER, PROVIDER_PK, KEY1);
        addKey(PROVIDER, PROVIDER_PK, KEY2);
        require(registry.providerOf(KEY1) == PROVIDER && registry.providerOf(KEY2) == PROVIDER, "both keys delegated");

        vm.prank(PROVIDER);
        registry.remove();

        require(registry.providerOf(PROVIDER) == address(0), "the provider stops confirming itself");
        require(registry.providerOf(KEY1) == address(0), "the first key is released");
        require(registry.providerOf(KEY2) == address(0), "the second key is released");
        require(registry.keyCountOf(PROVIDER) == 0, "the key list is gone");
        require(registry.keysOf(PROVIDER).length == 0, "the key list is empty");
        require(!registry.recordOf(PROVIDER).exists, "the record is gone");
        require(registry.recordOf(PROVIDER).metaHash == bytes32(0), "the record fields are cleared");
        require(bytes(registry.recordOf(PROVIDER).endpoint).length == 0, "the endpoint is cleared");
    }

    function testRemoveWithoutRecordReverts() public {
        vm.prank(STRANGER);
        vm.expectRevert(ArrakisMakerRegistry.NoRecord.selector);
        registry.remove();
    }

    /// @dev НОНС РАСТЁТ МОНОТОННО НА КАЖДОЕ ИЗМЕНЕНИЕ НАБОРА и не сбрасывается ни отзывом, ни удалением
    /// записи: иначе подписи, сделанные до удаления, ожили бы при повторной регистрации того же адреса.
    function testNonceGrowsMonotonicallyAcrossChanges() public {
        setDefault(PROVIDER);
        require(registry.nonce(PROVIDER) == 0, "a fresh record starts at zero");
        addKey(PROVIDER, PROVIDER_PK, KEY1);
        require(registry.nonce(PROVIDER) == 1, "add");
        addKey(PROVIDER, PROVIDER_PK, KEY2);
        require(registry.nonce(PROVIDER) == 2, "add");
        vm.prank(PROVIDER);
        registry.removeQuoteKey(KEY1);
        require(registry.nonce(PROVIDER) == 3, "revoke");
        addKey(PROVIDER, PROVIDER_PK, KEY1);
        require(registry.nonce(PROVIDER) == 4, "re-add on a fresh nonce");
        vm.prank(PROVIDER);
        registry.remove();
        require(registry.nonce(PROVIDER) == 5, "remove");
        setDefault(PROVIDER);
        require(registry.nonce(PROVIDER) == 5, "re-registration does not reset the nonce");
        addKey(PROVIDER, PROVIDER_PK, KEY1);
        require(registry.nonce(PROVIDER) == 6, "and the next add continues from where it was");
    }

    // --- формат подписи: независимый вектор -----------------------------------------------

    /// @dev ВЕКТОР EIP-712, ПОСЧИТАННЫЙ НЕЗАВИСИМО - не этим контрактом и не этим тестом, а отдельной
    /// реализацией на keccak256 (см. отчёт о прогоне). Контракт обязан выдавать ровно это тело подписи.
    /// Смысл: все прочие проверки подписи самосогласованы (подписываем и сверяем одной и той же формулой),
    /// и ошибка в кодировании домена или тела осталась бы незамеченной - а нода этапа 1 подписала бы одно,
    /// тогда как цепь спросила бы другое. Вектор закрывает именно этот разрыв.
    /// Вход вектора: chainId 42161, verifyingContract 0x1111..1111, provider 0x..0A11, key 0x..0B0B, nonce 7.
    function testQuoteKeyDigestMatchesIndependentEip712Vector() public {
        address fixedRegistry = address(0x1111111111111111111111111111111111111111);
        vm.etch(fixedRegistry, type(ArrakisMakerRegistry).runtimeCode);
        vm.chainId(42161);

        bytes32 expected = 0x339993fd894551369cb3f6c7f7cb020c485d81b97ad686e16546379bbe693c17;
        bytes32 got = ArrakisMakerRegistry(fixedRegistry).quoteKeyDigest(
            address(uint160(0xA11)),
            address(uint160(0xB0B)),
            7
        );
        require(got == expected, "the digest must match the independently computed EIP-712 vector");

        // Контроль: другой nonce даёт другое тело - вектор не «подходит ко всему».
        bytes32 other = ArrakisMakerRegistry(fixedRegistry).quoteKeyDigest(
            address(uint160(0xA11)),
            address(uint160(0xB0B)),
            8
        );
        require(other != expected, "the nonce must change the digest");
    }

    // --- события --------------------------------------------------------------------------

    /// @dev КЛИЕНТ ОБЯЗАН СОБРАТЬ СОСТОЯНИЕ ПО СОБЫТИЯМ. Последовательность, которую он увидит, обязана
    /// быть полной: у каждой смены записи, набора и провайдера есть своё событие.
    function testEventsAllowStateRebuild() public {
        bytes32 setTopic = keccak256("ProviderSet(address,string,bytes32,uint32,address)");
        bytes32 addTopic = keccak256("QuoteKeyAdded(address,address)");
        bytes32 removeKeyTopic = keccak256("QuoteKeyRemoved(address,address)");
        bytes32 removeProviderTopic = keccak256("ProviderRemoved(address)");

        vm.recordLogs();
        setDefault(PROVIDER);                    // 1 ProviderSet
        addKey(PROVIDER, PROVIDER_PK, KEY1);     // 2 QuoteKeyAdded
        vm.prank(PROVIDER);
        registry.removeQuoteKey(KEY1);           // 3 QuoteKeyRemoved
        setDefault(PROVIDER);                    // 4 ProviderSet
        addKey(PROVIDER, PROVIDER_PK, KEY1);     // 5 QuoteKeyAdded
        vm.prank(PROVIDER);
        registry.remove();                       // 6 QuoteKeyRemoved + 7 ProviderRemoved

        Vm.Log[] memory logs = vm.getRecordedLogs();
        require(logs.length == 7, "one event per change, no more, no less");

        require(logs[0].topics[0] == setTopic && logs[0].topics[1] == bytes32(uint256(uint160(PROVIDER))),
            "ProviderSet must name the provider");
        // ФАБРИКА ЕДЕТ В ДАННЫХ СОБЫТИЯ: клиент собирает запись из событий, и поле factory обязано быть видно.
        bytes memory setData = logs[0].data;
        address eventFactory;
        assembly { eventFactory := mload(add(add(setData, 0x20), 0x60)) }
        require(eventFactory == FACTORY, "ProviderSet must carry the named factory");
        require(logs[1].topics[0] == addTopic, "QuoteKeyAdded");
        require(logs[1].topics[1] == bytes32(uint256(uint160(PROVIDER))), "QuoteKeyAdded: provider");
        require(logs[1].topics[2] == bytes32(uint256(uint160(KEY1))), "QuoteKeyAdded: key");
        require(logs[2].topics[0] == removeKeyTopic, "QuoteKeyRemoved");
        require(logs[2].topics[2] == bytes32(uint256(uint160(KEY1))), "QuoteKeyRemoved: key");
        require(logs[3].topics[0] == setTopic, "the second ProviderSet");
        require(logs[4].topics[0] == addTopic, "the second QuoteKeyAdded");
        require(logs[5].topics[0] == removeKeyTopic, "remove() releases each key");
        require(logs[5].topics[2] == bytes32(uint256(uint160(KEY1))), "remove(): the released key");
        require(logs[6].topics[0] == removeProviderTopic, "ProviderRemoved last");
        require(logs[6].topics[1] == bytes32(uint256(uint160(PROVIDER))), "ProviderRemoved: provider");
    }

    // --- формат подписи: высокое s (EIP-2) и соглашение о v ------------------------------

    /// @dev ОТКАЗ ПО ВЫСОКОМУ `s` (EIP-2). У подписи ECDSA есть зеркальный двойник - (r, n - s, другой `v`),
    /// и он проверяется ТЕМ ЖЕ кошельком. Пока низкое `s` не требуется, реестр принял бы одну подпись в двух
    /// видах (malleability). Здесь предъявляется именно двойник: он ВОССТАНАВЛИВАЕТСЯ в кошелёк провайдера
    /// (то есть при снятой охране прошёл бы), но обязан быть отвергнут - снятие строки `s <= n/2` краснит
    /// эту пробу. Проверка смотрит и на отказ, и на то, что ключ не лёг.
    function testHighSProofIsRefusedEvenThoughItRecovers() public {
        setDefault(PROVIDER);
        bytes32 digest = registry.quoteKeyDigest(PROVIDER, KEY1, registry.nonce(PROVIDER));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(PROVIDER_PK, digest);
        uint256 n = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;
        uint256 flip = n - uint256(s);
        require(flip > n / 2, "the twin must carry a high s");
        bytes32 sHigh = bytes32(flip);
        uint8 vFlip = v == 27 ? 28 : 27;
        bytes memory proof = abi.encodePacked(r, sHigh, vFlip);

        vm.prank(PROVIDER);
        vm.expectRevert(ArrakisMakerRegistry.BadProof.selector);
        registry.addQuoteKey(KEY1, proof);
        require(registry.providerOf(KEY1) == address(0), "a high-s twin must not delegate");
        require(registry.keyCountOf(PROVIDER) == 0, "the key set must stay empty");
    }

    /// @dev СОГЛАШЕНИЕ О `v`. Кошелёк или нода могут отдать `v` как сырой recovery id 0/1, а не 27/28:
    /// реестр обязан нормализовать его и принять подпись. Проба предъявляет подпись ИМЕННО в виде 0/1;
    /// снятие строки нормализации отправит её в отказ `v != 27 && v != 28`, и проба покраснеет.
    function testProofWithVInZeroOneConventionIsAccepted() public {
        setDefault(PROVIDER);
        bytes32 digest = registry.quoteKeyDigest(PROVIDER, KEY1, registry.nonce(PROVIDER));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(PROVIDER_PK, digest);
        require(v == 27 || v == 28, "vm.sign returns a canonical v");
        uint8 vRaw = v - 27; // 0 или 1: сырой recovery id
        bytes memory proof = abi.encodePacked(r, s, vRaw);

        vm.prank(PROVIDER);
        registry.addQuoteKey(KEY1, proof);
        require(registry.providerOf(KEY1) == PROVIDER, "a v in {0,1} must be normalised and accepted");
        require(registry.keyCountOf(PROVIDER) == 1, "the key must land");
        require(registry.nonce(PROVIDER) == 1, "adding the key moves the nonce");
    }

}
