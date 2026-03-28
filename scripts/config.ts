/**
 * Shared configuration for the Onchain Patch Exchange TypeScript layer.
 * ABIs, contract addresses, and common utilities.
 */
import {
  createPublicClient,
  createWalletClient,
  http,
  parseAbi,
  type Address,
  type Hex,
} from "viem";
import { privateKeyToAccount } from "viem/accounts";
import { foundry } from "viem/chains";
import { readFileSync } from "fs";
import { fileURLToPath } from "url";
import { dirname, resolve } from "path";

const __filename = fileURLToPath(import.meta.url);
const __dirname = dirname(__filename);

// ─── Anvil accounts (deterministic) ─────────────────────────────────
// Account 0: Deployer
// Account 1: Buyer
// Account 2: Seller
// Account 3: Oracle
// Account 4-6: Challenge Panel
export const ANVIL_KEYS = {
  deployer:
    "0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80" as Hex,
  buyer:
    "0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d" as Hex,
  seller:
    "0x5de4111afa1a4b94908f83103eb1f1706367c2e68ca870fc3fb9a804cdab365a" as Hex,
  oracle:
    "0x7c852118294e51e653712a81e05800f419141751be58f605c371e15141b007a6" as Hex,
  panelA:
    "0x47e179ec197488593b187f80a00eb0da91f1b9d0b13f8733639f19c30a34926a" as Hex,
  panelB:
    "0x8b3a350cf5c34c9194ca85829a2df0ec3153be0318b5e2d3348e872092edffba" as Hex,
  panelC:
    "0x92db14e403b83dfe3df233f83dfa3a0d7096f21ca9b0d6d6b8d88b2b4ec1564e" as Hex,
};

export const RPC_URL = "http://127.0.0.1:8545";

// ─── Protocol constants ─────────────────────────────────────────────
export const PROTOCOL = {
  buyerBondBps: 1000, // 10% of reward
  challengeBondBps: 500, // 5% of reward
  minOracleBond: 100n * 10n ** 18n, // 100 tokens
  oracleResponseWindow: 86400, // 1 day in seconds
  defaultChallengeWindow: 172800, // 2 days
  challengeRevealDeadline: 86400, // 1 day
  panelVoteDeadline: 259200, // 3 days
} as const;

// ─── Load deployment addresses ──────────────────────────────────────
export function loadDeployment(): Record<string, Address> {
  try {
    const raw = readFileSync(resolve(__dirname, "../deployments/deployment.json"), "utf-8");
    return JSON.parse(raw);
  } catch {
    throw new Error(
      "No deployment found. Run: npm run deploy (with Anvil running)"
    );
  }
}

// ─── Viem client factories ──────────────────────────────────────────
export function getPublicClient() {
  return createPublicClient({
    chain: foundry,
    transport: http(RPC_URL),
  });
}

export function getWalletClient(privateKey: Hex) {
  const account = privateKeyToAccount(privateKey);
  return createWalletClient({
    account,
    chain: foundry,
    transport: http(RPC_URL),
  });
}

