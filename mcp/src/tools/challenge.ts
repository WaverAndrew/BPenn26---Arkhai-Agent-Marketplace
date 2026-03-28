/**
 * Challenge MCP tools — dispute resolution for both buyers and sellers.
 */
import {
  getAddrs,
  getPublicClient,
  getWalletClient,
  PatchMarketABI,
  ERC20ABI,
  okResult,
  errorResult,
  type Address,
  type Hex,
} from "../shared.ts";
import { keccak256, toHex } from "viem";

export async function challengeVerification(args: {
  wallet_key: string;
  task_id: number;
}) {
  try {
    const addrs = getAddrs();
    const publicClient = getPublicClient();
    const buyerClient = getWalletClient(args.wallet_key as Hex);
    const taskId = BigInt(args.task_id);

    const task = await publicClient.readContract({
      address: addrs.patchMarket,
      abi: PatchMarketABI,
      functionName: "getTask",
      args: [taskId],
    });

    if (task.status !== 2) {
      return errorResult(`Task #${args.task_id} is not in Verified status. Cannot challenge.`);
    }

    // Compute and approve challenge bond
    const challengeBondBps = await publicClient.readContract({
      address: addrs.patchMarket,
      abi: PatchMarketABI,
      functionName: "challengeBondBps",
    });
    const challengeBond = (task.rewardAmount * (challengeBondBps as bigint)) / 10000n;

    const txHashes: string[] = [];

    if (challengeBond > 0n) {
      let hash = await buyerClient.writeContract({
        address: addrs.mockUSDC,
        abi: ERC20ABI,
        functionName: "approve",
        args: [addrs.patchMarket, challengeBond],
      });
      await publicClient.waitForTransactionReceipt({ hash });
      txHashes.push(hash);
    }

    const hash = await buyerClient.writeContract({
      address: addrs.patchMarket,
      abi: PatchMarketABI,
      functionName: "challengeDecision",
      args: [taskId],
    });
    await publicClient.waitForTransactionReceipt({ hash });
    txHashes.push(hash);

    return okResult({
      success: true,
      taskId: args.task_id,
      challengeBond: `${Number(challengeBond) / 1e18}`,
      message: "Challenge initiated against oracle approval. You must now reveal the test file with reveal_test_file.",
      txHashes,
    });
  } catch (error) {
    return errorResult(error);
  }
}

export async function submitChallengeVote(args: {
  wallet_key: string;
  task_id: number;
  uphold_original: boolean;
}) {
  try {
    const addrs = getAddrs();
    const publicClient = getPublicClient();
    const panelClient = getWalletClient(args.wallet_key as Hex);

    const hash = await panelClient.writeContract({
      address: addrs.patchMarket,
      abi: PatchMarketABI,
      functionName: "submitChallengeVote",
      args: [BigInt(args.task_id), args.uphold_original],
    });
    await publicClient.waitForTransactionReceipt({ hash });

    return okResult({
      success: true,
      taskId: args.task_id,
      vote: args.uphold_original ? "uphold original decision" : "overturn original decision",
      voter: panelClient.account.address,
      message: "Vote recorded. Challenge resolves when 2 of 3 panel members vote.",
      txHash: hash,
    });
  } catch (error) {
    return errorResult(error);
  }
}

export async function resolveUnrevealedChallenge(args: {
  wallet_key: string;
  task_id: number;
}) {
  try {
    const addrs = getAddrs();
    const publicClient = getPublicClient();
    const callerClient = getWalletClient(args.wallet_key as Hex);

    const hash = await callerClient.writeContract({
      address: addrs.patchMarket,
      abi: PatchMarketABI,
      functionName: "resolveUnrevealedChallenge",
      args: [BigInt(args.task_id)],
    });
    await publicClient.waitForTransactionReceipt({ hash });

    return okResult({
      success: true,
      taskId: args.task_id,
      message: "Challenge resolved: buyer failed to reveal test file. Challenger wins by default.",
      txHash: hash,
    });
  } catch (error) {
    return errorResult(error);
  }
}

export async function resolveExpiredChallenge(args: {
  wallet_key: string;
  task_id: number;
}) {
  try {
    const addrs = getAddrs();
    const publicClient = getPublicClient();
    const callerClient = getWalletClient(args.wallet_key as Hex);

    const hash = await callerClient.writeContract({
      address: addrs.patchMarket,
      abi: PatchMarketABI,
      functionName: "resolveExpiredChallenge",
      args: [BigInt(args.task_id)],
    });
    await publicClient.waitForTransactionReceipt({ hash });

    return okResult({
      success: true,
      taskId: args.task_id,
      message: "Challenge resolved: panel failed to reach quorum. Challenger wins by default.",
      txHash: hash,
    });
  } catch (error) {
    return errorResult(error);
  }
}
