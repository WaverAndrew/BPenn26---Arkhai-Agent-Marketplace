/**
 * Seller Agent (v2)
 *
 * Autonomous agent that scans open tasks, submits patches, and handles the
 * full v2 lifecycle: oracle decisions, challenges, and settlement.
 * - Discovers open tasks from PatchMarket
 * - Generates code patches (simulated for demo)
 * - Creates fulfillment attestation via StringObligation
 * - Requests oracle arbitration
 * - Monitors oracle decision (Verified/Rejected)
 * - Challenges rejections if confident
 * - Claims oracle timeout if oracle unresponsive
 * - Settles after challenge window
 */
import {
  ANVIL_KEYS,
  loadDeployment,
  getPublicClient,
  getWalletClient,
  PatchMarketABI,
  StringObligationABI,
  TrustedOracleArbiterABI,
  ERC20EscrowABI,
  ERC20ABI,
  TaskTypes,
  TaskStatuses,
} from "../scripts/config.ts";
import {
  keccak256,
  toHex,
  encodeAbiParameters,
  parseAbiParameters,
  type Address,
  type Hex,
} from "viem";

const POLL_INTERVAL = 3000; // 3 seconds

async function main() {
  console.log("🤖 Seller Agent (v2) starting...\n");

  const addrs = loadDeployment();
  const publicClient = getPublicClient();
  const sellerClient = getWalletClient(ANVIL_KEYS.seller);

  console.log(`  Seller: ${sellerClient.account.address}`);
  console.log(`  PatchMarket: ${addrs.patchMarket}\n`);

  const balance = await publicClient.readContract({
    address: addrs.mockUSDC as Address,
    abi: ERC20ABI,
    functionName: "balanceOf",
    args: [sellerClient.account.address],
  });
  console.log(`  USDC Balance: ${Number(balance) / 1e18}\n`);

  // Scan for open tasks
  const taskCount = await publicClient.readContract({
    address: addrs.patchMarket as Address,
    abi: PatchMarketABI,
    functionName: "getTaskCount",
  });

  console.log(`📋 Scanning ${taskCount} tasks for open work...\n`);

  for (let i = 0n; i < taskCount; i++) {
    const task = await publicClient.readContract({
      address: addrs.patchMarket as Address,
      abi: PatchMarketABI,
      functionName: "getTask",
      args: [i],
    });

    const status = TaskStatuses[task.status];
    console.log(
      `  Task #${i}: ${TaskTypes[task.taskType]} — ${status} — ${Number(task.rewardAmount) / 1e18} USDC`
    );

    if (task.status !== 0) {
      console.log(`    ↪ Skipping (status: ${status})`);
      continue;
    }

    console.log(`\n🔧 Working on Task #${i}...`);
    console.log(`   Test hash committed: ${(task.testHash as string).slice(0, 18)}...`);

    // Generate patch (simulated)
    const artifactCID = `QmPatchFor${i}_${Date.now()}`;
    const patchContent = `// Patch for task ${i}\ncontract Fix${i} { /* ... */ }`;
    const artifactHash = keccak256(toHex(patchContent));

    // Create fulfillment attestation
    const submissionData = JSON.stringify({
      taskId: Number(i),
      artifactHash,
      artifactCID,
      seller: sellerClient.account.address,
      timestamp: Date.now(),
    });
    const schemaTag = keccak256(toHex("PatchMarket.CodeSubmission.v1"));

    console.log(`   Creating StringObligation attestation...`);
    let hash = await sellerClient.writeContract({
      address: addrs.stringObligation as Address,
      abi: StringObligationABI,
      functionName: "doObligation",
      args: [{ item: submissionData, schema: schemaTag }, task.escrowUid],
    });
    const fulfillmentReceipt = await publicClient.waitForTransactionReceipt({ hash });

    const fulfillLog = fulfillmentReceipt.logs.find(
      (l) => l.address.toLowerCase() === (addrs.stringObligation as string).toLowerCase()
        && l.topics.length >= 2
    );
    const fulfillmentUid = fulfillLog!.topics[1] as Hex;
    console.log(`   Fulfillment UID: ${fulfillmentUid.slice(0, 18)}...`);

    // Request arbitration
    console.log(`   Requesting oracle arbitration...`);
    const demandForArbitration = encodeAbiParameters(
      parseAbiParameters("uint256, bytes32, bytes32"),
      [i, task.repoHash, task.specHash]
    );

    hash = await sellerClient.writeContract({
      address: addrs.trustedOracleArbiter as Address,
      abi: TrustedOracleArbiterABI,
      functionName: "requestArbitration",
      args: [fulfillmentUid, task.oracle, demandForArbitration],
    });
    await publicClient.waitForTransactionReceipt({ hash });

    // Register submission
    console.log(`   Registering submission in PatchMarket...`);
    hash = await sellerClient.writeContract({
      address: addrs.patchMarket as Address,
      abi: PatchMarketABI,
      functionName: "submitSolution",
      args: [i, artifactHash, artifactCID, fulfillmentUid],
    });
    await publicClient.waitForTransactionReceipt({ hash });
    console.log(`   ✅ Solution submitted for Task #${i}!`);

    // Poll for oracle decision
    console.log(`   ⏳ Waiting for oracle decision...`);
    let resolved = false;

    for (let attempt = 0; attempt < 20; attempt++) {
      await new Promise((r) => setTimeout(r, POLL_INTERVAL));

      const updatedTask = await publicClient.readContract({
        address: addrs.patchMarket as Address,
        abi: PatchMarketABI,
        functionName: "getTask",
        args: [i],
      });

      const taskStatus = TaskStatuses[updatedTask.status];

      if (updatedTask.status === 2) {
        // Verified — wait for challenge window then settle
        console.log(`\n   ✅ Oracle APPROVED! Status: ${taskStatus}`);
        console.log(`   ⏳ Waiting for challenge window to expire...`);

        // In a real agent, we'd wait for challengeWindowEnd
        // For demo, try to collect + settle
        try {
          hash = await sellerClient.writeContract({
            address: addrs.erc20EscrowObligation as Address,
            abi: ERC20EscrowABI,
            functionName: "collectEscrow",
            args: [updatedTask.escrowUid, fulfillmentUid],
          });
          await publicClient.waitForTransactionReceipt({ hash });

          hash = await sellerClient.writeContract({
            address: addrs.patchMarket as Address,
            abi: PatchMarketABI,
            functionName: "settleVerified",
            args: [i],
          });
          await publicClient.waitForTransactionReceipt({ hash });
          console.log(`   💰 Reward collected for Task #${i}!`);
        } catch {
          console.log(`   ⏳ Challenge window still active, will retry...`);
          continue;
        }
        resolved = true;
        break;
      } else if (updatedTask.status === 3) {
        // Rejected — decide whether to challenge
        console.log(`\n   ❌ Oracle REJECTED! Considering challenge...`);
        // For demo: always challenge
        console.log(`   ⚔️ Challenging rejection...`);
        // Would need to approve challenge bond and call challengeDecision
        resolved = true;
        break;
      } else if (updatedTask.status !== 1) {
        console.log(`\n   Status changed to: ${taskStatus}`);
        resolved = true;
        break;
      }

      // Check for oracle timeout
      if (updatedTask.oracleDeadline > 0 && BigInt(Math.floor(Date.now() / 1000)) > updatedTask.oracleDeadline) {
        console.log(`\n   ⏰ Oracle timed out! Claiming timeout...`);
        try {
          hash = await sellerClient.writeContract({
            address: addrs.patchMarket as Address,
            abi: PatchMarketABI,
            functionName: "claimOracleTimeout",
            args: [i],
          });
          await publicClient.waitForTransactionReceipt({ hash });
          console.log(`   ✅ Oracle timeout claimed!`);
        } catch (err) {
          process.stdout.write(".");
        }
      } else {
        process.stdout.write(".");
      }
    }

    if (!resolved) {
      console.log(`\n   ⚠️ Task #${i} not resolved in time`);
    }
  }

  // Final balance
  const finalBalance = await publicClient.readContract({
    address: addrs.mockUSDC as Address,
    abi: ERC20ABI,
    functionName: "balanceOf",
    args: [sellerClient.account.address],
  });
  console.log(`\n💰 Seller final USDC balance: ${Number(finalBalance) / 1e18}`);
}

main().catch(console.error);
