/**
 * Seller MCP tools — submit solutions, settle, challenge rejections.
 */
import {
  getAddrs,
  getPublicClient,
  getWalletClient,
  PatchMarketABI,
  ERC20EscrowABI,
  StringObligationABI,
  TrustedOracleArbiterABI,
  ERC20ABI,
  extractUid,
  okResult,
  errorResult,
  type Address,
  type Hex,
} from "../shared.ts";
import { keccak256, toHex, encodeAbiParameters, parseAbiParameters } from "viem";

export async function submitSolution(args: {
  wallet_key: string;
  task_id: number;
  patch_content: string;
  artifact_cid: string;
}) {
  try {
    const addrs = getAddrs();
    const publicClient = getPublicClient();
    const sellerClient = getWalletClient(args.wallet_key as Hex);
    const taskId = BigInt(args.task_id);

    // Read task to get escrowUid, oracle, repoHash, specHash
    const task = await publicClient.readContract({
      address: addrs.patchMarket,
      abi: PatchMarketABI,
      functionName: "getTask",
      args: [taskId],
    });

    const artifactHash = keccak256(toHex(args.patch_content));
    const schemaTag = keccak256(toHex("PatchMarket.CodeSubmission.v1"));
    const txHashes: string[] = [];

    // 1. Create fulfillment attestation via StringObligation
    const submissionData = JSON.stringify({
      taskId: args.task_id,
      artifactHash,
      artifactCID: args.artifact_cid,
      patchContent: args.patch_content,
      seller: sellerClient.account.address,
      timestamp: Date.now(),
    });

    let hash = await sellerClient.writeContract({
      address: addrs.stringObligation,
      abi: StringObligationABI,
      functionName: "doObligation",
      args: [{ item: submissionData, schema: schemaTag }, task.escrowUid],
    });
    const fulfillReceipt = await publicClient.waitForTransactionReceipt({ hash });
    const fulfillmentUid = extractUid(fulfillReceipt, addrs.stringObligation as string);
    txHashes.push(hash);

    // 2. Request arbitration from oracle
    const demandForArbitration = encodeAbiParameters(
      parseAbiParameters("uint256, bytes32, bytes32"),
      [taskId, task.repoHash, task.specHash]
    );

    hash = await sellerClient.writeContract({
      address: addrs.trustedOracleArbiter,
      abi: TrustedOracleArbiterABI,
      functionName: "requestArbitration",
      args: [fulfillmentUid, task.oracle, demandForArbitration],
    });
    await publicClient.waitForTransactionReceipt({ hash });
    txHashes.push(hash);

    // 3. Register submission in PatchMarket
    hash = await sellerClient.writeContract({
      address: addrs.patchMarket,
      abi: PatchMarketABI,
      functionName: "submitSolution",
      args: [taskId, artifactHash, args.artifact_cid, fulfillmentUid],
    });
    await publicClient.waitForTransactionReceipt({ hash });
    txHashes.push(hash);

    return okResult({
      success: true,
      taskId: args.task_id,
      fulfillmentUid,
      artifactHash,
      artifactCID: args.artifact_cid,
      txHashes,
    });
  } catch (error) {
    return errorResult(error);
  }
}

export async function settleVerified(args: {
  wallet_key: string;
  task_id: number;
}) {
  try {
    const addrs = getAddrs();
    const publicClient = getPublicClient();
    const sellerClient = getWalletClient(args.wallet_key as Hex);
    const taskId = BigInt(args.task_id);

    const task = await publicClient.readContract({
      address: addrs.patchMarket,
      abi: PatchMarketABI,
      functionName: "getTask",
      args: [taskId],
    });

    const txHashes: string[] = [];

    // 1. Collect escrow from Alkahest
    let hash = await sellerClient.writeContract({
      address: addrs.erc20EscrowObligation,
      abi: ERC20EscrowABI,
      functionName: "collectEscrow",
      args: [task.escrowUid, task.fulfillmentUid],
    });
    await publicClient.waitForTransactionReceipt({ hash });
    txHashes.push(hash);

    // 2. Settle in PatchMarket (try v2 flow first, fall back to legacy)
    try {
      hash = await sellerClient.writeContract({
        address: addrs.patchMarket,
        abi: PatchMarketABI,
        functionName: "settleVerified",
        args: [taskId],
      });
    } catch {
      // Fallback to legacy markSettled if challenge window hasn't been set
      hash = await sellerClient.writeContract({
        address: addrs.patchMarket,
        abi: PatchMarketABI,
        functionName: "markSettled",
        args: [taskId],
      });
    }
    await publicClient.waitForTransactionReceipt({ hash });
    txHashes.push(hash);

    return okResult({
      success: true,
      taskId: args.task_id,
      rewardCollected: `${Number(task.rewardAmount) / 1e18}`,
      txHashes,
    });
  } catch (error) {
    return errorResult(error);
  }
}

export async function challengeRejection(args: {
  wallet_key: string;
  task_id: number;
}) {
  try {
    const addrs = getAddrs();
    const publicClient = getPublicClient();
    const sellerClient = getWalletClient(args.wallet_key as Hex);
    const taskId = BigInt(args.task_id);

    const task = await publicClient.readContract({
      address: addrs.patchMarket,
      abi: PatchMarketABI,
      functionName: "getTask",
      args: [taskId],
    });

    // Compute and approve challenge bond
    const challengeBondBps = await publicClient.readContract({
      address: addrs.patchMarket,
      abi: PatchMarketABI,
      functionName: "challengeBondBps",
    });
    const challengeBond = (task.rewardAmount * (challengeBondBps as bigint)) / 10000n;

    const txHashes: string[] = [];

    if (challengeBond > 0n) {
      let hash = await sellerClient.writeContract({
        address: addrs.mockUSDC,
        abi: ERC20ABI,
        functionName: "approve",
        args: [addrs.patchMarket, challengeBond],
      });
      await publicClient.waitForTransactionReceipt({ hash });
      txHashes.push(hash);
    }

    const hash = await sellerClient.writeContract({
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
      message: "Challenge initiated. Buyer must reveal test file within 1 day.",
      txHashes,
    });
  } catch (error) {
    return errorResult(error);
  }
}
