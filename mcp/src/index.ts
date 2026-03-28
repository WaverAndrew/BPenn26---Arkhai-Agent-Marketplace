#!/usr/bin/env node
/**
 * PatchMarket MCP Server
 *
 * Exposes the on-chain PatchMarket marketplace as MCP tools
 * that any AI agent can call to autonomously trade code solutions.
 */
import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import {
  ListToolsRequestSchema,
  CallToolRequestSchema,
} from "@modelcontextprotocol/sdk/types.js";

// Tool implementations
import { listOpenTasks, getTaskDetails, getTaskCount, getOracleInfo, getSubmissionContent } from "./tools/read.ts";
import { createTask, revealTestFile } from "./tools/buyer.ts";
import { submitSolution, settleVerified, challengeRejection } from "./tools/seller.ts";
import { registerOracle, recordDecision, claimOracleTimeout } from "./tools/oracle.ts";
import { challengeVerification, submitChallengeVote, resolveUnrevealedChallenge, resolveExpiredChallenge } from "./tools/challenge.ts";
import { verifySubmission } from "./tools/verify.ts";

const server = new Server(
  { name: "patchmarket", version: "0.1.0" },
  { capabilities: { tools: {} } }
);

// ─── Tool Definitions ───────────────────────────────────────────────

const TOOLS = [
  // Read-only
  {
    name: "list_open_tasks",
    description: "Browse open code tasks in the marketplace with their rewards, types, and deadlines. No wallet needed.",
    inputSchema: {
      type: "object" as const,
      properties: {
        limit: { type: "number", description: "Max tasks to return (default 50)" },
        offset: { type: "number", description: "Skip first N tasks (default 0)" },
      },
    },
  },
  {
    name: "get_task_details",
    description: "Get full details of a specific task including submission, challenge info, bonds, and oracle status.",
    inputSchema: {
      type: "object" as const,
      properties: {
        task_id: { type: "number", description: "Task ID to look up" },
      },
      required: ["task_id"],
    },
  },
  {
    name: "get_task_count",
    description: "Get the total number of tasks in the marketplace.",
    inputSchema: { type: "object" as const, properties: {} },
  },
  {
    name: "get_oracle_info",
    description: "Get oracle registration info: bond amount, active tasks, track record.",
    inputSchema: {
      type: "object" as const,
      properties: {
        oracle_address: { type: "string", description: "Oracle's Ethereum address" },
      },
      required: ["oracle_address"],
    },
  },
  {
    name: "get_submission_content",
    description: "Read the actual submitted code/patch content for a task. Retrieves the full submission data from the on-chain StringObligation attestation, including the patch source code.",
    inputSchema: {
      type: "object" as const,
      properties: {
        task_id: { type: "number", description: "Task ID to read submission for" },
      },
      required: ["task_id"],
    },
  },
  // Buyer tools
  {
    name: "create_task",
    description: "Create a funded code task with hidden test verification. Handles the full flow: creates Alkahest escrow, deposits buyer bond, and registers the task. The test file content is hashed on-chain but never revealed until a challenge.",
    inputSchema: {
      type: "object" as const,
      properties: {
        wallet_key: { type: "string", description: "Hex private key (0x-prefixed) of the buyer's wallet" },
        reward_amount: { type: "string", description: "Reward amount in tokens (e.g. '100' for 100 USDC)" },
        task_type: { type: "number", description: "0=BugFix, 1=WriteTests, 2=AddFeature, 3=GasOptimize, 4=SecurityAudit, 5=Adapter" },
        repo: { type: "string", description: "Repository identifier (e.g. 'github.com/org/repo')" },
        spec: { type: "string", description: "Task specification describing what needs to be done" },
        test_file_content: { type: "string", description: "Hidden test file content (Solidity). Hash is committed on-chain." },
        oracle_address: { type: "string", description: "Address of the registered oracle to verify the submission" },
        challenge_panel: {
          type: "array",
          items: { type: "string" },
          description: "Array of 3 distinct addresses for the challenge panel",
        },
        deadline_days: { type: "number", description: "Task deadline in days from now (default 7)" },
      },
      required: ["wallet_key", "reward_amount", "task_type", "repo", "spec", "test_file_content", "oracle_address", "challenge_panel"],
    },
  },
  {
    name: "reveal_test_file",
    description: "Reveal the hidden test file during a challenge. Only the buyer can call this. The hash must match the testHash committed at task creation.",
    inputSchema: {
      type: "object" as const,
      properties: {
        wallet_key: { type: "string", description: "Buyer's wallet key" },
        task_id: { type: "number", description: "Task ID" },
        test_file_content: { type: "string", description: "Original test file content" },
        public_test_cid: { type: "string", description: "Public IPFS CID where the test file is now available" },
      },
      required: ["wallet_key", "task_id", "test_file_content", "public_test_cid"],
    },
  },
  // Seller tools
  {
    name: "submit_solution",
    description: "Submit a code solution for an open task. Handles the full flow: creates fulfillment attestation, requests oracle arbitration, and registers the submission in PatchMarket.",
    inputSchema: {
      type: "object" as const,
      properties: {
        wallet_key: { type: "string", description: "Seller's wallet key" },
        task_id: { type: "number", description: "Task ID to submit solution for" },
        patch_content: { type: "string", description: "The patch/code content being submitted" },
        artifact_cid: { type: "string", description: "IPFS CID of the full patch bundle" },
      },
      required: ["wallet_key", "task_id", "patch_content", "artifact_cid"],
    },
  },
  {
    name: "settle_verified",
    description: "Collect the escrowed reward after a task is Verified and the challenge window has passed. Collects from Alkahest escrow and updates PatchMarket state.",
    inputSchema: {
      type: "object" as const,
      properties: {
        wallet_key: { type: "string", description: "Seller's wallet key" },
        task_id: { type: "number", description: "Task ID to settle" },
      },
      required: ["wallet_key", "task_id"],
    },
  },
  {
    name: "challenge_rejection",
    description: "Challenge an oracle's rejection of your submission. Posts a challenge bond and initiates panel review.",
    inputSchema: {
      type: "object" as const,
      properties: {
        wallet_key: { type: "string", description: "Seller's wallet key" },
        task_id: { type: "number", description: "Task ID to challenge" },
      },
      required: ["wallet_key", "task_id"],
    },
  },
  // Challenge tools
  {
    name: "challenge_verification",
    description: "Buyer challenges an oracle approval they believe was incorrect. Posts a challenge bond. After challenging, buyer must reveal the test file with reveal_test_file.",
    inputSchema: {
      type: "object" as const,
      properties: {
        wallet_key: { type: "string", description: "Buyer's wallet key" },
        task_id: { type: "number", description: "Task ID to challenge" },
      },
      required: ["wallet_key", "task_id"],
    },
  },
  {
    name: "submit_challenge_vote",
    description: "Panel member votes on a challenge. Requires the test file to be revealed first. 2 of 3 votes needed for quorum.",
    inputSchema: {
      type: "object" as const,
      properties: {
        wallet_key: { type: "string", description: "Panel member's wallet key" },
        task_id: { type: "number", description: "Challenged task ID" },
        uphold_original: { type: "boolean", description: "true = oracle was right, false = challenger wins" },
      },
      required: ["wallet_key", "task_id", "uphold_original"],
    },
  },
  {
    name: "resolve_unrevealed_challenge",
    description: "Resolve a challenge where the buyer failed to reveal the test file within 1 day. Challenger wins by default.",
    inputSchema: {
      type: "object" as const,
      properties: {
        wallet_key: { type: "string", description: "Caller's wallet key (anyone can call)" },
        task_id: { type: "number", description: "Task ID" },
      },
      required: ["wallet_key", "task_id"],
    },
  },
  {
    name: "resolve_expired_challenge",
    description: "Resolve a challenge where the panel failed to reach quorum within 3 days. Challenger wins by default.",
    inputSchema: {
      type: "object" as const,
      properties: {
        wallet_key: { type: "string", description: "Caller's wallet key (anyone can call)" },
        task_id: { type: "number", description: "Task ID" },
      },
      required: ["wallet_key", "task_id"],
    },
  },
  // Verification tool
  {
    name: "verify_submission",
    description: "Oracle verification tool: runs the buyer's hidden test file against the seller's submitted patch. Verifies the test hash matches the on-chain commitment, reads the patch from the attestation, and attempts forge compilation. Returns a recommendation to APPROVE or REJECT.",
    inputSchema: {
      type: "object" as const,
      properties: {
        task_id: { type: "number", description: "Task ID to verify" },
        test_file_content: { type: "string", description: "The decrypted hidden test file content (Solidity)" },
      },
      required: ["task_id", "test_file_content"],
    },
  },
  // Oracle tools
  {
    name: "register_oracle",
    description: "Register as a verification oracle by depositing a bond. Required before you can be assigned to tasks.",
    inputSchema: {
      type: "object" as const,
      properties: {
        wallet_key: { type: "string", description: "Oracle's wallet key" },
        bond_token: { type: "string", description: "Address of the ERC20 token to bond" },
        bond_amount: { type: "string", description: "Bond amount in tokens (e.g. '100')" },
      },
      required: ["wallet_key", "bond_token", "bond_amount"],
    },
  },
  {
    name: "record_decision",
    description: "Record an oracle decision on a submitted task. For approvals, also submits the decision to TrustedOracleArbiter. For rejections, only the assigned oracle can call this.",
    inputSchema: {
      type: "object" as const,
      properties: {
        wallet_key: { type: "string", description: "Oracle's wallet key" },
        task_id: { type: "number", description: "Task ID" },
        approved: { type: "boolean", description: "true to approve, false to reject" },
      },
      required: ["wallet_key", "task_id", "approved"],
    },
  },
  {
    name: "claim_oracle_timeout",
    description: "Claim oracle timeout if the oracle failed to respond within the response window. Slashes oracle bond and moves task to Verified.",
    inputSchema: {
      type: "object" as const,
      properties: {
        wallet_key: { type: "string", description: "Caller's wallet key (anyone can call)" },
        task_id: { type: "number", description: "Task ID" },
      },
      required: ["wallet_key", "task_id"],
    },
  },
];

