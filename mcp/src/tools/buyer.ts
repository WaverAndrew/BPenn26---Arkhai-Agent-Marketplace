/**
 * Buyer MCP tools — create tasks with hidden tests, reveal test files.
 */
import {
  getAddrs,
  getPublicClient,
  getWalletClient,
  PatchMarketABI,
  ERC20EscrowABI,
  ERC20ABI,
  extractUid,
  okResult,
  errorResult,
  type Address,
  type Hex,
} from "../shared.ts";
import { parseEther, keccak256, toHex } from "viem";

export async function createTask(args: {
  wallet_key: string;
  reward_amount: string;
  task_type: number;
  repo: string;
  spec: string;
  test_file_content: string;
  oracle_address: string;
  challenge_panel: string[];
  deadline_days?: number;
}) {
  try {
    const addrs = getAddrs();
    const publicClient = getPublicClient();
    const buyerClient = getWalletClient(args.wallet_key as Hex);

    const rewardAmount = parseEther(args.reward_amount);
    const repoHash = keccak256(toHex(args.repo));
    const specHash = keccak256(toHex(args.spec));
    const testHash = keccak256(toHex(args.test_file_content));
    const deadlineDays = args.deadline_days ?? 7;
    const deadline = BigInt(Math.floor(Date.now() / 1000) + deadlineDays * 86400);
    const escrowExpiry = deadline + BigInt(7 * 86400);
    const panel = args.challenge_panel as [Address, Address, Address];

    // Read buyer bond bps
    const buyerBondBps = await publicClient.readContract({
      address: addrs.patchMarket,
      abi: PatchMarketABI,
      functionName: "buyerBondBps",
    });
    const buyerBond = (rewardAmount * (buyerBondBps as bigint)) / 10000n;

    // Get next task ID for demand encoding
    const nextTaskId = await publicClient.readContract({
      address: addrs.patchMarket,
      abi: PatchMarketABI,
      functionName: "nextTaskId",
    });

    const demandData = await publicClient.readContract({
      address: addrs.patchMarket,
      abi: PatchMarketABI,
      functionName: "encodeDemand",
      args: [nextTaskId as bigint, repoHash, specHash, args.oracle_address as Address],
    });

    const txHashes: string[] = [];

    // 1. Approve escrow
    let hash = await buyerClient.writeContract({
      address: addrs.mockUSDC,
      abi: ERC20ABI,
      functionName: "approve",
      args: [addrs.erc20EscrowObligation, rewardAmount],
    });
    await publicClient.waitForTransactionReceipt({ hash });
    txHashes.push(hash);

    // 2. Create escrow
    hash = await buyerClient.writeContract({
      address: addrs.erc20EscrowObligation,
      abi: ERC20EscrowABI,
      functionName: "doObligation",
      args: [
        {
          arbiter: addrs.patchMarketArbiter,
          demand: demandData as Hex,
          token: addrs.mockUSDC,
          amount: rewardAmount,
        },
        escrowExpiry,
      ],
    });
    const escrowReceipt = await publicClient.waitForTransactionReceipt({ hash });
    const escrowUid = extractUid(escrowReceipt, addrs.erc20EscrowObligation as string);
    txHashes.push(hash);

    // 3. Approve buyer bond
    if (buyerBond > 0n) {
      hash = await buyerClient.writeContract({
        address: addrs.mockUSDC,
        abi: ERC20ABI,
        functionName: "approve",
        args: [addrs.patchMarket, buyerBond],
      });
      await publicClient.waitForTransactionReceipt({ hash });
      txHashes.push(hash);
    }

    // 4. Register task
    hash = await buyerClient.writeContract({
      address: addrs.patchMarket,
      abi: PatchMarketABI,
      functionName: "createTask",
      args: [
        args.task_type,
        addrs.mockUSDC,
        rewardAmount,
        repoHash,
        specHash,
        args.oracle_address as Address,
        testHash,
        `QmEncrypted_${nextTaskId}`,
        panel,
        deadline,
        0n, // default challenge window
        escrowUid,
      ],
    });
    await publicClient.waitForTransactionReceipt({ hash });
    txHashes.push(hash);

    return okResult({
      success: true,
      taskId: Number(nextTaskId),
      escrowUid,
      testHash,
      buyerBond: `${Number(buyerBond) / 1e18}`,
      rewardAmount: args.reward_amount,
      deadline: new Date(Number(deadline) * 1000).toISOString(),
      txHashes,
    });
  } catch (error) {
    return errorResult(error);
  }
}

export async function revealTestFile(args: {
  wallet_key: string;
  task_id: number;
  test_file_content: string;
  public_test_cid: string;
}) {
  try {
    const addrs = getAddrs();
    const publicClient = getPublicClient();
    const buyerClient = getWalletClient(args.wallet_key as Hex);
    const testFileHash = keccak256(toHex(args.test_file_content));

    const hash = await buyerClient.writeContract({
      address: addrs.patchMarket,
      abi: PatchMarketABI,
      functionName: "revealTestFile",
      args: [BigInt(args.task_id), args.public_test_cid, testFileHash],
    });
    await publicClient.waitForTransactionReceipt({ hash });

    return okResult({
      success: true,
      taskId: args.task_id,
      testFileHash,
      publicTestCID: args.public_test_cid,
      txHash: hash,
    });
  } catch (error) {
    return errorResult(error);
  }
}
