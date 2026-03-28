/**
 * Buyer Agent (v2)
 *
 * Autonomous agent that posts funded code tasks with hidden test verification.
 * - Computes testHash from test file content
 * - Creates escrow via Alkahest ERC20EscrowObligation
 * - Deposits buyer bond into PatchMarket
 * - Registers task with hidden tests and challenge panel
 * - Monitors for settlement, challenges, or expiry
 */
import {
  ANVIL_KEYS,
  PROTOCOL,
  loadDeployment,
  getPublicClient,
  getWalletClient,
  PatchMarketABI,
  ERC20EscrowABI,
  ERC20ABI,
  TaskTypes,
  TaskStatuses,
} from "../scripts/config.ts";
import {
  parseEther,
  keccak256,
  toHex,
  type Address,
  type Hex,
} from "viem";
import { privateKeyToAccount } from "viem/accounts";

// Task specifications with hidden test files
const TASK_SPECS = [
  {
    type: 0, // BugFix
    repo: "github.com/example/defi-protocol",
    spec: "Fix reentrancy vulnerability in Vault.sol withdraw function",
    reward: "50",
    testFile: `// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;
import "forge-std/Test.sol";
contract VaultReentrancyTest is Test {
    function test_cannotReenter() public { /* hidden test logic */ }
    function test_withdrawUpdatesState() public { /* hidden test logic */ }
}`,
  },
  {
    type: 1, // WriteTests
    repo: "github.com/example/token-bridge",
    spec: "Add Foundry fuzz tests for ERC20 bridge lock/unlock flow",
    reward: "30",
    testFile: `// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;
import "forge-std/Test.sol";
contract BridgeFuzzTest is Test {
    function test_fuzz_lockUnlock(uint256 amount) public { /* hidden */ }
}`,
  },
];

async function main() {
  console.log("🤖 Buyer Agent (v2) starting...\n");

  const addrs = loadDeployment();
  const publicClient = getPublicClient();
  const buyerClient = getWalletClient(ANVIL_KEYS.buyer);
  const oracleAddr = privateKeyToAccount(ANVIL_KEYS.oracle).address;
  const panelA = privateKeyToAccount(ANVIL_KEYS.panelA).address;
  const panelB = privateKeyToAccount(ANVIL_KEYS.panelB).address;
  const panelC = privateKeyToAccount(ANVIL_KEYS.panelC).address;

  console.log(`  Buyer:  ${buyerClient.account.address}`);
  console.log(`  Oracle: ${oracleAddr}`);
  console.log(`  Panel:  [${panelA}, ${panelB}, ${panelC}]`);
  console.log(`  PatchMarket: ${addrs.patchMarket}\n`);

  const balance = await publicClient.readContract({
    address: addrs.mockUSDC as Address,
    abi: ERC20ABI,
    functionName: "balanceOf",
    args: [buyerClient.account.address],
  });
  console.log(`  USDC Balance: ${Number(balance) / 1e18}\n`);

  for (const spec of TASK_SPECS) {
    console.log(`\n📝 Creating task: ${spec.spec.substring(0, 60)}...`);
    console.log(`   Type: ${TaskTypes[spec.type]}, Reward: ${spec.reward} USDC`);

    const repoHash = keccak256(toHex(spec.repo));
    const specHash = keccak256(toHex(spec.spec));
    const testHash = keccak256(toHex(spec.testFile));
    const rewardAmount = parseEther(spec.reward);
    const deadline = BigInt(Math.floor(Date.now() / 1000) + 7 * 86400); // 7 days
    const escrowExpiry = deadline + BigInt(7 * 86400); // +7 days buffer

    // Compute buyer bond
    const buyerBondBps = await publicClient.readContract({
      address: addrs.patchMarket as Address,
      abi: PatchMarketABI,
      functionName: "buyerBondBps",
    });
    const buyerBond = (rewardAmount * buyerBondBps) / 10000n;

    const nextTaskId = await publicClient.readContract({
      address: addrs.patchMarket as Address,
      abi: PatchMarketABI,
      functionName: "nextTaskId",
    });

    const demandData = await publicClient.readContract({
      address: addrs.patchMarket as Address,
      abi: PatchMarketABI,
      functionName: "encodeDemand",
      args: [nextTaskId, repoHash, specHash, oracleAddr],
    });

    // 1. Approve + create escrow
    console.log(`   Approving ${spec.reward} USDC for escrow...`);
    let hash = await buyerClient.writeContract({
      address: addrs.mockUSDC as Address,
      abi: ERC20ABI,
      functionName: "approve",
      args: [addrs.erc20EscrowObligation as Address, rewardAmount],
    });
    await publicClient.waitForTransactionReceipt({ hash });

    console.log(`   Depositing into Alkahest escrow...`);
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
    const receipt = await publicClient.waitForTransactionReceipt({ hash });

    const escrowLog = receipt.logs.find(
      (l) => l.address.toLowerCase() === (addrs.erc20EscrowObligation as string).toLowerCase()
        && l.topics.length >= 2
    );
    const escrowUid = escrowLog!.topics[1] as Hex;
    console.log(`   Escrow UID: ${escrowUid.slice(0, 18)}...`);

    // 2. Approve buyer bond for PatchMarket
    console.log(`   Approving ${Number(buyerBond) / 1e18} USDC buyer bond...`);
    hash = await buyerClient.writeContract({
      address: addrs.mockUSDC as Address,
      abi: ERC20ABI,
      functionName: "approve",
      args: [addrs.patchMarket as Address, buyerBond],
    });
    await publicClient.waitForTransactionReceipt({ hash });

    // 3. Register task with hidden tests
    console.log(`   Registering task with hidden tests...`);
    console.log(`   Test hash: ${testHash.slice(0, 18)}...`);
    hash = await buyerClient.writeContract({
      address: addrs.patchMarket as Address,
      abi: PatchMarketABI,
      functionName: "createTask",
      args: [
        spec.type,
        addrs.mockUSDC as Address,
        rewardAmount,
        repoHash,
        specHash,
        oracleAddr,
        testHash,
        `QmEncrypted_${nextTaskId}`, // encrypted test CID (simulated)
        [panelA, panelB, panelC] as readonly [Address, Address, Address],
        deadline,
        0n, // use default challenge window
        escrowUid,
      ],
    });
    await publicClient.waitForTransactionReceipt({ hash });

    console.log(`   ✅ Task #${nextTaskId} created with hidden test verification!`);
    console.log(`      Buyer bond: ${Number(buyerBond) / 1e18} USDC`);
  }

  // Summary
  const taskCount = await publicClient.readContract({
    address: addrs.patchMarket as Address,
    abi: PatchMarketABI,
    functionName: "getTaskCount",
  });
  console.log(`\n📊 Total tasks in marketplace: ${taskCount}`);

  const finalBalance = await publicClient.readContract({
    address: addrs.mockUSDC as Address,
    abi: ERC20ABI,
    functionName: "balanceOf",
    args: [buyerClient.account.address],
  });
  console.log(`💰 Buyer USDC remaining: ${Number(finalBalance) / 1e18}`);
}

main().catch(console.error);
