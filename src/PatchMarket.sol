// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IEAS} from "@eas/IEAS.sol";
import {Attestation} from "@eas/Common.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20EscrowObligation} from "@alkahest/obligations/escrow/non-tierable/ERC20EscrowObligation.sol";
import {StringObligation} from "@alkahest/obligations/StringObligation.sol";
import {TrustedOracleArbiter} from "@alkahest/arbiters/TrustedOracleArbiter.sol";

/// @title PatchMarket — On-chain marketplace for Solidity contributions
/// @notice Buyers post funded code tasks, sellers submit patches, oracles verify, escrow settles
/// @dev Users interact directly with Alkahest escrow contracts. PatchMarket tracks marketplace state.
contract PatchMarket {
    // ─── Enums ───────────────────────────────────────────────────────────
    enum TaskType { BugFix, WriteTests, AddFeature, GasOptimize, SecurityAudit, Adapter }
    enum TaskStatus { Open, Submitted, Verified, Settled, Expired, Rejected }

    // ─── Structs ─────────────────────────────────────────────────────────
    struct Task {
        address buyer;
        address seller;
        TaskType taskType;
        TaskStatus status;
        // Payment
        address rewardToken;
        uint256 rewardAmount;
        // Escrow
        bytes32 escrowUid;
        // Fulfillment
        bytes32 fulfillmentUid;
        // Oracle
        address oracle;
        // Metadata hashes (IPFS CIDs or keccak256)
        bytes32 repoHash;
        bytes32 specHash;
        // Timing
        uint64 deadline;
        uint64 createdAt;
    }

    struct Submission {
        address seller;
        bytes32 artifactHash;   // keccak256 of patch content
        string  artifactCID;    // IPFS CID of patch bundle
        bytes32 fulfillmentUid; // EAS attestation UID from StringObligation
        uint64  submittedAt;
    }

    // ─── State ───────────────────────────────────────────────────────────
    uint256 public nextTaskId;
    mapping(uint256 => Task) public tasks;
    mapping(uint256 => Submission) public submissions;

    // Alkahest contract references
    ERC20EscrowObligation public immutable erc20Escrow;
    StringObligation public immutable stringObligation;
    TrustedOracleArbiter public immutable trustedOracleArbiter;
    IEAS public immutable eas;

    // ─── Events ──────────────────────────────────────────────────────────
    event TaskCreated(
        uint256 indexed taskId,
        address indexed buyer,
        TaskType taskType,
        address rewardToken,
        uint256 rewardAmount,
        bytes32 repoHash,
        bytes32 specHash,
        address oracle,
        uint64 deadline,
        bytes32 escrowUid
    );

    event SolutionSubmitted(
        uint256 indexed taskId,
        address indexed seller,
        bytes32 artifactHash,
        string artifactCID,
        bytes32 fulfillmentUid
    );

    event TaskSettled(
        uint256 indexed taskId,
        address indexed seller,
        uint256 rewardAmount
    );

    event TaskExpiredReclaimed(
        uint256 indexed taskId,
        address indexed buyer
    );

    event TaskRejected(
        uint256 indexed taskId
    );

    // ─── Errors ──────────────────────────────────────────────────────────
    error TaskNotOpen();
    error TaskNotSubmitted();
    error NotBuyer();
    error NotSeller();
    error DeadlinePassed();
    error DeadlineNotPassed();
    error InvalidAmount();

    // ─── Constructor ─────────────────────────────────────────────────────
    constructor(
        address _eas,
        address payable _erc20Escrow,
        address payable _stringObligation,
        address _trustedOracleArbiter
    ) {
        eas = IEAS(_eas);
        erc20Escrow = ERC20EscrowObligation(_erc20Escrow);
        stringObligation = StringObligation(_stringObligation);
        trustedOracleArbiter = TrustedOracleArbiter(_trustedOracleArbiter);
    }

    // ─── Buyer: Create Task ──────────────────────────────────────────────
    /// @notice Create a code task. Buyer must first approve erc20Escrow to spend rewardToken.
    ///         The escrow is created with the buyer as the recipient so they can reclaim on expiry.
    /// @dev Buyer calls erc20Escrow.doObligation() directly, then registers the escrow here.
    function createTask(
        TaskType taskType,
        address rewardToken,
        uint256 rewardAmount,
        bytes32 repoHash,
        bytes32 specHash,
        address oracle,
        uint64 deadline,
        bytes32 escrowUid
    ) external returns (uint256 taskId) {
        if (rewardAmount == 0) revert InvalidAmount();
        if (deadline <= block.timestamp) revert DeadlinePassed();

        // Verify the escrow attestation exists and matches
        Attestation memory escrow = eas.getAttestation(escrowUid);
        require(escrow.uid == escrowUid, "Invalid escrow");
        require(escrow.recipient == msg.sender, "Not escrow owner");

        taskId = nextTaskId++;

        tasks[taskId] = Task({
            buyer: msg.sender,
            seller: address(0),
            taskType: taskType,
            status: TaskStatus.Open,
            rewardToken: rewardToken,
            rewardAmount: rewardAmount,
            escrowUid: escrowUid,
            fulfillmentUid: bytes32(0),
            oracle: oracle,
            repoHash: repoHash,
            specHash: specHash,
            deadline: deadline,
            createdAt: uint64(block.timestamp)
        });

        emit TaskCreated(
            taskId, msg.sender, taskType, rewardToken, rewardAmount,
            repoHash, specHash, oracle, deadline, escrowUid
        );
    }

    // ─── Seller: Submit Solution ─────────────────────────────────────────
    /// @notice Submit a code solution for an open task.
    ///         Seller calls stringObligation.doObligation() directly, then registers here.
    function submitSolution(
        uint256 taskId,
        bytes32 artifactHash,
        string calldata artifactCID,
        bytes32 fulfillmentUid
    ) external {
        Task storage task = tasks[taskId];
        if (task.status != TaskStatus.Open) revert TaskNotOpen();
        if (block.timestamp > task.deadline) revert DeadlinePassed();

        // Verify the fulfillment attestation exists
        Attestation memory fulfillment = eas.getAttestation(fulfillmentUid);
        require(fulfillment.uid == fulfillmentUid, "Invalid fulfillment");
        require(fulfillment.recipient == msg.sender, "Not fulfillment owner");
        require(fulfillment.refUID == task.escrowUid, "Fulfillment not linked to escrow");

        // Update task state
        task.seller = msg.sender;
        task.status = TaskStatus.Submitted;
        task.fulfillmentUid = fulfillmentUid;

        submissions[taskId] = Submission({
            seller: msg.sender,
            artifactHash: artifactHash,
            artifactCID: artifactCID,
            fulfillmentUid: fulfillmentUid,
            submittedAt: uint64(block.timestamp)
        });

        emit SolutionSubmitted(taskId, msg.sender, artifactHash, artifactCID, fulfillmentUid);
    }

    // ─── Seller: Claim Reward ────────────────────────────────────────────
    /// @notice After oracle arbitration, seller claims escrow via erc20Escrow.collectEscrow() directly.
    ///         Then calls this to update marketplace state.
    function markSettled(uint256 taskId) external {
        Task storage task = tasks[taskId];
        if (task.status != TaskStatus.Submitted) revert TaskNotSubmitted();
        if (msg.sender != task.seller) revert NotSeller();

        // Verify the escrow has been collected (attestation should be revoked)
        Attestation memory escrow = eas.getAttestation(task.escrowUid);
        require(escrow.revocationTime > 0, "Escrow not yet settled");

        task.status = TaskStatus.Settled;

        emit TaskSettled(taskId, task.seller, task.rewardAmount);
    }

    // ─── Buyer: Mark Expired ─────────────────────────────────────────────
    /// @notice Buyer reclaims via erc20Escrow.reclaimExpired() directly, then updates state here.
    function markExpired(uint256 taskId) external {
        Task storage task = tasks[taskId];
        if (msg.sender != task.buyer) revert NotBuyer();
        if (block.timestamp <= task.deadline) revert DeadlineNotPassed();

        // Verify the escrow has been reclaimed (attestation should be revoked)
        Attestation memory escrow = eas.getAttestation(task.escrowUid);
        require(escrow.revocationTime > 0, "Escrow not yet reclaimed");

        task.status = TaskStatus.Expired;

        emit TaskExpiredReclaimed(taskId, task.buyer);
    }

    // ─── View Functions ──────────────────────────────────────────────────
    function getTask(uint256 taskId) external view returns (Task memory) {
        return tasks[taskId];
    }

    function getSubmission(uint256 taskId) external view returns (Submission memory) {
        return submissions[taskId];
    }

    function getTaskCount() external view returns (uint256) {
        return nextTaskId;
    }

    // ─── Helpers for building Alkahest demands ───────────────────────────
    /// @notice Encode the TrustedOracleArbiter demand data for a code task
    function encodeDemand(
        uint256 taskId,
        bytes32 repoHash,
        bytes32 specHash,
        address oracle
    ) external pure returns (bytes memory) {
        return abi.encode(
            TrustedOracleArbiter.DemandData({
                oracle: oracle,
                data: abi.encode(taskId, repoHash, specHash)
            })
        );
    }
}