// ─── ABIs ───────────────────────────────────────────────────────────
export const PatchMarketABI = [
  // State
  { type: "function", name: "nextTaskId", inputs: [], outputs: [{ type: "uint256" }], stateMutability: "view" },
  {
    type: "function", name: "getTask", inputs: [{ name: "taskId", type: "uint256" }],
    outputs: [{
      type: "tuple", components: [
        { name: "buyer", type: "address" }, { name: "seller", type: "address" },
        { name: "taskType", type: "uint8" }, { name: "status", type: "uint8" },
        { name: "rewardToken", type: "address" }, { name: "rewardAmount", type: "uint256" },
        { name: "escrowUid", type: "bytes32" }, { name: "fulfillmentUid", type: "bytes32" },
        { name: "oracle", type: "address" },
        { name: "testHash", type: "bytes32" }, { name: "encryptedTestCID", type: "string" },
        { name: "challengePanel", type: "address[3]" },
        { name: "repoHash", type: "bytes32" }, { name: "specHash", type: "bytes32" },
        { name: "demandData", type: "bytes" },
        { name: "deadline", type: "uint64" }, { name: "createdAt", type: "uint64" },
        { name: "oracleDeadline", type: "uint64" }, { name: "challengeWindowEnd", type: "uint64" },
        { name: "challengeWindow", type: "uint64" },
        { name: "buyerBondAmount", type: "uint256" },
        { name: "submissionCount", type: "uint8" },
      ],
    }],
    stateMutability: "view",
  },
  {
    type: "function", name: "getSubmission", inputs: [{ name: "taskId", type: "uint256" }],
    outputs: [{
      type: "tuple", components: [
        { name: "seller", type: "address" }, { name: "artifactHash", type: "bytes32" },
        { name: "artifactCID", type: "string" }, { name: "fulfillmentUid", type: "bytes32" },
        { name: "submittedAt", type: "uint64" },
      ],
    }],
    stateMutability: "view",
  },
  {
    type: "function", name: "getChallengeInfo", inputs: [{ name: "taskId", type: "uint256" }],
    outputs: [{
      type: "tuple", components: [
        { name: "challenger", type: "address" }, { name: "bondAmount", type: "uint256" },
        { name: "challengedAt", type: "uint64" }, { name: "revealDeadline", type: "uint64" },
        { name: "panelVoteDeadline", type: "uint64" },
        { name: "revealedTestCID", type: "string" }, { name: "testRevealed", type: "bool" },
        { name: "wasOriginallyApproved", type: "bool" },
        { name: "votesUpholdOriginal", type: "uint8" }, { name: "votesOverturnOriginal", type: "uint8" },
      ],
    }],
    stateMutability: "view",
  },
  { type: "function", name: "getTaskCount", inputs: [], outputs: [{ type: "uint256" }], stateMutability: "view" },
  {
    type: "function", name: "getOracleInfo", inputs: [{ name: "oracle", type: "address" }],
    outputs: [{
      type: "tuple", components: [
        { name: "bondAmount", type: "uint256" }, { name: "bondToken", type: "address" },
        { name: "registered", type: "bool" }, { name: "activeTasks", type: "uint256" },
        { name: "tasksCompleted", type: "uint256" }, { name: "tasksSlashed", type: "uint256" },
      ],
    }],
    stateMutability: "view",
  },
  {
    type: "function", name: "encodeDemand",
    inputs: [
      { name: "taskId", type: "uint256" }, { name: "repoHash", type: "bytes32" },
      { name: "specHash", type: "bytes32" }, { name: "oracle", type: "address" },
    ],
    outputs: [{ type: "bytes" }], stateMutability: "pure",
  },
  // Protocol parameters
  { type: "function", name: "buyerBondBps", inputs: [], outputs: [{ type: "uint256" }], stateMutability: "view" },
  { type: "function", name: "challengeBondBps", inputs: [], outputs: [{ type: "uint256" }], stateMutability: "view" },
  { type: "function", name: "minOracleBond", inputs: [], outputs: [{ type: "uint256" }], stateMutability: "view" },
  { type: "function", name: "oracleResponseWindow", inputs: [], outputs: [{ type: "uint64" }], stateMutability: "view" },
  // Oracle registry
  {
    type: "function", name: "registerOracle",
    inputs: [{ name: "bondToken", type: "address" }, { name: "bondAmount", type: "uint256" }],
    outputs: [], stateMutability: "nonpayable",
  },
  { type: "function", name: "deregisterOracle", inputs: [], outputs: [], stateMutability: "nonpayable" },
  // Buyer actions
  {
    type: "function", name: "createTask",
    inputs: [
      { name: "taskType", type: "uint8" }, { name: "rewardToken", type: "address" },
      { name: "rewardAmount", type: "uint256" }, { name: "repoHash", type: "bytes32" },
      { name: "specHash", type: "bytes32" }, { name: "oracle", type: "address" },
      { name: "testHash", type: "bytes32" }, { name: "encryptedTestCID", type: "string" },
      { name: "challengePanel", type: "address[3]" },
      { name: "deadline", type: "uint64" }, { name: "challengeWindow", type: "uint64" },
      { name: "escrowUid", type: "bytes32" },
    ],
    outputs: [{ name: "taskId", type: "uint256" }], stateMutability: "nonpayable",
  },
  { type: "function", name: "markExpired", inputs: [{ name: "taskId", type: "uint256" }], outputs: [], stateMutability: "nonpayable" },
  // Seller actions
  {
    type: "function", name: "submitSolution",
    inputs: [
      { name: "taskId", type: "uint256" }, { name: "artifactHash", type: "bytes32" },
      { name: "artifactCID", type: "string" }, { name: "fulfillmentUid", type: "bytes32" },
    ],
    outputs: [], stateMutability: "nonpayable",
  },
  { type: "function", name: "markSettled", inputs: [{ name: "taskId", type: "uint256" }], outputs: [], stateMutability: "nonpayable" },
  // Oracle decision
  {
    type: "function", name: "recordOracleDecision",
    inputs: [{ name: "taskId", type: "uint256" }, { name: "approved", type: "bool" }],
    outputs: [], stateMutability: "nonpayable",
  },
  // Settlement
  { type: "function", name: "settleVerified", inputs: [{ name: "taskId", type: "uint256" }], outputs: [], stateMutability: "nonpayable" },
  { type: "function", name: "finalizeRejection", inputs: [{ name: "taskId", type: "uint256" }], outputs: [], stateMutability: "nonpayable" },
  // Oracle timeout
  { type: "function", name: "claimOracleTimeout", inputs: [{ name: "taskId", type: "uint256" }], outputs: [], stateMutability: "nonpayable" },
  // Challenge
  { type: "function", name: "challengeDecision", inputs: [{ name: "taskId", type: "uint256" }], outputs: [], stateMutability: "nonpayable" },
  {
    type: "function", name: "revealTestFile",
    inputs: [{ name: "taskId", type: "uint256" }, { name: "publicTestCID", type: "string" }, { name: "testFileHash", type: "bytes32" }],
    outputs: [], stateMutability: "nonpayable",
  },
  {
    type: "function", name: "submitChallengeVote",
    inputs: [{ name: "taskId", type: "uint256" }, { name: "upholdOriginal", type: "bool" }],
    outputs: [], stateMutability: "nonpayable",
  },
  { type: "function", name: "resolveUnrevealedChallenge", inputs: [{ name: "taskId", type: "uint256" }], outputs: [], stateMutability: "nonpayable" },
  { type: "function", name: "resolveExpiredChallenge", inputs: [{ name: "taskId", type: "uint256" }], outputs: [], stateMutability: "nonpayable" },
  // Events
  {
    type: "event", name: "TaskCreated",
    inputs: [
      { name: "taskId", type: "uint256", indexed: true }, { name: "buyer", type: "address", indexed: true },
      { name: "taskType", type: "uint8" }, { name: "rewardToken", type: "address" },
      { name: "rewardAmount", type: "uint256" }, { name: "repoHash", type: "bytes32" },
      { name: "specHash", type: "bytes32" }, { name: "oracle", type: "address" },
      { name: "deadline", type: "uint64" }, { name: "escrowUid", type: "bytes32" },
      { name: "testHash", type: "bytes32" }, { name: "buyerBondAmount", type: "uint256" },
    ],
  },
  {
    type: "event", name: "SolutionSubmitted",
    inputs: [
      { name: "taskId", type: "uint256", indexed: true }, { name: "seller", type: "address", indexed: true },
      { name: "artifactHash", type: "bytes32" }, { name: "artifactCID", type: "string" },
      { name: "fulfillmentUid", type: "bytes32" }, { name: "oracleDeadline", type: "uint64" },
    ],
  },
  {
    type: "event", name: "OracleDecisionRecorded",
    inputs: [
      { name: "taskId", type: "uint256", indexed: true }, { name: "approved", type: "bool" },
      { name: "challengeWindowEnd", type: "uint64" },
    ],
  },
  {
    type: "event", name: "ChallengeInitiated",
    inputs: [
      { name: "taskId", type: "uint256", indexed: true }, { name: "challenger", type: "address", indexed: true },
      { name: "bondAmount", type: "uint256" }, { name: "wasOriginallyApproved", type: "bool" },
    ],
  },
  {
    type: "event", name: "ChallengeResolved",
    inputs: [
      { name: "taskId", type: "uint256", indexed: true }, { name: "originalUpheld", type: "bool" },
      { name: "bondRecipient", type: "address" }, { name: "slashedAmount", type: "uint256" },
    ],
  },
  {
    type: "event", name: "OracleTimeoutClaimed",
    inputs: [
      { name: "taskId", type: "uint256", indexed: true }, { name: "claimant", type: "address", indexed: true },
      { name: "challengeWindowEnd", type: "uint64" },
    ],
  },
  {
    type: "event", name: "TaskVerifiedSettled",
    inputs: [
      { name: "taskId", type: "uint256", indexed: true }, { name: "seller", type: "address", indexed: true },
      { name: "rewardAmount", type: "uint256" },
    ],
  },
  {
    type: "event", name: "OracleRegistered",
    inputs: [
      { name: "oracle", type: "address", indexed: true },
      { name: "bondToken", type: "address" }, { name: "bondAmount", type: "uint256" },
    ],
  },
] as const;

