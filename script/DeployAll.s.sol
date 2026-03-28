// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import "forge-std/Script.sol";
import {IEAS} from "@eas/IEAS.sol";
import {ISchemaRegistry} from "@eas/ISchemaRegistry.sol";
import {EASDeployer} from "@test/utils/EASDeployer.sol";

// Alkahest contracts we need
import {ERC20EscrowObligation} from "@alkahest/obligations/escrow/non-tierable/ERC20EscrowObligation.sol";
import {StringObligation} from "@alkahest/obligations/StringObligation.sol";
import {TrustedOracleArbiter} from "@alkahest/arbiters/TrustedOracleArbiter.sol";

// Our contracts
import {PatchMarket} from "../src/PatchMarket.sol";
import {PatchMarketArbiter} from "../src/PatchMarketArbiter.sol";
import {MockUSDC} from "../src/MockUSDC.sol";

contract DeployAll is Script {
    function run() external {
        vm.startBroadcast();

        // 1. Deploy EAS infrastructure
        EASDeployer easDeployer = new EASDeployer();
        (IEAS eas, ISchemaRegistry schemaRegistry) = easDeployer.deployEAS();
        address easAddress = address(eas);
        address schemaRegistryAddress = address(schemaRegistry);

        console.log("EAS:", easAddress);
        console.log("SchemaRegistry:", schemaRegistryAddress);

        // 2. Deploy Alkahest primitives we need
        TrustedOracleArbiter trustedOracleArbiter = new TrustedOracleArbiter(eas);
        console.log("TrustedOracleArbiter:", address(trustedOracleArbiter));

        ERC20EscrowObligation erc20Escrow = new ERC20EscrowObligation(eas, schemaRegistry);
        console.log("ERC20EscrowObligation:", address(erc20Escrow));

        StringObligation stringObligation = new StringObligation(eas, schemaRegistry);
        console.log("StringObligation:", address(stringObligation));

        // 3. Deploy PatchMarketArbiter (wraps TrustedOracleArbiter with panel override)
        PatchMarketArbiter patchMarketArbiter = new PatchMarketArbiter(trustedOracleArbiter);
        console.log("PatchMarketArbiter:", address(patchMarketArbiter));

        // 4. Deploy MockUSDC
        MockUSDC usdc = new MockUSDC();
        console.log("MockUSDC:", address(usdc));

        // 5. Deploy PatchMarket
        PatchMarket market = new PatchMarket(
            easAddress,
            payable(address(erc20Escrow)),
            payable(address(stringObligation)),
            address(trustedOracleArbiter),
            address(patchMarketArbiter)
        );
        console.log("PatchMarket:", address(market));

        // 6. Link PatchMarketArbiter → PatchMarket (one-time init)
        patchMarketArbiter.setPatchMarket(address(market));

        // Token minting and oracle registration handled by deploy.ts

        vm.stopBroadcast();

        // Write deployment addresses to JSON
        string memory json = "deployment";
        vm.serializeAddress(json, "eas", easAddress);
        vm.serializeAddress(json, "schemaRegistry", schemaRegistryAddress);
        vm.serializeAddress(json, "trustedOracleArbiter", address(trustedOracleArbiter));
        vm.serializeAddress(json, "patchMarketArbiter", address(patchMarketArbiter));
        vm.serializeAddress(json, "erc20EscrowObligation", address(erc20Escrow));
        vm.serializeAddress(json, "stringObligation", address(stringObligation));
        vm.serializeAddress(json, "mockUSDC", address(usdc));
        string memory finalJson = vm.serializeAddress(json, "patchMarket", address(market));

        vm.writeJson(finalJson, "./deployments/deployment.json");
        console.log("\nDeployment saved to ./deployments/deployment.json");
        console.log("Deployment complete!");
    }
}
