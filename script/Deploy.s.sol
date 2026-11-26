// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script} from "forge-std/Script.sol";
import {PricePool} from "../src/PricePool.sol";
import {QuoteBook} from "../src/QuoteBook.sol";
import {QuoteGuardReactive} from "../src/QuoteGuardReactive.sol";

abstract contract TestnetDeployment is Script {
    error WrongChain(uint256 expected, uint256 actual);
    error MissingReactiveService();
    error MissingCallbackProxy();

    function config() internal view returns (string memory) {
        return vm.readFile(string.concat(vm.projectRoot(), "/config/chains.json"));
    }

    function requireChain(string memory json, string memory key) internal view {
        uint256 expected = vm.parseJsonUint(json, key);
        if (block.chainid != expected) revert WrongChain(expected, block.chainid);
    }
}

contract DeployPricePool is TestnetDeployment {
    function run() external returns (PricePool pool) {
        requireChain(config(), ".destinations.baseSepolia.chainId");
        address updater = vm.envAddress("PRICE_UPDATER_ADDRESS");
        vm.startBroadcast(vm.envUint("DEPLOYER_PRIVATE_KEY"));
        pool = new PricePool(updater);
        vm.stopBroadcast();
    }
}

contract DeployQuoteBook is TestnetDeployment {
    function run() external returns (QuoteBook book) {
        string memory json = config();
        requireChain(json, ".destinations.unichainSepolia.chainId");
        address proxy = vm.parseJsonAddress(json, ".destinations.unichainSepolia.callbackProxy");
        if (proxy.code.length == 0) revert MissingCallbackProxy();
        vm.startBroadcast(vm.envUint("DEPLOYER_PRIVATE_KEY"));
        book = new QuoteBook{value: vm.envOr("BOOK_INITIAL_WEI", uint256(0))}(proxy);
        vm.stopBroadcast();
    }
}

contract DeployQuoteGuard is TestnetDeployment {
    function run() external returns (QuoteGuardReactive guard, address billingService) {
        string memory json = config();
        requireChain(json, ".reactive.chainId");
        address service = vm.parseJsonAddress(json, ".reactive.defaultService");
        if (service.code.length == 0) revert MissingReactiveService();
        address pool = vm.envAddress("PRICE_POOL_ADDRESS");
        address book = vm.envAddress("QUOTE_BOOK_ADDRESS");
        vm.startBroadcast(vm.envUint("DEPLOYER_PRIVATE_KEY"));
        guard = new QuoteGuardReactive{value: vm.envOr("REACTIVE_INITIAL_WEI", uint256(0))}(pool, book);
        vm.stopBroadcast();
        if (guard.isReactiveVm()) revert MissingReactiveService();
        billingService = guard.billingService();
    }
}

interface DebtPayer {
    function coverDebt() external;
}

abstract contract FundContract is TestnetDeployment {
    error MissingTarget();
    error FundingFailed();

    function fund(string memory targetVariable, string memory amountVariable) internal {
        address target = vm.envAddress(targetVariable);
        if (target.code.length == 0) revert MissingTarget();
        uint256 amount = vm.envUint(amountVariable);
        vm.startBroadcast(vm.envUint("DEPLOYER_PRIVATE_KEY"));
        if (amount != 0) {
            (bool sent,) = target.call{value: amount}("");
            if (!sent) revert FundingFailed();
        }
        DebtPayer(target).coverDebt();
        vm.stopBroadcast();
    }
}

contract FundQuoteGuard is FundContract {
    function run() external {
        requireChain(config(), ".reactive.chainId");
        fund("REACTIVE_ADDRESS", "REACTIVE_TOPUP_WEI");
    }
}

contract FundQuoteBook is FundContract {
    function run() external {
        requireChain(config(), ".destinations.unichainSepolia.chainId");
        fund("QUOTE_BOOK_ADDRESS", "BOOK_TOPUP_WEI");
    }
}
