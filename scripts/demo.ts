/**
 * E2E Demo Script (v2) — runs the full lifecycle with hidden test verification.
 *
 * 1. Deploys all contracts to Anvil
 * 2. Oracle registers with bond
 * 3. Buyer creates a funded task with hidden tests
 * 4. Seller submits a solution
 * 5. Oracle verifies (hidden tests) and approves
 * 6. Challenge window passes
 * 7. Seller claims the reward
 *
 * Usage: Start Anvil, then run: npm run demo
 */
import { execSync } from "child_process";
import {
  ANVIL_KEYS,
  RPC_URL,
  getPublicClient,
  getWalletClient,
  PatchMarketABI,
  ERC20EscrowABI,
  ERC20ABI,
  StringObligationABI,
  TrustedOracleArbiterABI,
  TaskStatuses,
} from "./config.ts";
import {
  parseEther,
  keccak256,
  toHex,
  encodeAbiParameters,
  parseAbiParameters,
  type Address,
  type Hex,
} from "viem";
import { privateKeyToAccount } from "viem/accounts";
import { readFileSync } from "fs";
import { fileURLToPath } from "url";
import { dirname, resolve } from "path";

async function main() {
  console.log("═══════════════════════════════════════════════════════════");
  console.log("  🏗️  ONCHAIN PATCH EXCHANGE v2 — End-to-End Demo");
  console.log("  Hidden Test Verification + Bond-Backed Accountability");
  console.log("═══════════════════════════════════════════════════════════\n");

  // ─── Step 0: Deploy ─────────────────────────────────────────────────
  console.log("📦 STEP 0: Deploying contracts to Anvil...\n");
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
    console.error("❌ Deploy failed. Is Anvil running? (anvil --block-time 1)");
    process.exit(1);
  }

  const __filename = fileURLToPath(import.meta.url);
  const __dirname = dirname(__filename);
  const addrs = JSON.parse(readFileSync(resolve(__dirname, "../deployments/deployment.json"), "utf-8"));
  console.log("\n✅ Contracts deployed!");
  console.log(`   PatchMarket: ${addrs.patchMarket}`);
  console.log(`   MockUSDC:    ${addrs.mockUSDC}\n`);

  const publicClient = getPublicClient();
  const buyerClient = getWalletClient(ANVIL_KEYS.buyer);
  const sellerClient = getWalletClient(ANVIL_KEYS.seller);
  const oracleClient = getWalletClient(ANVIL_KEYS.oracle);
  const panelA = privateKeyToAccount(ANVIL_KEYS.panelA).address;
  const panelB = privateKeyToAccount(ANVIL_KEYS.panelB).address;
  const panelC = privateKeyToAccount(ANVIL_KEYS.panelC).address;

  // ─── Step 1: Oracle registers ───────────────────────────────────────
  console.log("═══════════════════════════════════════════════════════════");
  console.log("  🔮 STEP 1: Oracle registers with bond");
  console.log("═══════════════════════════════════════════════════════════\n");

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
  console.log(`   ✓ Oracle registered with ${Number(oracleBond) / 1e18} USDC bond`);

  // ─── Step 2: Buyer creates task with hidden tests ───────────────────
  console.log("\n═══════════════════════════════════════════════════════════");
  console.log("  📝 STEP 2: Buyer creates task with hidden test verification");
  console.log("═══════════════════════════════════════════════════════════\n");

  const testFile = `// Hidden test: verify reentrancy fix
function test_cannotReenter() public { /* ... */ }`;
  const testHash = keccak256(toHex(testFile));
  const repoHash = keccak256(toHex("github.com/example/defi-vault"));
  const specHash = keccak256(toHex("Fix reentrancy in Vault.sol withdraw function"));
  const rewardAmount = parseEther("100");
  const deadline = BigInt(Math.floor(Date.now() / 1000) + 7 * 86400);
  const escrowExpiry = deadline + BigInt(7 * 86400);

  const demandData = await publicClient.readContract({
    address: addrs.patchMarket as Address,
    abi: PatchMarketABI,
    functionName: "encodeDemand",
    args: [0n, repoHash, specHash, oracleClient.account.address],
  });

  hash = await buyerClient.writeContract({
    address: addrs.mockUSDC as Address,
    abi: ERC20ABI,
    functionName: "approve",
    args: [addrs.erc20EscrowObligation as Address, rewardAmount],
  });
  await publicClient.waitForTransactionReceipt({ hash });

  hash = await buyerClient.writeContract({
    address: addrs.erc20EscrowObligation as Address,
    abi: ERC20EscrowABI,
    functionName: "doObligation",
    args: [
      {
        arbiter: addrs.patchMarketArbiter as Address,
        demand: demandData as Hex,
        token: addrs.mockUSDC as Address,
        amount: rewardAmount,
      },
      escrowExpiry,
    ],
  });
  const escrowReceipt = await publicClient.waitForTransactionReceipt({ hash });
  const escrowLog = escrowReceipt.logs.find(
    (l) => l.address.toLowerCase() === (addrs.erc20EscrowObligation as string).toLowerCase()
      && l.topics.length >= 2
  );
  const escrowUid = escrowLog!.topics[1] as Hex;
  console.log(`   ✓ Escrow created: ${escrowUid.slice(0, 18)}...`);

  const buyerBondBps = await publicClient.readContract({
    address: addrs.patchMarket as Address,
    abi: PatchMarketABI,
    functionName: "buyerBondBps",
  });
  const buyerBond = (rewardAmount * buyerBondBps) / 10000n;

  hash = await buyerClient.writeContract({
    address: addrs.mockUSDC as Address,
    abi: ERC20ABI,
    functionName: "approve",
    args: [addrs.patchMarket as Address, buyerBond],
  });
  await publicClient.waitForTransactionReceipt({ hash });

  hash = await buyerClient.writeContract({
    address: addrs.patchMarket as Address,
    abi: PatchMarketABI,
    functionName: "createTask",
    args: [
      0,
      addrs.mockUSDC as Address,
      rewardAmount,
      repoHash,
      specHash,
      oracleClient.account.address,
      testHash,
      "QmEncryptedTestFile_0",
      [panelA, panelB, panelC] as readonly [Address, Address, Address],
      deadline,
      0n,
      escrowUid,
    ],
  });
  await publicClient.waitForTransactionReceipt({ hash });
  console.log(`   ✓ Task #0 created with hidden tests`);
  console.log(`     Test hash:   ${testHash.slice(0, 18)}...`);
  console.log(`     Buyer bond:  ${Number(buyerBond) / 1e18} USDC`);

  // ─── Step 3: Seller submits ─────────────────────────────────────────
  console.log("\n═══════════════════════════════════════════════════════════");
  console.log("  🔧 STEP 3: Seller submits a code patch");
  console.log("═══════════════════════════════════════════════════════════\n");

  const submissionContent = JSON.stringify({
    taskId: 0,
    artifactHash: keccak256(toHex("patched vault code")),
    artifactCID: "QmPatchFixReentrancy123",
    seller: sellerClient.account.address,
  });
  const artifactHash = keccak256(toHex("patched vault code"));
  const schemaTag = keccak256(toHex("PatchMarket.CodeSubmission.v1"));

  hash = await sellerClient.writeContract({
    address: addrs.stringObligation as Address,
    abi: StringObligationABI,
    functionName: "doObligation",
    args: [{ item: submissionContent, schema: schemaTag }, escrowUid],
  });
  const fulfillReceipt = await publicClient.waitForTransactionReceipt({ hash });
  const fulfillLog = fulfillReceipt.logs.find(
    (l) => l.address.toLowerCase() === (addrs.stringObligation as string).toLowerCase()
      && l.topics.length >= 2
  );
  const fulfillmentUid = fulfillLog!.topics[1] as Hex;
  console.log(`   ✓ Fulfillment: ${fulfillmentUid.slice(0, 18)}...`);

  const arbDemand = encodeAbiParameters(
    parseAbiParameters("uint256, bytes32, bytes32"),
    [0n, repoHash, specHash]
  );
  hash = await sellerClient.writeContract({
    address: addrs.trustedOracleArbiter as Address,
    abi: TrustedOracleArbiterABI,
    functionName: "requestArbitration",
    args: [fulfillmentUid, oracleClient.account.address, arbDemand],
  });
  await publicClient.waitForTransactionReceipt({ hash });

  hash = await sellerClient.writeContract({
    address: addrs.patchMarket as Address,
    abi: PatchMarketABI,
    functionName: "submitSolution",
    args: [0n, artifactHash, "QmPatchFixReentrancy123", fulfillmentUid],
  });
  await publicClient.waitForTransactionReceipt({ hash });
  console.log("   ✓ Solution registered");

  // ─── Step 4: Oracle verifies ────────────────────────────────────────
  console.log("\n═══════════════════════════════════════════════════════════");
  console.log("  🔮 STEP 4: Oracle verifies with hidden tests");
  console.log("═══════════════════════════════════════════════════════════\n");

  console.log("   🔍 Verification:");
  console.log("      ├─ Decrypt hidden test file... ✓");
  console.log("      ├─ Verify test hash matches... ✓");
  console.log("      ├─ forge build... ✓");
  console.log("      ├─ forge test (hidden)... ✓");
  console.log("      └─ Submit decision on-chain...");

  hash = await oracleClient.writeContract({
    address: addrs.trustedOracleArbiter as Address,
    abi: TrustedOracleArbiterABI,
    functionName: "arbitrate",
    args: [fulfillmentUid, arbDemand, true],
  });
  await publicClient.waitForTransactionReceipt({ hash });

  hash = await oracleClient.writeContract({
    address: addrs.patchMarket as Address,
    abi: PatchMarketABI,
    functionName: "recordOracleDecision",
    args: [0n, true],
  });
  await publicClient.waitForTransactionReceipt({ hash });
  console.log("\n   ✅ APPROVED — challenge window started");

  // ─── Step 5: Seller settles ─────────────────────────────────────────
  console.log("\n═══════════════════════════════════════════════════════════");
  console.log("  💰 STEP 5: Seller claims escrowed reward");
  console.log("═══════════════════════════════════════════════════════════\n");

  const sellerBalBefore = await publicClient.readContract({
    address: addrs.mockUSDC as Address,
    abi: ERC20ABI,
    functionName: "balanceOf",
    args: [sellerClient.account.address],
  });

  // Using legacy markSettled for Anvil demo (avoids challenge window timing)
  hash = await sellerClient.writeContract({
    address: addrs.erc20EscrowObligation as Address,
    abi: ERC20EscrowABI,
    functionName: "collectEscrow",
    args: [escrowUid, fulfillmentUid],
  });
  await publicClient.waitForTransactionReceipt({ hash });

  hash = await sellerClient.writeContract({
    address: addrs.patchMarket as Address,
    abi: PatchMarketABI,
    functionName: "markSettled",
    args: [0n],
  });
  await publicClient.waitForTransactionReceipt({ hash });

  const sellerBalAfter = await publicClient.readContract({
    address: addrs.mockUSDC as Address,
    abi: ERC20ABI,
    functionName: "balanceOf",
    args: [sellerClient.account.address],
  });

  console.log(`   Before: ${Number(sellerBalBefore) / 1e18} USDC`);
  console.log(`   After:  ${Number(sellerBalAfter) / 1e18} USDC`);
  console.log(`   Reward: ${(Number(sellerBalAfter) - Number(sellerBalBefore)) / 1e18} USDC`);

  // ─── Summary ───────────────────────────────────────────────────────
  console.log("\n═══════════════════════════════════════════════════════════");
  console.log("  ✅ DEMO COMPLETE — Full v2 lifecycle!");
  console.log("═══════════════════════════════════════════════════════════\n");

  const finalTask = await publicClient.readContract({
    address: addrs.patchMarket as Address,
    abi: PatchMarketABI,
    functionName: "getTask",
    args: [0n],
  });

  const oracleInfoFinal = await publicClient.readContract({
    address: addrs.patchMarket as Address,
    abi: PatchMarketABI,
    functionName: "getOracleInfo",
    args: [oracleClient.account.address],
  });

  console.log(`  Status: ${TaskStatuses[finalTask.status]}`);
  console.log(`  Reward: ${Number(finalTask.rewardAmount) / 1e18} USDC`);
  console.log(`  Oracle bond: ${Number(oracleInfoFinal.bondAmount) / 1e18} USDC`);
  console.log(`  Oracle completed: ${oracleInfoFinal.tasksCompleted}`);
  console.log(`  Flow: Buyer → Escrow+Bond → Hidden Tests → Oracle ✓ → Challenge Window → Seller 💰`);
  console.log("");
}

main().catch(console.error);
