/**
 * Buyer Agent
 *
 * Autonomous agent that posts funded code tasks to the marketplace.
 * - Creates escrow via Alkahest ERC20EscrowObligation
 * - Registers task in PatchMarket
 * - Monitors for settlement or expiry
 */
import {
  ANVIL_KEYS,
  loadDeployment,
  getPublicClient,
  getWalletClient,
  PatchMarketABI,
  ERC20EscrowABI,
  ERC20ABI,
  TaskTypes,
} from "../scripts/config.ts";
import {
  parseEther,
  encodeAbiParameters,
  parseAbiParameters,
  keccak256,
  toHex,
  type Address,
  type Hex,
} from "viem";

// Task specifications the buyer agent wants to post
const TASK_SPECS = [
  {
    type: 0, // BugFix
    repo: "github.com/example/defi-protocol",
    spec: "Fix reentrancy vulnerability in Vault.sol withdraw function",
    reward: "50",
  },
  {
    type: 1, // WriteTests
    repo: "github.com/example/token-bridge",
    spec: "Add Foundry fuzz tests for ERC20 bridge lock/unlock flow",
    reward: "30",
  },
  {
    type: 3, // GasOptimize
    repo: "github.com/example/nft-marketplace",
    spec: "Optimize batch mint to reduce gas by 20%+",
    reward: "75",
  },
];

async function main() {
  console.log("🤖 Buyer Agent starting...\n");

  const addrs = loadDeployment();
  const publicClient = getPublicClient();
  const buyerClient = getWalletClient(ANVIL_KEYS.buyer);
  const oracleAddr = getWalletClient(ANVIL_KEYS.oracle).account.address;

  console.log(`  Buyer: ${buyerClient.account.address}`);
  console.log(`  Oracle: ${oracleAddr}`);
  console.log(`  PatchMarket: ${addrs.patchMarket}\n`);

  // Check USDC balance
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
    const rewardAmount = parseEther(spec.reward);
    const deadline = BigInt(Math.floor(Date.now() / 1000) + 86400); // 24h

    // Get next task ID to pre-compute demand
    const nextTaskId = await publicClient.readContract({
      address: addrs.patchMarket as Address,
      abi: PatchMarketABI,
      functionName: "nextTaskId",
    });

    // 1. Encode demand using PatchMarket helper
    const demandData = await publicClient.readContract({
      address: addrs.patchMarket as Address,
      abi: PatchMarketABI,
      functionName: "encodeDemand",
      args: [nextTaskId, repoHash, specHash, oracleAddr],
    });

    // 2. Approve ERC20 escrow contract to spend tokens
    console.log(`   Approving ${spec.reward} USDC for escrow...`);
    let hash = await buyerClient.writeContract({
      address: addrs.mockUSDC as Address,
      abi: ERC20ABI,
      functionName: "approve",
      args: [addrs.erc20EscrowObligation as Address, rewardAmount],
    });
    await publicClient.waitForTransactionReceipt({ hash });

    // 3. Create escrow via Alkahest
    console.log(`   Depositing into Alkahest escrow...`);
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
    const receipt = await publicClient.waitForTransactionReceipt({ hash });

    // EscrowMade(bytes32 indexed escrow, address indexed buyer) — UID in topics[1]
    const escrowLog = receipt.logs.find(
      (l) => l.address.toLowerCase() === (addrs.erc20EscrowObligation as string).toLowerCase()
        && l.topics.length >= 2
    );
    const escrowUid = escrowLog!.topics[1] as Hex;

    console.log(`   Escrow UID: ${escrowUid}`);

    // 4. Register task in PatchMarket
    console.log(`   Registering task in marketplace...`);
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
        deadline,
        escrowUid,
      ],
    });
    await publicClient.waitForTransactionReceipt({ hash });

    console.log(`   ✅ Task #${nextTaskId} created successfully!`);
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
  console.log(
    `💰 Buyer USDC remaining: ${Number(finalBalance) / 1e18}`
  );
}

main().catch(console.error);
