// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ArrakisEscrowFactory} from "../ArrakisEscrowFactory.sol";
import {ArrakisMakerRegistry} from "../ArrakisMakerRegistry.sol";
import {ArrakisFeeVault} from "../ArrakisFeeVault.sol";

/// @dev Минимальный интерфейс чит-кодов Foundry. Объявлен здесь, а не взят из forge-std, по тому же
/// правилу, что и в тестах: у проекта ноль внешних зависимостей, включая скрипты.
interface Vm {
    function startBroadcast() external;
    function stopBroadcast() external;
    function envOr(string calldata name, bool defaultValue) external view returns (bool);
}

/// @title Деплой ArrakisSwap: фабрика эскроу и (по желанию) реестр мейкеров
///
/// ЧТО ИЗМЕНИЛОСЬ. Роутера комиссии больше нет: ставка и получатель теперь часть ПОДПИСАННЫХ условий
/// ордера (решение #76), поэтому фабрике нечем и не за чем настраиваться - она разворачивается без
/// аргументов. КАССУ ФАБРИКА НЕ ЗАВОДИТ (#103): адрес кассы приходит в САМОЙ котировке (поле `cashier`) и
/// входит в `termsHash`. Здесь разворачивается ОДНА касса ИНТЕРФЕЙСА - тот самый адрес, который интерфейс
/// называет в котировках, чтобы комиссия со всех мейкеров собиралась в одном месте.
///
/// Запуск (dry-run):
///   forge script mvp/contracts/script/Deploy.s.sol --rpc-url <rpc> --sender <адрес>
/// Реальный деплой:
///   DEPLOY_REGISTRY=true forge script mvp/contracts/script/Deploy.s.sol \
///     --rpc-url <rpc> --account testnet-deployer --sender <адрес> --broadcast
contract Deploy {
    Vm private constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    /// @return factory адрес фабрики эскроу (его прописывают фронтенд и узел)
    /// @return registry адрес реестра мейкеров; нулевой, если его не просили
    /// @return cashier адрес кассы комиссии интерфейса (её называют в условиях ордера)
    function run() external returns (address factory, address registry, address cashier) {
        bool alsoRegistry = vm.envOr("DEPLOY_REGISTRY", false);
        vm.startBroadcast();
        factory = address(new ArrakisEscrowFactory());
        // КАССА ИНТЕРФЕЙСА: одна на всех мейкеров, без владельца, счётом по получателям. Её адрес уходит
        // в котировку (поле `cashier`), а не берётся из фабрики.
        cashier = address(new ArrakisFeeVault());
        if (alsoRegistry) {
            registry = address(new ArrakisMakerRegistry());
        }
        vm.stopBroadcast();
    }
}
