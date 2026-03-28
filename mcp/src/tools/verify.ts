/**
 * Verification tool — runs forge build with the buyer's hidden tests against the seller's patch.
 * This is the core value of the hidden test verification system.
 *
 * NOTE: This tool executes forge commands locally using execFileSync (no shell injection risk).
 * In production, this would run in a sandboxed environment (Docker/TEE).
 * For the hackathon demo, it runs directly on the host.
 */
import {
  getAddrs,
  getPublicClient,
  PatchMarketABI,
  StringObligationABI,
  okResult,
  errorResult,
} from "../shared.ts";
import { execFileSync } from "child_process";
import { mkdtempSync, writeFileSync, rmSync } from "fs";
import { join } from "path";
import { tmpdir } from "os";

export async function verifySubmission(args: {
  task_id: number;
  test_file_content: string;
}) {
  try {
    const addrs = getAddrs();
    const client = getPublicClient();
    const taskId = BigInt(args.task_id);

    // 1. Read the task to get testHash
    const task = await client.readContract({
      address: addrs.patchMarket,
      abi: PatchMarketABI,
      functionName: "getTask",
      args: [taskId],
    });

    if (task.status !== 1) {
      return errorResult(`Task #${args.task_id} is not in Submitted status.`);
    }

    // 2. Read the submitted patch content from StringObligation
    const submission = await client.readContract({
      address: addrs.patchMarket,
      abi: PatchMarketABI,
      functionName: "getSubmission",
      args: [taskId],
    });

    const obligationData = await client.readContract({
      address: addrs.stringObligation,
      abi: StringObligationABI,
      functionName: "getObligationData",
      args: [submission.fulfillmentUid],
    });

    let submissionContent: any;
    try {
      submissionContent = JSON.parse(obligationData.item);
    } catch {
      return errorResult("Could not parse submission data from attestation.");
    }

    const patchContent = submissionContent.patchContent;
    if (!patchContent) {
      return errorResult("Submission does not contain patch content.");
    }

    // 3. Verify test hash matches on-chain commitment
    const { keccak256, toHex } = await import("viem");
    const computedHash = keccak256(toHex(args.test_file_content));
    const onChainHash = task.testHash as string;

    if (computedHash.toLowerCase() !== onChainHash.toLowerCase()) {
      return okResult({
        success: false,
        taskId: args.task_id,
        error: "Test file hash does not match on-chain testHash commitment.",
        computedHash,
        onChainHash,
      });
    }

    // 4. Create temporary directory and attempt forge build
    const tmpDir = mkdtempSync(join(tmpdir(), "patchmarket-verify-"));

    try {
      // Write test file and patch
      writeFileSync(join(tmpDir, "Test.t.sol"), args.test_file_content);
      writeFileSync(join(tmpDir, "Patch.sol"), patchContent);
      writeFileSync(
        join(tmpDir, "foundry.toml"),
        `[profile.default]\nsrc = "."\nout = "out"\nlibs = []\nsolc = "0.8.27"\n`
      );

      const result = {
        taskId: args.task_id,
        testHashVerified: true,
        testFile: args.test_file_content.substring(0, 300) + (args.test_file_content.length > 300 ? "..." : ""),
        patchFile: patchContent.substring(0, 300) + (patchContent.length > 300 ? "..." : ""),
        seller: submission.seller,
        artifactCID: submission.artifactCID,
      };

      // Resolve forge binary path
      const forgePath = join(process.env.HOME || "", ".foundry", "bin", "forge");

      try {
        const forgeOutput = execFileSync(forgePath, ["build"], {
          cwd: tmpDir,
          timeout: 30000,
        }).toString();

        return okResult({
          ...result,
          forgeCompilation: "success",
          forgeOutput: forgeOutput.substring(0, 500),
          recommendation: "APPROVE — test hash matches commitment, code compiles successfully.",
        });
      } catch (forgeError: any) {
        const forgeOutput = forgeError.stdout?.toString() || forgeError.stderr?.toString() || forgeError.message;
        return okResult({
          ...result,
          forgeCompilation: "failed",
          forgeOutput: forgeOutput.substring(0, 500),
          recommendation: "REJECT — code does not compile. The patch has syntax or import errors.",
        });
      }
    } finally {
      try {
        rmSync(tmpDir, { recursive: true, force: true });
      } catch { /* ignore cleanup errors */ }
    }
  } catch (error) {
    return errorResult(error);
  }
}
