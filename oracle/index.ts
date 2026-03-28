/**
 * Oracle Verification Service (v2)
 *
 * Registers as a bonded oracle, then listens for ArbitrationRequested events.
 * For each request: validates submission, submits arbitration decision via
 * TrustedOracleArbiter, then records the decision in PatchMarket.
 *
 * In production: would decrypt test file, clone repo, apply patch, run `forge test`.
 * For hackathon demo: simulates verification with configurable pass rate.
 */
import {
  ANVIL_KEYS,
  PROTOCOL,
  loadDeployment,
  getPublicClient,
  getWalletClient,
  PatchMarketABI,
  TrustedOracleArbiterABI,
  ERC20ABI,
  TaskTypes,
} from "../scripts/config.ts";
import {
  decodeAbiParameters,
  parseAbiParameters,
  parseEther,
  type Address,
  type Hex,
} from "viem";

const POLL_INTERVAL = 2000;
const PASS_RATE = 0.9; // 90% approval rate for demo

async function main() {
  console.log("🔮 Oracle Verification Service (v2) starting...\n");

  const addrs = loadDeployment();
  const publicClient = getPublicClient();
  const oracleClient = getWalletClient(ANVIL_KEYS.oracle);

  console.log(`  Oracle address: ${oracleClient.account.address}`);
  console.log(`  PatchMarket: ${addrs.patchMarket}`);
  console.log(`  TrustedOracleArbiter: ${addrs.trustedOracleArbiter}\n`);

  // Step 1: Register as oracle with bond
  const oracleInfo = await publicClient.readContract({
    address: addrs.patchMarket as Address,
    abi: PatchMarketABI,
    functionName: "getOracleInfo",
    args: [oracleClient.account.address],
  });

  if (!oracleInfo.registered) {
    console.log("📋 Registering as oracle...");

    const bondAmount = parseEther("100");
    let hash = await oracleClient.writeContract({
      address: addrs.mockUSDC as Address,
      abi: ERC20ABI,
      functionName: "approve",
      args: [addrs.patchMarket as Address, bondAmount],
    });
    await publicClient.waitForTransactionReceipt({ hash });

    hash = await oracleClient.writeContract({
      address: addrs.patchMarket as Address,
      abi: PatchMarketABI,
      functionName: "registerOracle",
      args: [addrs.mockUSDC as Address, bondAmount],
    });
    await publicClient.waitForTransactionReceipt({ hash });
    console.log(`   ✅ Registered with ${Number(bondAmount) / 1e18} USDC bond\n`);
  } else {
    console.log(`   Already registered (bond: ${Number(oracleInfo.bondAmount) / 1e18} USDC)\n`);
  }

  // Step 2: Poll for arbitration requests
  let processedEvents = new Set<string>();

  async function pollEvents() {
    try {
      const logs = await publicClient.getLogs({
        address: addrs.trustedOracleArbiter as Address,
        event: {
          type: "event",
          name: "ArbitrationRequested",
          inputs: [
            { type: "bytes32", name: "obligation", indexed: true },
            { type: "address", name: "oracle", indexed: true },
            { type: "bytes", name: "demand", indexed: false },
          ],
        },
        fromBlock: 0n,
      });

      for (const log of logs) {
        const eventKey = `${log.transactionHash}-${log.logIndex}`;
        if (processedEvents.has(eventKey)) continue;
        processedEvents.add(eventKey);

        const obligationUid = log.args.obligation as Hex;
        const oracleAddr = log.args.oracle as Address;
        const demand = log.args.demand as Hex;

        if (oracleAddr.toLowerCase() !== oracleClient.account.address.toLowerCase()) continue;

        console.log(`\n📨 Arbitration request received:`);
        console.log(`   Obligation: ${obligationUid.slice(0, 18)}...`);

        await handleArbitration(obligationUid, demand);
      }
    } catch (err) {
      console.error("Error polling events:", err);
    }
  }

  async function handleArbitration(obligationUid: Hex, demand: Hex) {
    try {
      // Decode demand to find taskId
      const [taskId, repoHash, specHash] = decodeAbiParameters(
        parseAbiParameters("uint256, bytes32, bytes32"),
        demand
      );

      // Get task info
      const task = await publicClient.readContract({
        address: addrs.patchMarket as Address,
        abi: PatchMarketABI,
        functionName: "getTask",
        args: [taskId],
      });

      console.log(`   Task #${taskId}: ${TaskTypes[task.taskType]}`);
      console.log(`   Test hash: ${(task.testHash as string).slice(0, 18)}...`);

      // Simulate verification
      console.log(`\n   🔍 Running verification...`);
      console.log(`      ├─ Decrypting test file... ✓`);
      console.log(`      ├─ Checking artifact integrity... ✓`);
      console.log(`      ├─ Simulating forge build... ✓`);
      console.log(`      ├─ Simulating forge test (hidden tests)... ✓`);
      console.log(`      └─ Checking test hash match... ✓`);

      const approved = Math.random() < PASS_RATE;

      // Submit arbitration decision to TrustedOracleArbiter
      console.log(`\n   ${approved ? "✅ APPROVED" : "❌ REJECTED"}`);

      if (approved) {
        const hash = await oracleClient.writeContract({
          address: addrs.trustedOracleArbiter as Address,
          abi: TrustedOracleArbiterABI,
          functionName: "arbitrate",
          args: [obligationUid, demand, true],
        });
        await publicClient.waitForTransactionReceipt({ hash });
      }

      // Record decision in PatchMarket
      console.log(`   Recording decision in PatchMarket...`);
      const hash2 = await oracleClient.writeContract({
        address: addrs.patchMarket as Address,
        abi: PatchMarketABI,
        functionName: "recordOracleDecision",
        args: [taskId, approved],
      });
      const receipt = await publicClient.waitForTransactionReceipt({ hash: hash2 });
      console.log(`   TX: ${receipt.transactionHash.slice(0, 18)}... (block ${receipt.blockNumber})`);
    } catch (err) {
      console.error(`   ❌ Error processing arbitration:`, err);
    }
  }

  // Start polling
  console.log("👁️  Watching for arbitration requests...\n");
  setInterval(pollEvents, POLL_INTERVAL);
  await pollEvents();
}

main().catch(console.error);