export const ERC20EscrowABI = [
  {
    type: "function", name: "doObligation",
    inputs: [{
      name: "data", type: "tuple", components: [
        { name: "arbiter", type: "address" }, { name: "demand", type: "bytes" },
        { name: "token", type: "address" }, { name: "amount", type: "uint256" },
      ],
    }, { name: "expirationTime", type: "uint64" }],
    outputs: [{ type: "bytes32" }], stateMutability: "nonpayable",
  },
  {
    type: "function", name: "collectEscrow",
    inputs: [{ name: "escrow", type: "bytes32" }, { name: "fulfillment", type: "bytes32" }],
    outputs: [{ type: "bool" }], stateMutability: "nonpayable",
  },
  {
    type: "function", name: "reclaimExpired",
    inputs: [{ name: "uid", type: "bytes32" }],
    outputs: [{ type: "bool" }], stateMutability: "nonpayable",
  },
] as const;

export const StringObligationABI = [
  {
    type: "function", name: "doObligation",
    inputs: [{
      name: "data", type: "tuple", components: [
        { name: "item", type: "string" }, { name: "schema", type: "bytes32" },
      ],
    }, { name: "refUID", type: "bytes32" }],
    outputs: [{ type: "bytes32" }], stateMutability: "nonpayable",
  },
  {
    type: "function", name: "getObligationData",
    inputs: [{ name: "uid", type: "bytes32" }],
    outputs: [{
      type: "tuple", components: [
        { name: "item", type: "string" }, { name: "schema", type: "bytes32" },
      ],
    }],
    stateMutability: "view",
  },
] as const;

