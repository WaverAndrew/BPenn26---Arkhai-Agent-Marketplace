/**
 * E2E Demo Script — runs the full lifecycle in one command.
 *
 * 1. Deploys all contracts to Anvil
 * 2. Buyer creates a funded task
 * 3. Seller submits a solution
 * 4. Oracle approves the submission
 * 5. Seller claims the reward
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
  TaskTypes,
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
import { readFileSync } from "fs";

async function main() {
  console.log("═══════════════════════════════════════════════════════════");
  console.log("  🏗️  ONCHAIN PATCH EXCHANGE — End-to-End Demo");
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

  const addrs = JSON.parse(
    readFileSync("./deployments/deployment.json", "utf-8")
  );
  console.log("\n✅ Contracts deployed!");
  console.log(`   PatchMarket: ${addrs.patchMarket}`);
  console.log(`   ERC20Escrow: ${addrs.erc20EscrowObligation}`);
  console.log(`   StringObl:   ${addrs.stringObligation}`);
  console.log(`   Oracle Arb:  ${addrs.trustedOracleArbiter}`);
  console.log(`   MockUSDC:    ${addrs.mockUSDC}\n`);

  const publicClient = getPublicClient();
  const deployerClient = getWalletClient(ANVIL_KEYS.deployer);
  const buyerClient = getWalletClient(ANVIL_KEYS.buyer);
  const sellerClient = getWalletClient(ANVIL_KEYS.seller);
  const oracleClient = getWalletClient(ANVIL_KEYS.oracle);

  // Mint test tokens
  console.log("💰 Minting 10,000 USDC to buyer...");
  let hash = await deployerClient.writeContract({
    address: addrs.mockUSDC as Address,
    abi: ERC20ABI,
    functionName: "mint",
    args: [buyerClient.account.address, parseEther("10000")],
  });
  await publicClient.waitForTransactionReceipt({ hash });

  // ─── Step 1: Buyer creates task ─────────────────────────────────────
  console.log("\n═══════════════════════════════════════════════════════════");
  console.log("  📝 STEP 1: Buyer creates a funded code task");
  console.log("═══════════════════════════════════════════════════════════\n");

  const repoHash = keccak256(toHex("github.com/example/defi-vault"));
  const specHash = keccak256(
    toHex("Fix reentrancy in Vault.sol withdraw function")
  );
  const rewardAmount = parseEther("100");
  const deadline = BigInt(Math.floor(Date.now() / 1000) + 86400);

  // Get demand encoding
  const demandData = await publicClient.readContract({
    address: addrs.patchMarket as Address,
    abi: PatchMarketABI,
    functionName: "encodeDemand",
    args: [0n, repoHash, specHash, oracleClient.account.address],
  });

  // Approve escrow
  hash = await buyerClient.writeContract({
    address: addrs.mockUSDC as Address,
    abi: ERC20ABI,
    functionName: "approve",
    args: [addrs.erc20EscrowObligation as Address, rewardAmount],
  });
  await publicClient.waitForTransactionReceipt({ hash });
  console.log("   ✓ Approved 100 USDC for escrow");

  // Create escrow
  hash = await buyerClient.writeContract({
    address: addrs.erc20EscrowObligation as Address,
    abi: ERC20EscrowABI,
    functionName: "doObligation",
    args: [
      {
        arbiter: addrs.trustedOracleArbiter as Address,
        demand: demandData as Hex,
        token: addrs.mockUSDC as Address,
        amount: rewardAmount,
      },
      deadline,
    ],
  });
  const escrowReceipt = await publicClient.waitForTransactionReceipt({ hash });
  // EscrowMade(bytes32 indexed escrow, address indexed buyer) — UID in topics[1]
  const escrowLog = escrowReceipt.logs.find(
    (l) => l.address.toLowerCase() === (addrs.erc20EscrowObligation as string).toLowerCase()
      && l.topics.length >= 2
  );
  const escrowUid = escrowLog!.topics[1] as Hex;
  console.log(`   ✓ Escrow created: ${escrowUid.slice(0, 18)}...`);

  // Register task
  hash = await buyerClient.writeContract({
    address: addrs.patchMarket as Address,
    abi: PatchMarketABI,
    functionName: "createTask",
    args: [
      0, // BugFix
      addrs.mockUSDC as Address,
      rewardAmount,
      repoHash,
      specHash,
      oracleClient.account.address,
      deadline,
      escrowUid,
    ],
  });
  await publicClient.waitForTransactionReceipt({ hash });
  console.log("   ✓ Task #0 registered in PatchMarket");

  const buyerBal = await publicClient.readContract({
    address: addrs.mockUSDC as Address,
    abi: ERC20ABI,
    functionName: "balanceOf",
    args: [buyerClient.account.address],
  });
  console.log(`   Buyer USDC: ${Number(buyerBal) / 1e18} (100 locked in escrow)`);

  // ─── Step 2: Seller submits solution ────────────────────────────────
  console.log("\n═══════════════════════════════════════════════════════════");
  console.log("  🔧 STEP 2: Seller submits a code patch");
  console.log("═══════════════════════════════════════════════════════════\n");

  const submissionContent = JSON.stringify({
    taskId: 0,
    artifactHash: keccak256(toHex("patched vault code")),
    artifactCID: "QmPatchFixReentrancy123",
    seller: sellerClient.account.address,
  });
  const artifactHash = keccak256(toHex("patched vault code"));
  const schemaTag = keccak256(toHex("PatchMarket.CodeSubmission.v1"));

  // Create fulfillment attestation
  hash = await sellerClient.writeContract({
    address: addrs.stringObligation as Address,
    abi: StringObligationABI,
    functionName: "doObligation",
    args: [{ item: submissionContent, schema: schemaTag }, escrowUid],
  });
  const fulfillReceipt = await publicClient.waitForTransactionReceipt({ hash });
  // StringObligation emits via BaseObligation._attest → EAS.attest → Attested event
  // The Attested event is on the EAS contract. We look for logs from StringObligation itself.
  const fulfillLog = fulfillReceipt.logs.find(
    (l) => l.address.toLowerCase() === (addrs.stringObligation as string).toLowerCase()
      && l.topics.length >= 2
  );
  const fulfillmentUid = fulfillLog!.topics[1] as Hex;
  console.log(`   ✓ Fulfillment attestation: ${fulfillmentUid.slice(0, 18)}...`);

  // Request arbitration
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
  console.log("   ✓ Arbitration requested from oracle");

  // Register in marketplace
  hash = await sellerClient.writeContract({
    address: addrs.patchMarket as Address,
    abi: PatchMarketABI,
    functionName: "submitSolution",
    args: [0n, artifactHash, "QmPatchFixReentrancy123", fulfillmentUid],
  });
  await publicClient.waitForTransactionReceipt({ hash });
  console.log("   ✓ Solution registered in PatchMarket");

  // ─── Step 3: Oracle verifies and approves ───────────────────────────
  console.log("\n═══════════════════════════════════════════════════════════");
  console.log("  🔮 STEP 3: Oracle verifies and approves submission");
  console.log("═══════════════════════════════════════════════════════════\n");

  console.log("   🔍 Simulating verification:");
  console.log("      ├─ forge build... ✓ (compilation passed)");
  console.log("      ├─ forge test...  ✓ (all tests pass)");
  console.log("      ├─ slither...     ✓ (no critical findings)");
  console.log("      └─ gas delta...   ✓ (within threshold)");

  hash = await oracleClient.writeContract({
    address: addrs.trustedOracleArbiter as Address,
    abi: TrustedOracleArbiterABI,
    functionName: "arbitrate",
    args: [fulfillmentUid, arbDemand, true],
  });
  await publicClient.waitForTransactionReceipt({ hash });
  console.log("\n   ✅ Oracle APPROVED the submission!");

  // ─── Step 4: Seller claims reward ───────────────────────────────────
  console.log("\n═══════════════════════════════════════════════════════════");
  console.log("  💰 STEP 4: Seller claims escrowed reward");
  console.log("═══════════════════════════════════════════════════════════\n");

  const sellerBalBefore = await publicClient.readContract({
    address: addrs.mockUSDC as Address,
    abi: ERC20ABI,
    functionName: "balanceOf",
    args: [sellerClient.account.address],
  });

  hash = await sellerClient.writeContract({
    address: addrs.erc20EscrowObligation as Address,
    abi: ERC20EscrowABI,
    functionName: "collectEscrow",
    args: [escrowUid, fulfillmentUid],
  });
  await publicClient.waitForTransactionReceipt({ hash });

  // Mark settled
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

  console.log(`   Seller balance before: ${Number(sellerBalBefore) / 1e18} USDC`);
  console.log(`   Seller balance after:  ${Number(sellerBalAfter) / 1e18} USDC`);
  console.log(`   Reward collected:      ${(Number(sellerBalAfter) - Number(sellerBalBefore)) / 1e18} USDC`);

  // ─── Summary ───────────────────────────────────────────────────────
  console.log("\n═══════════════════════════════════════════════════════════");
  console.log("  ✅ DEMO COMPLETE — Full lifecycle executed!");
  console.log("═══════════════════════════════════════════════════════════\n");

  const finalTask = await publicClient.readContract({
    address: addrs.patchMarket as Address,
    abi: PatchMarketABI,
    functionName: "getTask",
    args: [0n],
  });

  console.log(`  Task #0 Status: ${["Open", "Submitted", "Verified", "Settled", "Expired", "Rejected"][finalTask.status]}`);
  console.log(`  Buyer:  ${finalTask.buyer}`);
  console.log(`  Seller: ${finalTask.seller}`);
  console.log(`  Reward: ${Number(finalTask.rewardAmount) / 1e18} USDC`);
  console.log(`  Flow:   Buyer → Escrow → Oracle ✓ → Seller 💰`);
  console.log("");
}

main().catch(console.error);
