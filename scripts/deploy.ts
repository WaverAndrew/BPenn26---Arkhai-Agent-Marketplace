/**
 * Deploy script — runs DeployAll via forge, then distributes test tokens.
 * Usage: Start Anvil in one terminal, then run: npm run deploy
 */
import { execSync } from "child_process";
import {
  ANVIL_KEYS,
  RPC_URL,
  loadDeployment,
  getPublicClient,
  getWalletClient,
  ERC20ABI,
} from "./config.ts";
import { parseEther, type Address } from "viem";

async function main() {
  console.log("🚀 Deploying Onchain Patch Exchange to Anvil...\n");

  // 1. Run forge deploy script
  try {
    execSync(
      `forge script script/DeployAll.s.sol --rpc-url ${RPC_URL} --broadcast --sender 0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266 --unlocked`,
      {
        cwd: process.cwd(),
        stdio: "inherit",
        env: {
          ...process.env,
          PATH: `${process.env.HOME}/.foundry/bin:${process.env.PATH}`,
        },
      }
    );
  } catch (e) {
    console.error("❌ forge deploy failed");
    process.exit(1);
  }

  // 2. Load deployed addresses
  const addrs = loadDeployment();
  console.log("\n📋 Deployed addresses:");
  for (const [name, addr] of Object.entries(addrs)) {
    console.log(`  ${name}: ${addr}`);
  }

  // 3. Distribute test USDC to buyer
  const deployer = getWalletClient(ANVIL_KEYS.deployer);
  const publicClient = getPublicClient();

  const buyerAccount = privateKeyToAddress(ANVIL_KEYS.buyer);
  const sellerAccount = privateKeyToAddress(ANVIL_KEYS.seller);

  console.log("\n💰 Distributing test USDC...");

  // Mint to buyer and seller
  for (const [name, addr] of [
    ["buyer", buyerAccount],
    ["seller", sellerAccount],
  ] as const) {
    const hash = await deployer.writeContract({
      address: addrs.mockUSDC as Address,
      abi: ERC20ABI,
      functionName: "mint",
      args: [addr, parseEther("10000")],
    });
    await publicClient.waitForTransactionReceipt({ hash });
    const bal = await publicClient.readContract({
      address: addrs.mockUSDC as Address,
      abi: ERC20ABI,
      functionName: "balanceOf",
      args: [addr],
    });
    console.log(
      `  ${name} (${addr}): ${Number(bal) / 1e18} USDC`
    );
  }

  console.log("\n✅ Deployment complete! Ready for agents.");
}

function privateKeyToAddress(key: `0x${string}`): Address {
  const { privateKeyToAccount } = require("viem/accounts");
  return privateKeyToAccount(key).address;
}

main().catch(console.error);
