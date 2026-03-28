/**
 * Read-only MCP tools — no wallet needed.
 */
import {
  getAddrs,
  getPublicClient,
  PatchMarketABI,
  StringObligationABI,
  formatTask,
  formatOracleInfo,
  okResult,
  errorResult,
  type Address,
} from "../shared.ts";

export async function listOpenTasks(args: { limit?: number; offset?: number }) {
  try {
    const addrs = getAddrs();
    const client = getPublicClient();
    const limit = args.limit ?? 50;
    const offset = args.offset ?? 0;

    const taskCount = await client.readContract({
      address: addrs.patchMarket,
      abi: PatchMarketABI,
      functionName: "getTaskCount",
    });

    const total = Number(taskCount);
    const openTasks: any[] = [];

    for (let i = offset; i < total && openTasks.length < limit; i++) {
      const task = await client.readContract({
        address: addrs.patchMarket,
        abi: PatchMarketABI,
        functionName: "getTask",
        args: [BigInt(i)],
      });

      if (task.status === 0) {
        openTasks.push(formatTask(task, i));
      }
    }

    return okResult({
      totalTasks: total,
      openTasks: openTasks.length,
      note: "Task IDs are zero-indexed. Use the taskId field when calling other tools.",
      tasks: openTasks,
    });
  } catch (error) {
    return errorResult(error);
  }
}

export async function getTaskDetails(args: { task_id: number }) {
  try {
    const addrs = getAddrs();
    const client = getPublicClient();
    const taskId = BigInt(args.task_id);

    // Validate task exists
    const taskCount = await client.readContract({
      address: addrs.patchMarket,
      abi: PatchMarketABI,
      functionName: "getTaskCount",
    });
    if (taskId >= (taskCount as bigint)) {
      return errorResult(`Task #${args.task_id} does not exist. Valid range: 0 to ${Number(taskCount as bigint) - 1}`);
    }

    const task = await client.readContract({
      address: addrs.patchMarket,
      abi: PatchMarketABI,
      functionName: "getTask",
      args: [taskId],
    });

    const submission = await client.readContract({
      address: addrs.patchMarket,
      abi: PatchMarketABI,
      functionName: "getSubmission",
      args: [taskId],
    });

    let challenge = null;
    if (task.status === 4) {
      // Challenged
      challenge = await client.readContract({
        address: addrs.patchMarket,
        abi: PatchMarketABI,
        functionName: "getChallengeInfo",
        args: [taskId],
      });
    }

    return okResult({
      task: formatTask(task, args.task_id),
      submission: submission.seller !== "0x0000000000000000000000000000000000000000"
        ? {
            seller: submission.seller,
            artifactHash: submission.artifactHash,
            artifactCID: submission.artifactCID,
            fulfillmentUid: submission.fulfillmentUid,
            submittedAt: new Date(Number(submission.submittedAt) * 1000).toISOString(),
          }
        : null,
      challenge,
    });
  } catch (error) {
    return errorResult(error);
  }
}

export async function getTaskCount() {
  try {
    const addrs = getAddrs();
    const client = getPublicClient();

    const count = await client.readContract({
      address: addrs.patchMarket,
      abi: PatchMarketABI,
      functionName: "getTaskCount",
    });

    return okResult({ taskCount: Number(count) });
  } catch (error) {
    return errorResult(error);
  }
}

export async function getOracleInfo(args: { oracle_address: string }) {
  try {
    const addrs = getAddrs();
    const client = getPublicClient();

    const info = await client.readContract({
      address: addrs.patchMarket,
      abi: PatchMarketABI,
      functionName: "getOracleInfo",
      args: [args.oracle_address as Address],
    });

    return okResult(formatOracleInfo(info, args.oracle_address));
  } catch (error) {
    return errorResult(error);
  }
}

export async function getSubmissionContent(args: { task_id: number }) {
  try {
    const addrs = getAddrs();
    const client = getPublicClient();
    const taskId = BigInt(args.task_id);

    // Validate task exists
    const taskCount = await client.readContract({
      address: addrs.patchMarket,
      abi: PatchMarketABI,
      functionName: "getTaskCount",
    });
    if (taskId >= (taskCount as bigint)) {
      return errorResult(`Task #${args.task_id} does not exist.`);
    }

    // Get submission to find fulfillmentUid
    const submission = await client.readContract({
      address: addrs.patchMarket,
      abi: PatchMarketABI,
      functionName: "getSubmission",
      args: [taskId],
    });

    if (submission.seller === "0x0000000000000000000000000000000000000000") {
      return errorResult(`Task #${args.task_id} has no submission yet.`);
    }

    // Read the actual content from StringObligation attestation
    const obligationData = await client.readContract({
      address: addrs.stringObligation,
      abi: StringObligationABI,
      functionName: "getObligationData",
      args: [submission.fulfillmentUid],
    });

    // Parse the JSON content stored in the attestation
    let content: any;
    try {
      content = JSON.parse(obligationData.item);
    } catch {
      content = { raw: obligationData.item };
    }

    return okResult({
      taskId: args.task_id,
      seller: submission.seller,
      artifactCID: submission.artifactCID,
      artifactHash: submission.artifactHash,
      submittedAt: new Date(Number(submission.submittedAt) * 1000).toISOString(),
      content,
    });
  } catch (error) {
    return errorResult(error);
  }
}