export const TrustedOracleArbiterABI = [
  {
    type: "function", name: "arbitrate",
    inputs: [{ name: "obligation", type: "bytes32" }, { name: "demand", type: "bytes" }, { name: "decision", type: "bool" }],
    outputs: [], stateMutability: "nonpayable",
  },
  {
    type: "function", name: "requestArbitration",
    inputs: [{ name: "obligation", type: "bytes32" }, { name: "oracle", type: "address" }, { name: "demand", type: "bytes" }],
    outputs: [], stateMutability: "nonpayable",
  },
  {
    type: "event", name: "ArbitrationRequested",
    inputs: [
      { name: "obligation", type: "bytes32", indexed: true },
      { name: "oracle", type: "address", indexed: true },
      { name: "demand", type: "bytes", indexed: false },
    ],
  },
] as const;

export const ERC20ABI = parseAbi([
  "function approve(address spender, uint256 amount) returns (bool)",
  "function balanceOf(address account) view returns (uint256)",
  "function transfer(address to, uint256 amount) returns (bool)",
  "function mint(address to, uint256 amount)",
  "function allowance(address owner, address spender) view returns (uint256)",
]);

// ─── Task types & statuses ──────────────────────────────────────────
export const TaskTypes = [
  "BugFix",
  "WriteTests",
  "AddFeature",
  "GasOptimize",
  "SecurityAudit",
  "Adapter",
] as const;

export const TaskStatuses = [
  "Open",
  "Submitted",
  "Verified",
  "Rejected",
  "Challenged",
  "Settled",
  "Expired",
  "RejectedFinal",
] as const;
