/**
 * Deploy script (v2) — runs DeployAll via forge, distributes test tokens,
 * and registers the oracle with bond.
 *
 * Note: execSync is used here with hardcoded commands only (no user input),
 * which is safe from command injection.
 *
 * Usage: Start Anvil in one terminal, then run: npm run deploy
 */
import { execSync } from "child_process";
import {
  ANVIL_KEYS,
  RPC_URL,
  loadDeployment,
  getPublicClient,
  getWalletClient,
  PatchMarketABI,
  ERC20ABI,
} from "./config.ts";
import { parseEther, type Address } from "viem";
import { privateKeyToAccount } from "viem/accounts";

async function main() {
  console.log("🚀 Deploying Onchain Patch Exchange v2 to Anvil...\n");

  // 1. Run forge deploy script (hardcoded command, no user input)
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
  } catch {
    console.error("❌ forge deploy failed");
    process.exit(1);
  }

  // 2. Load deployed addresses
  const addrs = loadDeployment();
  console.log("\n📋 Deployed addresses:");
  for (const [name, addr] of Object.entries(addrs)) {
    console.log(`  ${name}: ${addr}`);
  }

  // 3. Distribute test USDC
  const publicClient = getPublicClient();

  const accounts = [
    { name: "buyer", key: ANVIL_KEYS.buyer, amount: "10000" },
    { name: "seller", key: ANVIL_KEYS.seller, amount: "1000" },
    { name: "oracle", key: ANVIL_KEYS.oracle, amount: "1000" },
  ];

  console.log("\n💰 Distributing test USDC...");
  const deployer = getWalletClient(ANVIL_KEYS.deployer);

  for (const acct of accounts) {
    const addr = privateKeyToAccount(acct.key).address;
    const hash = await deployer.writeContract({
      address: addrs.mockUSDC as Address,
      abi: ERC20ABI,
      functionName: "mint",
      args: [addr, parseEther(acct.amount)],
    });
    await publicClient.waitForTransactionReceipt({ hash });
    const bal = await publicClient.readContract({
      address: addrs.mockUSDC as Address,
      abi: ERC20ABI,
      functionName: "balanceOf",
      args: [addr],
    });
    console.log(`  ${acct.name} (${addr}): ${Number(bal) / 1e18} USDC`);
  }

  // 4. Register oracle with bond
  console.log("\n🔮 Registering oracle with bond...");
  const oracleClient = getWalletClient(ANVIL_KEYS.oracle);
  const oracleBond = parseEther("100");

  let hash = await oracleClient.writeContract({
    address: addrs.mockUSDC as Address,
    abi: ERC20ABI,
    functionName: "approve",
    args: [addrs.patchMarket as Address, oracleBond],
  });
  await publicClient.waitForTransactionReceipt({ hash });

  hash = await oracleClient.writeContract({
    address: addrs.patchMarket as Address,
    abi: PatchMarketABI,
    functionName: "registerOracle",
    args: [addrs.mockUSDC as Address, oracleBond],
  });
  await publicClient.waitForTransactionReceipt({ hash });
  console.log(`  Oracle registered with ${Number(oracleBond) / 1e18} USDC bond`);

  console.log("\n✅ Deployment complete! Ready for agents.");
}

main().catch(console.error);