// ─── Request Handlers ───────────────────────────────────────────────

server.setRequestHandler(ListToolsRequestSchema, async () => ({
  tools: TOOLS,
}));

server.setRequestHandler(CallToolRequestSchema, async (request) => {
  const { name, arguments: args } = request.params;

  switch (name) {
    // Read
    case "list_open_tasks":
      return listOpenTasks(args as any);
    case "get_task_details":
      return getTaskDetails(args as any);
    case "get_task_count":
      return getTaskCount();
    case "get_oracle_info":
      return getOracleInfo(args as any);
    case "get_submission_content":
      return getSubmissionContent(args as any);
    // Buyer
    case "create_task":
      return createTask(args as any);
    case "reveal_test_file":
      return revealTestFile(args as any);
    // Seller
    case "submit_solution":
      return submitSolution(args as any);
    case "settle_verified":
      return settleVerified(args as any);
    case "challenge_rejection":
      return challengeRejection(args as any);
    // Challenge
    case "challenge_verification":
      return challengeVerification(args as any);
    case "submit_challenge_vote":
      return submitChallengeVote(args as any);
    case "resolve_unrevealed_challenge":
      return resolveUnrevealedChallenge(args as any);
    case "resolve_expired_challenge":
      return resolveExpiredChallenge(args as any);
    // Verification
    case "verify_submission":
      return verifySubmission(args as any);
    // Oracle
    case "register_oracle":
      return registerOracle(args as any);
    case "record_decision":
      return recordDecision(args as any);
    case "claim_oracle_timeout":
      return claimOracleTimeout(args as any);
    default:
      return {
        content: [{ type: "text" as const, text: `Unknown tool: ${name}` }],
        isError: true,
      };
  }
});

// ─── Start Server ───────────────────────────────────────────────────

async function main() {
  const transport = new StdioServerTransport();
  await server.connect(transport);
  console.error("PatchMarket MCP Server running on stdio");
}

main().catch((error) => {
  console.error("Fatal error:", error);
  process.exit(1);
});
