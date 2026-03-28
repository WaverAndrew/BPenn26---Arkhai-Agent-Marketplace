/**
 * Shared utilities for the PatchMarket MCP server.
 * Wraps scripts/config.ts with MCP-friendly helpers.
 */
import {
  loadDeployment,
  getPublicClient,
  getWalletClient,
  TaskTypes,
  TaskStatuses,
  PatchMarketABI,
  ERC20ABI,
} from "../../scripts/config.ts";
import type { Address, Hex, TransactionReceipt } from "viem";

// Re-export for convenience
export {
  loadDeployment,
  getPublicClient,
  getWalletClient,
  PatchMarketABI,
  ERC20EscrowABI,
  StringObligationABI,
  TrustedOracleArbiterABI,
  ERC20ABI,
  TaskTypes,
  TaskStatuses,
  ANVIL_KEYS,
  PROTOCOL,
} from "../../scripts/config.ts";

export type { Address, Hex };

/** Get deployed contract addresses or throw a helpful error. */
export function getAddrs(): Record<string, Address> {
  try {
    return loadDeployment() as Record<string, Address>;
  } catch {
    throw new Error(
      "No deployment found. Start Anvil and run: npm run deploy"
    );
  }
}

/** Format a raw task tuple into a human-readable object. */
export function formatTask(task: any, taskId: number | bigint) {
  return {
    taskId: Number(taskId),
    buyer: task.buyer,
    seller: task.seller === "0x0000000000000000000000000000000000000000" ? null : task.seller,
    taskType: TaskTypes[task.taskType] ?? `Unknown(${task.taskType})`,
    status: TaskStatuses[task.status] ?? `Unknown(${task.status})`,
    rewardToken: task.rewardToken,
    rewardAmount: formatTokenAmount(task.rewardAmount),
    escrowUid: task.escrowUid,
    fulfillmentUid: task.fulfillmentUid,
    oracle: task.oracle,
    testHash: task.testHash,
    challengePanel: task.challengePanel,
    repoHash: task.repoHash,
    specHash: task.specHash,
    deadline: formatTimestamp(task.deadline),
    createdAt: formatTimestamp(task.createdAt),
    oracleDeadline: task.oracleDeadline > 0 ? formatTimestamp(task.oracleDeadline) : null,
    challengeWindowEnd: task.challengeWindowEnd > 0 ? formatTimestamp(task.challengeWindowEnd) : null,
    challengeWindow: `${Number(task.challengeWindow) / 86400} days`,
    buyerBondAmount: formatTokenAmount(task.buyerBondAmount),
    submissionCount: Number(task.submissionCount),
  };
}

/** Format oracle info into a human-readable object. */
export function formatOracleInfo(info: any, oracleAddress: string) {
  return {
    oracle: oracleAddress,
    registered: info.registered,
    bondAmount: formatTokenAmount(info.bondAmount),
    bondToken: info.bondToken,
    activeTasks: Number(info.activeTasks),
    tasksCompleted: Number(info.tasksCompleted),
    tasksSlashed: Number(info.tasksSlashed),
  };
}

/**
 * Extract an attestation UID from a transaction receipt's logs.
 *
 * For escrow obligations (ERC20EscrowObligation), the UID is in the EscrowMade event
 * emitted by the obligation contract itself (topics[1]).
 *
 * For non-escrow obligations (StringObligation), there's no contract-level event.
 * The UID is in the EAS Attested event: Attested(address indexed recipient,
 * address indexed attester, bytes32 uid, bytes32 indexed schemaUID).
 * The uid is non-indexed (in data), but we can also get it from the return value
 * of doObligation. As a fallback, we parse the Attested event from EAS logs.
 */
export function extractUid(receipt: TransactionReceipt, contractAddress: string): Hex {
  // First try: look for a log from the contract itself (works for ERC20EscrowObligation)
  const directLog = receipt.logs.find(
    (l) =>
      l.address.toLowerCase() === contractAddress.toLowerCase() &&
      l.topics.length >= 2
  );
  if (directLog?.topics[1]) {
    return directLog.topics[1] as Hex;
  }

  // Fallback: look for EAS Attested event where attester matches the contract
  // Attested(address indexed recipient, address indexed attester, bytes32 uid, bytes32 indexed schemaUID)
  // topics[0] = event sig, topics[1] = recipient, topics[2] = attester, topics[3] = schemaUID
  // data = uid (bytes32, first 32 bytes)
  const attestedSig = "0x8bf46bf4cfd674fa735a3d63ec1c9ad4153f033c290341f3a588b75685141b35"; // keccak256("Attested(address,address,bytes32,bytes32)")
  const attesterTopic = ("0x000000000000000000000000" + contractAddress.toLowerCase().slice(2)) as Hex;

  const easLog = receipt.logs.find(
    (l) =>
      l.topics[0] === attestedSig &&
      l.topics[2]?.toLowerCase() === attesterTopic.toLowerCase()
  );
  if (easLog?.data && easLog.data.length >= 66) {
    // uid is the first 32 bytes of log data
    return ("0x" + easLog.data.slice(2, 66)) as Hex;
  }

  throw new Error(`Could not extract UID from logs for contract ${contractAddress}. Logs: ${receipt.logs.length} total.`);
}

/** Format a bigint token amount to human-readable (assumes 18 decimals). */
function formatTokenAmount(amount: bigint): string {
  return `${Number(amount) / 1e18}`;
}

/** Format a uint64 timestamp to ISO string. */
function formatTimestamp(ts: bigint | number): string {
  const num = Number(ts);
  if (num === 0) return "not set";
  return new Date(num * 1000).toISOString();
}

/** Build a successful MCP tool result. */
export function okResult(data: any) {
  return {
    content: [{ type: "text" as const, text: JSON.stringify(data, null, 2) }],
  };
}

/** Build an error MCP tool result. */
export function errorResult(error: unknown) {
  const message =
    error instanceof Error ? error.message : String(error);
  return {
    content: [{ type: "text" as const, text: `Error: ${message}` }],
    isError: true,
  };
}
