/**
 * Oracle MCP tools — register, record decisions, claim timeouts.
 */
import {
  getAddrs,
  getPublicClient,
  getWalletClient,
  PatchMarketABI,
  TrustedOracleArbiterABI,
  ERC20ABI,
  okResult,
  errorResult,
  type Address,
  type Hex,
} from "../shared.ts";
import { parseEther, encodeAbiParameters, parseAbiParameters } from "viem";

export async function registerOracle(args: {
  wallet_key: string;
  bond_token: string;
  bond_amount: string;
}) {
  try {
    const addrs = getAddrs();
    const publicClient = getPublicClient();
    const oracleClient = getWalletClient(args.wallet_key as Hex);
    const bondAmount = parseEther(args.bond_amount);

    const txHashes: string[] = [];

    // 1. Approve bond token
    let hash = await oracleClient.writeContract({
      address: args.bond_token as Address,
      abi: ERC20ABI,
      functionName: "approve",
      args: [addrs.patchMarket, bondAmount],
    });
    await publicClient.waitForTransactionReceipt({ hash });
    txHashes.push(hash);

    // 2. Register
    hash = await oracleClient.writeContract({
      address: addrs.patchMarket,
      abi: PatchMarketABI,
      functionName: "registerOracle",
      args: [args.bond_token as Address, bondAmount],
    });
    await publicClient.waitForTransactionReceipt({ hash });
    txHashes.push(hash);

    return okResult({
      success: true,
      oracle: oracleClient.account.address,
      bondToken: args.bond_token,
      bondAmount: args.bond_amount,
      txHashes,
    });
  } catch (error) {
    return errorResult(error);
  }
}

export async function recordDecision(args: {
  wallet_key: string;
  task_id: number;
  approved: boolean;
}) {
  try {
    const addrs = getAddrs();
    const publicClient = getPublicClient();
    const oracleClient = getWalletClient(args.wallet_key as Hex);
    const taskId = BigInt(args.task_id);

    // Pre-check: verify task is in Submitted status
    const taskCheck = await publicClient.readContract({
      address: addrs.patchMarket,
      abi: PatchMarketABI,
      functionName: "getTask",
      args: [taskId],
    });
    if (taskCheck.status !== 1) {
      const statuses = ["Open", "Submitted", "Verified", "Rejected", "Challenged", "Settled", "Expired", "RejectedFinal"];
      return errorResult(
        `Task #${args.task_id} is in "${statuses[taskCheck.status]}" status, not "Submitted". ` +
        `Cannot record a decision on a task that hasn't been submitted yet.`
      );
    }

    const txHashes: string[] = [];

    // For approvals, must first submit to TrustedOracleArbiter
    if (args.approved) {
      const task = await publicClient.readContract({
        address: addrs.patchMarket,
        abi: PatchMarketABI,
        functionName: "getTask",
        args: [taskId],
      });

      const demandData = encodeAbiParameters(
        parseAbiParameters("uint256, bytes32, bytes32"),
        [taskId, task.repoHash, task.specHash]
      );

      const hash = await oracleClient.writeContract({
        address: addrs.trustedOracleArbiter,
        abi: TrustedOracleArbiterABI,
        functionName: "arbitrate",
        args: [task.fulfillmentUid, demandData, true],
      });
      await publicClient.waitForTransactionReceipt({ hash });
      txHashes.push(hash);
    }

    // Record decision in PatchMarket
    const hash = await oracleClient.writeContract({
      address: addrs.patchMarket,
      abi: PatchMarketABI,
      functionName: "recordOracleDecision",
      args: [taskId, args.approved],
    });
    await publicClient.waitForTransactionReceipt({ hash });
    txHashes.push(hash);

    return okResult({
      success: true,
      taskId: args.task_id,
      decision: args.approved ? "APPROVED" : "REJECTED",
      message: args.approved
        ? "Submission approved. Challenge window started."
        : "Submission rejected. Seller can challenge within the challenge window.",
      txHashes,
    });
  } catch (error) {
    return errorResult(error);
  }
}

export async function claimOracleTimeout(args: {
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
      functionName: "claimOracleTimeout",
      args: [BigInt(args.task_id)],
    });
    await publicClient.waitForTransactionReceipt({ hash });

    return okResult({
      success: true,
      taskId: args.task_id,
      message: "Oracle timeout claimed. Oracle bond slashed. Task moved to Verified with challenge window.",
      txHash: hash,
    });
  } catch (error) {
    return errorResult(error);
  }
}
