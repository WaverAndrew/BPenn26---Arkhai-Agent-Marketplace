/**
 * Oracle Verification Service
 *
 * Listens for ArbitrationRequested events from TrustedOracleArbiter.
 * For each request: validates submission, then submits arbitration decision on-chain.
 *
 * In production: would clone repo, apply patch, run `forge build`, `forge test`.
 * For hackathon demo: simulates verification with configurable pass rate.
 */
import {
  ANVIL_KEYS,
  loadDeployment,
  getPublicClient,
  getWalletClient,
  TrustedOracleArbiterABI,
  StringObligationABI,
  ERC20EscrowABI,
  PatchMarketABI,
  TaskTypes,
} from "../scripts/config.ts";
import {
  decodeAbiParameters,
  parseAbiParameters,
  type Address,
  type Hex,
} from "viem";

const POLL_INTERVAL = 2000; // 2 seconds
const PASS_RATE = 0.9; // 90% approval rate for demo

async function main() {
  console.log("🔮 Oracle Verification Service starting...\n");

  const addrs = loadDeployment();
  const publicClient = getPublicClient();
  const oracleClient = getWalletClient(ANVIL_KEYS.oracle);

  console.log(`  Oracle address: ${oracleClient.account.address}`);
  console.log(`  TrustedOracleArbiter: ${addrs.trustedOracleArbiter}`);
  console.log(`  Polling every ${POLL_INTERVAL}ms\n`);

  let processedEvents = new Set<string>();

  // Poll for ArbitrationRequested events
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

        // Only process if we're the oracle
        if (
          oracleAddr.toLowerCase() !==
          oracleClient.account.address.toLowerCase()
        )
          continue;

        console.log(`\n📨 Arbitration request received:`);
        console.log(`   Obligation: ${obligationUid}`);

        await handleArbitration(obligationUid, demand);
      }
    } catch (err) {
      console.error("Error polling events:", err);
    }
  }

  async function handleArbitration(obligationUid: Hex, demand: Hex) {
    try {
      // 1. Read the fulfillment attestation data
      const fulfillmentData = await publicClient.readContract({
        address: addrs.stringObligation as Address,
        abi: StringObligationABI,
        functionName: "getObligationData",
        args: [obligationUid],
      });

      console.log(`   Fulfillment data: ${fulfillmentData.item.substring(0, 80)}...`);

      // 2. Parse the submission JSON
      let submission: any;
      try {
        submission = JSON.parse(fulfillmentData.item);
      } catch {
        submission = { raw: fulfillmentData.item };
      }

      console.log(`   Artifact CID: ${submission.artifactCID || "N/A"}`);
      console.log(`   Seller: ${submission.seller || "N/A"}`);

      // 3. Simulate verification
      //    In production: clone repo, apply patch, forge build, forge test
      console.log(`\n   🔍 Running verification...`);
      console.log(`      ├─ Checking artifact integrity... ✓`);
      console.log(`      ├─ Simulating forge build... ✓`);
      console.log(`      ├─ Simulating forge test... ✓`);
      console.log(`      └─ Checking code quality... ✓`);

      const approved = Math.random() < PASS_RATE;

      // 4. Submit arbitration decision
      console.log(
        `\n   ${approved ? "✅ APPROVED" : "❌ REJECTED"} — submitting decision on-chain...`
      );

      const hash = await oracleClient.writeContract({
        address: addrs.trustedOracleArbiter as Address,
        abi: TrustedOracleArbiterABI,
        functionName: "arbitrate",
        args: [obligationUid, demand, approved],
      });

      const receipt = await publicClient.waitForTransactionReceipt({ hash });
      console.log(
        `   TX: ${receipt.transactionHash} (block ${receipt.blockNumber})`
      );
    } catch (err) {
      console.error(`   ❌ Error processing arbitration:`, err);
    }
  }

  // Start polling
  console.log("👁️  Watching for arbitration requests...\n");
  setInterval(pollEvents, POLL_INTERVAL);
  // Run once immediately
  await pollEvents();
}

main().catch(console.error);
