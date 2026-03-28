// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IEAS} from "@eas/IEAS.sol";
import {Attestation} from "@eas/Common.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {ERC20EscrowObligation} from "@alkahest/obligations/escrow/non-tierable/ERC20EscrowObligation.sol";
import {StringObligation} from "@alkahest/obligations/StringObligation.sol";
import {TrustedOracleArbiter} from "@alkahest/arbiters/TrustedOracleArbiter.sol";
import {PatchMarketArbiter} from "./PatchMarketArbiter.sol";

/// @title PatchMarket — On-chain marketplace for Solidity contributions
/// @notice Buyers post funded code tasks with hidden tests, sellers submit patches,
///         oracles verify via forge test, escrow settles with bond-backed accountability.
/// @dev Users interact directly with Alkahest escrow contracts. PatchMarket tracks
///      marketplace state, oracle registry, and bond custody.
contract PatchMarket is Ownable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ─── Enums ───────────────────────────────────────────────────────────
    enum TaskType {
        BugFix,
        WriteTests,
        AddFeature,
        GasOptimize,
        SecurityAudit,
        Adapter
    }

    enum TaskStatus {
        Open,
        Submitted,
        Verified,
        Rejected,
        Challenged,
        Settled,
        Expired,
        RejectedFinal
    }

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
        // Hidden test verification
        bytes32 testHash; // keccak256(testFile) committed by buyer
        string encryptedTestCID; // IPFS CID of test file encrypted to oracle's pubkey
        // Challenge panel (backup oracles for disputes)
        address[3] challengePanel;
        // Metadata hashes (IPFS CIDs or keccak256)
        bytes32 repoHash;
        bytes32 specHash;
        // Cached demand data for oracle decision verification
        bytes demandData;
        // Timing
        uint64 deadline;
        uint64 createdAt;
        uint64 oracleDeadline; // oracle must respond by this time (set on submission)
        uint64 challengeWindowEnd; // set when Verified or Rejected
        uint64 challengeWindow; // duration chosen by buyer at creation
        // Bonds
        uint256 buyerBondAmount; // buyer's bond held in contract
        // Submission tracking
        uint8 submissionCount;
    }

    struct Submission {
        address seller;
        bytes32 artifactHash; // keccak256 of patch content
        string artifactCID; // IPFS CID of patch bundle
        bytes32 fulfillmentUid; // EAS attestation UID from StringObligation
        uint64 submittedAt;
    }

    struct SubmissionRecord {
        address seller;
        bytes32 artifactHash;
        string artifactCID;
        bytes32 fulfillmentUid;
        uint64 submittedAt;
        bool wasRejected;
    }

    struct ChallengeInfo {
        address challenger;
        uint256 bondAmount;
        uint64 challengedAt;
        uint64 revealDeadline; // buyer must reveal test file by this time
        uint64 panelVoteDeadline; // panel must reach quorum by this time
        string revealedTestCID; // public test CID revealed for re-execution
        bool testRevealed;
        bool wasOriginallyApproved; // true if challenging a Verified task, false if challenging a Rejected task
        uint8 votesUpholdOriginal;
        uint8 votesOverturnOriginal;
    }

    struct OracleInfo {
        uint256 bondAmount;
        address bondToken;
        bool registered;
        uint256 activeTasks;
        uint256 tasksCompleted;
        uint256 tasksSlashed;
    }

    // ─── State ───────────────────────────────────────────────────────────
    uint256 public nextTaskId;
    mapping(uint256 => Task) public tasks;
    mapping(uint256 => Submission) public submissions;

    // Submission history: taskId => submissionIndex => SubmissionRecord
    mapping(uint256 => mapping(uint256 => SubmissionRecord)) public submissionHistory;

    // Challenge state
    mapping(uint256 => ChallengeInfo) public challenges;
    mapping(uint256 => mapping(address => bool)) public panelHasVoted;

    // Oracle registry
    mapping(address => OracleInfo) public oracles;

    // Protocol parameters
    uint256 public buyerBondBps; // basis points of reward (e.g., 1000 = 10%)
    uint256 public challengeBondBps; // basis points of reward for challenge bond
    uint256 public minOracleBond; // minimum oracle bond amount
    uint64 public minChallengeWindow; // minimum challenge window duration
    uint64 public defaultChallengeWindow; // default challenge window duration
    uint64 public oracleResponseWindow; // time oracle has to respond

    // Alkahest contract references
    ERC20EscrowObligation public immutable erc20Escrow;
    StringObligation public immutable stringObligation;
    TrustedOracleArbiter public immutable trustedOracleArbiter;
    PatchMarketArbiter public immutable patchMarketArbiter;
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
        bytes32 escrowUid,
        bytes32 testHash,
        uint256 buyerBondAmount
    );

    event SolutionSubmitted(
        uint256 indexed taskId,
        address indexed seller,
        bytes32 artifactHash,
        string artifactCID,
        bytes32 fulfillmentUid,
        uint64 oracleDeadline
    );

    event TaskSettled(uint256 indexed taskId, address indexed seller, uint256 rewardAmount);

    event TaskExpiredReclaimed(uint256 indexed taskId, address indexed buyer);

    event TaskRejected(uint256 indexed taskId);

    // Oracle decision events
    event OracleDecisionRecorded(uint256 indexed taskId, bool approved, uint64 challengeWindowEnd);
    event TaskVerifiedSettled(uint256 indexed taskId, address indexed seller, uint256 rewardAmount);
    event TaskRejectionFinalized(uint256 indexed taskId);
    event TaskReopenedForSubmissions(uint256 indexed taskId, uint8 submissionCount);
    event OracleTimeoutClaimed(uint256 indexed taskId, address indexed claimant, uint64 challengeWindowEnd);

    // Challenge events
    event ChallengeInitiated(
        uint256 indexed taskId, address indexed challenger, uint256 bondAmount, bool wasOriginallyApproved
    );
    event TestFileRevealed(uint256 indexed taskId, string publicTestCID);
    event ChallengeVoteCast(uint256 indexed taskId, address indexed voter, bool upholdOriginal);
    event ChallengeResolved(uint256 indexed taskId, bool originalUpheld, address bondRecipient, uint256 slashedAmount);

    // Oracle events
    event OracleRegistered(address indexed oracle, address bondToken, uint256 bondAmount);
    event OracleDeregistered(address indexed oracle, uint256 bondReturned);
    event OracleSlashed(address indexed oracle, uint256 amount, uint256 indexed taskId);
    event OracleBondToppedUp(address indexed oracle, uint256 additionalAmount);

    // Bond events
    event BondDeposited(address indexed from, address indexed token, uint256 amount);
    event BondReturned(address indexed to, address indexed token, uint256 amount);
    event BondSlashed(address indexed from, address indexed to, address indexed token, uint256 amount);
    event BuyerBondReturned(uint256 indexed taskId, address indexed buyer, uint256 amount);

    // Protocol parameter events
    event ProtocolParametersUpdated(
        uint256 buyerBondBps,
        uint256 challengeBondBps,
        uint256 minOracleBond,
        uint64 minChallengeWindow,
        uint64 defaultChallengeWindow,
        uint64 oracleResponseWindow
    );

    // ─── Errors ──────────────────────────────────────────────────────────
    error TaskNotOpen();
    error TaskNotSubmitted();
    error NotBuyer();
    error NotSeller();
    error DeadlinePassed();
    error DeadlineNotPassed();
    error InvalidAmount();
    error OracleNotRegistered();
    error OracleAlreadyRegistered();
    error OracleBondTooLow();
    error OracleHasActiveTasks();
    error InvalidBps();
    error InvalidTestHash();
    error InvalidChallengePanel();
    error EscrowExpiryTooSoon();
    error TaskNotVerified();
    error TaskNotRejected();
    error ChallengeWindowNotExpired();
    error OracleDecisionMismatch();
    error NotChallengeEligible();
    error ChallengeWindowExpired();
    error TaskNotChallenged();
    error NotPanelMember();
    error AlreadyVoted();
    error TestHashMismatch();
    error TestFileNotRevealed();
    error RevealDeadlineNotPassed();
    error PanelDeadlineNotPassed();
    error OracleNotTimedOut();
    error OracleAlreadyResponded();

    // ─── Constructor ─────────────────────────────────────────────────────
    constructor(
        address _eas,
        address payable _erc20Escrow,
        address payable _stringObligation,
        address _trustedOracleArbiter,
        address _patchMarketArbiter
    ) Ownable(msg.sender) {
        eas = IEAS(_eas);
        erc20Escrow = ERC20EscrowObligation(_erc20Escrow);
        stringObligation = StringObligation(_stringObligation);
        trustedOracleArbiter = TrustedOracleArbiter(_trustedOracleArbiter);
        patchMarketArbiter = PatchMarketArbiter(_patchMarketArbiter);

        // Default protocol parameters
        buyerBondBps = 1000; // 10% of reward
        challengeBondBps = 500; // 5% of reward
        minOracleBond = 100 ether; // 100 tokens minimum
        minChallengeWindow = 1 days;
        defaultChallengeWindow = 2 days;
        oracleResponseWindow = 1 days;
    }

    // ─── Oracle Registry ─────────────────────────────────────────────────

    /// @notice Register as an oracle by depositing a bond.
    /// @param bondToken The ERC20 token to bond (must meet minOracleBond)
    /// @param bondAmount The amount to bond
    function registerOracle(address bondToken, uint256 bondAmount) external nonReentrant {
        if (oracles[msg.sender].registered) revert OracleAlreadyRegistered();
        if (bondAmount < minOracleBond) revert OracleBondTooLow();

        oracles[msg.sender] = OracleInfo({
            bondAmount: bondAmount,
            bondToken: bondToken,
            registered: true,
            activeTasks: 0,
            tasksCompleted: 0,
            tasksSlashed: 0
        });

        _depositBond(msg.sender, bondToken, bondAmount);

        emit OracleRegistered(msg.sender, bondToken, bondAmount);
    }

    /// @notice Deregister as an oracle and withdraw bond.
    ///         Cannot deregister while assigned to active tasks.
    function deregisterOracle() external nonReentrant {
        OracleInfo storage info = oracles[msg.sender];
        if (!info.registered) revert OracleNotRegistered();
        if (info.activeTasks > 0) revert OracleHasActiveTasks();

        uint256 bondAmount = info.bondAmount;
        address bondToken = info.bondToken;

        // Clear oracle info
        delete oracles[msg.sender];

        _returnBond(msg.sender, bondToken, bondAmount);

        emit OracleDeregistered(msg.sender, bondAmount);
    }

    /// @notice Top up an existing oracle bond (e.g., after partial slash).
    /// @param additionalAmount The additional bond amount to deposit
    function topUpOracleBond(uint256 additionalAmount) external nonReentrant {
        OracleInfo storage info = oracles[msg.sender];
        if (!info.registered) revert OracleNotRegistered();
        if (additionalAmount == 0) revert InvalidAmount();

        info.bondAmount += additionalAmount;
        _depositBond(msg.sender, info.bondToken, additionalAmount);

        emit OracleBondToppedUp(msg.sender, additionalAmount);
    }

    // ─── Protocol Parameter Management ──────────────────────────────────

    /// @notice Update protocol parameters. Only callable by owner.
    function setProtocolParameters(
        uint256 _buyerBondBps,
        uint256 _challengeBondBps,
        uint256 _minOracleBond,
        uint64 _minChallengeWindow,
        uint64 _defaultChallengeWindow,
        uint64 _oracleResponseWindow
    ) external onlyOwner {
        if (_buyerBondBps > 5000) revert InvalidBps(); // max 50%
        if (_challengeBondBps > 5000) revert InvalidBps();
        if (_defaultChallengeWindow < _minChallengeWindow) revert InvalidAmount();

        buyerBondBps = _buyerBondBps;
        challengeBondBps = _challengeBondBps;
        minOracleBond = _minOracleBond;
        minChallengeWindow = _minChallengeWindow;
        defaultChallengeWindow = _defaultChallengeWindow;
        oracleResponseWindow = _oracleResponseWindow;

        emit ProtocolParametersUpdated(
            _buyerBondBps,
            _challengeBondBps,
            _minOracleBond,
            _minChallengeWindow,
            _defaultChallengeWindow,
            _oracleResponseWindow
        );
    }

    // ─── Buyer: Create Task ──────────────────────────────────────────────
    /// @notice Create a code task with hidden test verification.
    ///         Buyer must first:
    ///         1. Call erc20Escrow.doObligation() to create the escrow
    ///         2. Approve PatchMarket to spend buyerBond amount of rewardToken
    ///         The escrow must have expiry >= deadline + oracleResponseWindow + challengeWindow + 1 day buffer.
    function createTask(
        TaskType taskType,
        address rewardToken,
        uint256 rewardAmount,
        bytes32 repoHash,
        bytes32 specHash,
        address oracle,
        bytes32 testHash,
        string calldata encryptedTestCID,
        address[3] calldata challengePanel,
        uint64 deadline,
        uint64 challengeWindow,
        bytes32 escrowUid
    ) external nonReentrant returns (uint256 taskId) {
        if (rewardAmount == 0) revert InvalidAmount();
        if (deadline <= block.timestamp) revert DeadlinePassed();
        if (!oracles[oracle].registered) revert OracleNotRegistered();
        if (testHash == bytes32(0)) revert InvalidTestHash();

        // Validate challenge panel: all non-zero and distinct
        if (challengePanel[0] == address(0) || challengePanel[1] == address(0) || challengePanel[2] == address(0)) {
            revert InvalidChallengePanel();
        }
        if (
            challengePanel[0] == challengePanel[1] || challengePanel[0] == challengePanel[2]
                || challengePanel[1] == challengePanel[2]
        ) revert InvalidChallengePanel();

        // Apply minimum challenge window
        if (challengeWindow == 0) {
            challengeWindow = defaultChallengeWindow;
        }
        if (challengeWindow < minChallengeWindow) {
            challengeWindow = minChallengeWindow;
        }

        // Verify the escrow attestation exists and matches
        Attestation memory escrow = eas.getAttestation(escrowUid);
        require(escrow.uid == escrowUid, "Invalid escrow");
        require(escrow.recipient == msg.sender, "Not escrow owner");

        // Verify escrow expiry covers the full lifecycle
        uint64 minExpiry = deadline + oracleResponseWindow + challengeWindow + 1 days;
        if (escrow.expirationTime > 0 && escrow.expirationTime < minExpiry) {
            revert EscrowExpiryTooSoon();
        }

        // Compute and deposit buyer bond
        uint256 buyerBondAmount = (rewardAmount * buyerBondBps) / 10000;

        taskId = nextTaskId++;

        // Build and cache demand data for oracle decision verification
        bytes memory demandData = abi.encode(taskId, repoHash, specHash);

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
            testHash: testHash,
            encryptedTestCID: encryptedTestCID,
            challengePanel: challengePanel,
            repoHash: repoHash,
            specHash: specHash,
            demandData: demandData,
            deadline: deadline,
            createdAt: uint64(block.timestamp),
            oracleDeadline: 0,
            challengeWindowEnd: 0,
            challengeWindow: challengeWindow,
            buyerBondAmount: buyerBondAmount,
            submissionCount: 0
        });

        // Track active tasks for oracle
        oracles[oracle].activeTasks++;

        // Deposit buyer bond (buyer must have approved PatchMarket)
        if (buyerBondAmount > 0) {
            _depositBond(msg.sender, rewardToken, buyerBondAmount);
        }

        emit TaskCreated(
            taskId,
            msg.sender,
            taskType,
            rewardToken,
            rewardAmount,
            repoHash,
            specHash,
            oracle,
            deadline,
            escrowUid,
            testHash,
            buyerBondAmount
        );
    }

    // ─── Seller: Submit Solution ─────────────────────────────────────────
    /// @notice Submit a code solution for an open task.
    ///         Seller calls stringObligation.doObligation() directly, then registers here.
    ///         Sets the oracle response deadline.
    function submitSolution(uint256 taskId, bytes32 artifactHash, string calldata artifactCID, bytes32 fulfillmentUid)
        external
    {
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
        task.oracleDeadline = uint64(block.timestamp) + oracleResponseWindow;

        // Record current submission
        submissions[taskId] = Submission({
            seller: msg.sender,
            artifactHash: artifactHash,
            artifactCID: artifactCID,
            fulfillmentUid: fulfillmentUid,
            submittedAt: uint64(block.timestamp)
        });

        // Record in submission history
        uint8 idx = task.submissionCount;
        submissionHistory[taskId][idx] = SubmissionRecord({
            seller: msg.sender,
            artifactHash: artifactHash,
            artifactCID: artifactCID,
            fulfillmentUid: fulfillmentUid,
            submittedAt: uint64(block.timestamp),
            wasRejected: false
        });
        task.submissionCount = idx + 1;

        emit SolutionSubmitted(taskId, msg.sender, artifactHash, artifactCID, fulfillmentUid, task.oracleDeadline);
    }

    // ─── Oracle Decision Recording ─────────────────────────────────────
    /// @notice Record the oracle's decision on a submitted task.
    ///         The oracle must have already called trustedOracleArbiter.arbitrate().
    ///         For approval: verified on-chain via checkObligation.
    ///         For rejection: the oracle calls this directly (only the task's oracle can reject).
    /// @param taskId The task to record the decision for
    /// @param approved Whether the oracle approved the submission
    function recordOracleDecision(uint256 taskId, bool approved) external {
        Task storage task = tasks[taskId];
        if (task.status != TaskStatus.Submitted) revert TaskNotSubmitted();

        if (approved) {
            // Verify on-chain: the arbiter must confirm the oracle approved
            Attestation memory fulfillment = eas.getAttestation(task.fulfillmentUid);
            bytes memory fullDemand =
                abi.encode(TrustedOracleArbiter.DemandData({oracle: task.oracle, data: task.demandData}));
            bool arbiterApproved = trustedOracleArbiter.checkObligation(fulfillment, fullDemand, task.escrowUid);
            if (!arbiterApproved) revert OracleDecisionMismatch();

            task.status = TaskStatus.Verified;
        } else {
            // Only the oracle can record a rejection
            require(msg.sender == task.oracle, "Only oracle can reject");
            task.status = TaskStatus.Rejected;

            // Mark submission as rejected in history
            if (task.submissionCount > 0) {
                submissionHistory[taskId][task.submissionCount - 1].wasRejected = true;
            }
        }

        task.challengeWindowEnd = uint64(block.timestamp) + task.challengeWindow;

        emit OracleDecisionRecorded(taskId, approved, task.challengeWindowEnd);
    }

    // ─── Settle Verified Task ────────────────────────────────────────────
    /// @notice After challenge window expires with no challenge on a Verified task,
    ///         seller collects escrow via Alkahest, then calls this to finalize.
    function settleVerified(uint256 taskId) external nonReentrant {
        Task storage task = tasks[taskId];
        if (task.status != TaskStatus.Verified) revert TaskNotVerified();
        if (block.timestamp <= task.challengeWindowEnd) revert ChallengeWindowNotExpired();

        // Verify the escrow has been collected
        Attestation memory escrow = eas.getAttestation(task.escrowUid);
        require(escrow.revocationTime > 0, "Escrow not yet collected");

        task.status = TaskStatus.Settled;

        // Decrement oracle active tasks
        if (oracles[task.oracle].registered) {
            oracles[task.oracle].activeTasks--;
            oracles[task.oracle].tasksCompleted++;
        }

        // Return buyer bond
        if (task.buyerBondAmount > 0) {
            _returnBond(task.buyer, task.rewardToken, task.buyerBondAmount);
            emit BuyerBondReturned(taskId, task.buyer, task.buyerBondAmount);
        }

        emit TaskVerifiedSettled(taskId, task.seller, task.rewardAmount);
    }

    // ─── Finalize Rejection ──────────────────────────────────────────────
    /// @notice After challenge window expires with no challenge on a Rejected task,
    ///         finalize the rejection and reopen the task for new submissions.
    function finalizeRejection(uint256 taskId) external {
        Task storage task = tasks[taskId];
        if (task.status != TaskStatus.Rejected) revert TaskNotRejected();
        if (block.timestamp <= task.challengeWindowEnd) revert ChallengeWindowNotExpired();

        // Reset task for new submissions
        task.seller = address(0);
        task.fulfillmentUid = bytes32(0);
        task.status = TaskStatus.Open;
        task.oracleDeadline = 0;
        task.challengeWindowEnd = 0;

        emit TaskRejectionFinalized(taskId);
        emit TaskReopenedForSubmissions(taskId, task.submissionCount);
    }

    // ─── Oracle Timeout ───────────────────────────────────────────────────

    /// @notice If the oracle fails to respond within the oracle response window,
    ///         anyone can claim timeout. The oracle bond is partially slashed,
    ///         and the task moves to Verified with a challenge window so the buyer
    ///         can still challenge if the code was actually bad.
    function claimOracleTimeout(uint256 taskId) external nonReentrant {
        Task storage task = tasks[taskId];
        if (task.status != TaskStatus.Submitted) revert TaskNotSubmitted();
        if (task.oracleDeadline == 0) revert OracleNotTimedOut();
        if (block.timestamp <= task.oracleDeadline) revert OracleNotTimedOut();

        // Slash oracle bond (partial — up to 10% of oracle's bond as penalty)
        OracleInfo storage oracleInfo = oracles[task.oracle];
        uint256 slashAmount = oracleInfo.bondAmount / 10;
        if (slashAmount > 0) {
            oracleInfo.bondAmount -= slashAmount;
            oracleInfo.tasksSlashed++;
            // Slash goes to the seller as compensation for delay
            _slashBond(task.oracle, task.seller, oracleInfo.bondToken, slashAmount);
            emit OracleSlashed(task.oracle, slashAmount, taskId);
        }

        // Move to Verified with challenge window (gives buyer a chance to challenge)
        task.status = TaskStatus.Verified;
        task.challengeWindowEnd = uint64(block.timestamp) + task.challengeWindow;

        // Record panel override in arbiter so Alkahest escrow can be collected
        // (oracle never approved, so the normal arbiter path would block settlement)
        patchMarketArbiter.approveByPanel(task.fulfillmentUid, task.demandData);

        emit OracleTimeoutClaimed(taskId, msg.sender, task.challengeWindowEnd);
    }

    // ─── Challenge System ─────────────────────────────────────────────────

    uint64 public constant CHALLENGE_REVEAL_DEADLINE = 1 days;
    uint64 public constant PANEL_VOTE_DEADLINE = 3 days;

    /// @notice Challenge an oracle decision. Seller challenges Rejected, buyer challenges Verified.
    ///         Challenger must post a challenge bond and approve PatchMarket for it.
    function challengeDecision(uint256 taskId) external nonReentrant {
        Task storage task = tasks[taskId];

        bool isSellerChallenging;
        if (task.status == TaskStatus.Rejected) {
            if (msg.sender != task.seller) revert NotSeller();
            isSellerChallenging = true;
        } else if (task.status == TaskStatus.Verified) {
            if (msg.sender != task.buyer) revert NotBuyer();
            isSellerChallenging = false;
        } else {
            revert NotChallengeEligible();
        }

        if (block.timestamp > task.challengeWindowEnd) revert ChallengeWindowExpired();

        // Compute and deposit challenge bond
        uint256 challengeBond = (task.rewardAmount * challengeBondBps) / 10000;
        if (challengeBond > 0) {
            _depositBond(msg.sender, task.rewardToken, challengeBond);
        }

        task.status = TaskStatus.Challenged;

        challenges[taskId] = ChallengeInfo({
            challenger: msg.sender,
            bondAmount: challengeBond,
            challengedAt: uint64(block.timestamp),
            revealDeadline: uint64(block.timestamp) + CHALLENGE_REVEAL_DEADLINE,
            panelVoteDeadline: uint64(block.timestamp) + PANEL_VOTE_DEADLINE,
            revealedTestCID: "",
            testRevealed: false,
            wasOriginallyApproved: !isSellerChallenging,
            votesUpholdOriginal: 0,
            votesOverturnOriginal: 0
        });

        emit ChallengeInitiated(taskId, msg.sender, challengeBond, !isSellerChallenging);
    }

    /// @notice Buyer reveals the test file for challenge verification.
    ///         Must match the testHash committed at task creation.
    /// @param taskId The challenged task
    /// @param publicTestCID Public IPFS CID of the test file
    /// @param testFileHash keccak256 of the test file content (must match task.testHash)
    function revealTestFile(uint256 taskId, string calldata publicTestCID, bytes32 testFileHash) external {
        Task storage task = tasks[taskId];
        if (task.status != TaskStatus.Challenged) revert TaskNotChallenged();
        if (msg.sender != task.buyer) revert NotBuyer();
        if (testFileHash != task.testHash) revert TestHashMismatch();

        ChallengeInfo storage challenge = challenges[taskId];
        challenge.revealedTestCID = publicTestCID;
        challenge.testRevealed = true;

        emit TestFileRevealed(taskId, publicTestCID);
    }

    /// @notice Panel member votes on challenge outcome.
    /// @param taskId The challenged task
    /// @param upholdOriginal true = original oracle decision was correct, false = challenger wins
    function submitChallengeVote(uint256 taskId, bool upholdOriginal) external {
        Task storage task = tasks[taskId];
        if (task.status != TaskStatus.Challenged) revert TaskNotChallenged();

        // Verify caller is a panel member
        bool isPanelMember = false;
        for (uint256 i = 0; i < 3; i++) {
            if (task.challengePanel[i] == msg.sender) {
                isPanelMember = true;
                break;
            }
        }
        if (!isPanelMember) revert NotPanelMember();
        if (panelHasVoted[taskId][msg.sender]) revert AlreadyVoted();

        // Test file must be revealed before panel can vote
        ChallengeInfo storage challenge = challenges[taskId];
        if (!challenge.testRevealed) revert TestFileNotRevealed();

        panelHasVoted[taskId][msg.sender] = true;

        if (upholdOriginal) {
            challenge.votesUpholdOriginal++;
        } else {
            challenge.votesOverturnOriginal++;
        }

        emit ChallengeVoteCast(taskId, msg.sender, upholdOriginal);

        // Check for quorum (2 of 3)
        if (challenge.votesUpholdOriginal >= 2) {
            _resolveChallenge(taskId, true);
        } else if (challenge.votesOverturnOriginal >= 2) {
            _resolveChallenge(taskId, false);
        }
    }

    /// @notice If buyer doesn't reveal the test file within the reveal deadline,
    ///         the challenge auto-succeeds for the challenger.
    function resolveUnrevealedChallenge(uint256 taskId) external {
        Task storage task = tasks[taskId];
        if (task.status != TaskStatus.Challenged) revert TaskNotChallenged();

        ChallengeInfo storage challenge = challenges[taskId];
        if (challenge.testRevealed) revert TestFileNotRevealed(); // already revealed, use voting
        if (block.timestamp <= challenge.revealDeadline) revert RevealDeadlineNotPassed();

        // Buyer failed to reveal — challenger wins automatically
        _resolveChallenge(taskId, false);
    }

    /// @notice If panel doesn't reach quorum within the vote deadline,
    ///         the challenge defaults to challenger winning.
    function resolveExpiredChallenge(uint256 taskId) external {
        Task storage task = tasks[taskId];
        if (task.status != TaskStatus.Challenged) revert TaskNotChallenged();

        ChallengeInfo storage challenge = challenges[taskId];
        if (block.timestamp <= challenge.panelVoteDeadline) revert PanelDeadlineNotPassed();

        // Panel failed to reach quorum — challenger wins by default
        _resolveChallenge(taskId, false);
    }

    /// @dev Resolve a challenge. Routes bonds based on outcome.
    /// @param taskId The challenged task
    /// @param originalUpheld true = original oracle decision stands, false = overturned
    function _resolveChallenge(uint256 taskId, bool originalUpheld) internal {
        Task storage task = tasks[taskId];
        ChallengeInfo storage challenge = challenges[taskId];

        address rewardToken = task.rewardToken;
        uint256 challengeBond = challenge.bondAmount;
        address challenger = challenge.challenger;
        bool wasApproved = challenge.wasOriginallyApproved;

        if (originalUpheld) {
            // Challenger loses their bond
            if (wasApproved) {
                // Buyer challenged a Verified task and lost → bond goes to seller
                if (challengeBond > 0) {
                    _slashBond(challenger, task.seller, rewardToken, challengeBond);
                }
                // Task goes back to Verified — settle flow continues
                task.status = TaskStatus.Verified;
                // Reset challenge window so seller can settle
                task.challengeWindowEnd = uint64(block.timestamp) + task.challengeWindow;
            } else {
                // Seller challenged a Rejected task and lost → bond goes to buyer
                if (challengeBond > 0) {
                    _slashBond(challenger, task.buyer, rewardToken, challengeBond);
                }
                task.status = TaskStatus.RejectedFinal;
                // Decrement oracle active tasks
                if (oracles[task.oracle].registered) {
                    oracles[task.oracle].activeTasks--;
                }
            }
        } else {
            // Challenger wins — oracle was wrong
            // Return challenger's bond
            if (challengeBond > 0) {
                _returnBond(challenger, rewardToken, challengeBond);
            }

            // Slash oracle bond (partial — up to challenge bond amount as compensation)
            OracleInfo storage oracleInfo = oracles[task.oracle];
            uint256 oracleSlashAmount = challengeBond < oracleInfo.bondAmount ? challengeBond : oracleInfo.bondAmount;
            if (oracleSlashAmount > 0) {
                oracleInfo.bondAmount -= oracleSlashAmount;
                oracleInfo.tasksSlashed++;
                _slashBond(task.oracle, challenger, oracleInfo.bondToken, oracleSlashAmount);
                emit OracleSlashed(task.oracle, oracleSlashAmount, taskId);
            }

            if (wasApproved) {
                // Oracle approved but was overturned → task should not have been approved
                // Buyer bond returned, task goes to RejectedFinal
                if (task.buyerBondAmount > 0) {
                    _returnBond(task.buyer, rewardToken, task.buyerBondAmount);
                    emit BuyerBondReturned(taskId, task.buyer, task.buyerBondAmount);
                }
                task.status = TaskStatus.RejectedFinal;
                if (oracles[task.oracle].registered) {
                    oracles[task.oracle].activeTasks--;
                }
            } else {
                // Oracle rejected but was overturned → seller was right
                // Task goes to Verified, seller can settle after new challenge window
                task.status = TaskStatus.Verified;
                task.challengeWindowEnd = uint64(block.timestamp) + task.challengeWindow;

                // Record panel override in arbiter so Alkahest escrow can be collected
                patchMarketArbiter.approveByPanel(task.fulfillmentUid, task.demandData);
            }
        }

        emit ChallengeResolved(taskId, originalUpheld, challenger, challengeBond);
    }

    // ─── Legacy: Mark Settled (backward compat for direct arbiter flow) ──
    /// @notice After oracle arbitration, seller claims escrow via erc20Escrow.collectEscrow() directly.
    ///         Then calls this to update marketplace state.
    ///         NOTE: For the v2 flow, use recordOracleDecision() + settleVerified() instead.
    function markSettled(uint256 taskId) external {
        Task storage task = tasks[taskId];
        if (task.status != TaskStatus.Submitted) revert TaskNotSubmitted();
        if (msg.sender != task.seller) revert NotSeller();

        // Verify the escrow has been collected (attestation should be revoked)
        Attestation memory escrow = eas.getAttestation(task.escrowUid);
        require(escrow.revocationTime > 0, "Escrow not yet settled");

        task.status = TaskStatus.Settled;

        // Decrement oracle active tasks
        if (oracles[task.oracle].registered) {
            oracles[task.oracle].activeTasks--;
            oracles[task.oracle].tasksCompleted++;
        }

        // Return buyer bond
        if (task.buyerBondAmount > 0) {
            _returnBond(task.buyer, task.rewardToken, task.buyerBondAmount);
            emit BuyerBondReturned(taskId, task.buyer, task.buyerBondAmount);
        }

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

        // Decrement oracle active tasks
        if (oracles[task.oracle].registered) {
            oracles[task.oracle].activeTasks--;
        }

        // Return buyer bond
        if (task.buyerBondAmount > 0) {
            _returnBond(task.buyer, task.rewardToken, task.buyerBondAmount);
            emit BuyerBondReturned(taskId, task.buyer, task.buyerBondAmount);
        }

        emit TaskExpiredReclaimed(taskId, task.buyer);
    }

    // ─── View Functions ──────────────────────────────────────────────────
    function getTask(uint256 taskId) external view returns (Task memory) {
        return tasks[taskId];
    }

    function getSubmission(uint256 taskId) external view returns (Submission memory) {
        return submissions[taskId];
    }

    function getSubmissionRecord(uint256 taskId, uint256 index) external view returns (SubmissionRecord memory) {
        return submissionHistory[taskId][index];
    }

    function getTaskCount() external view returns (uint256) {
        return nextTaskId;
    }

    function getOracleInfo(address oracle) external view returns (OracleInfo memory) {
        return oracles[oracle];
    }

    function getChallengeInfo(uint256 taskId) external view returns (ChallengeInfo memory) {
        return challenges[taskId];
    }

    // ─── Helpers for building Alkahest demands ───────────────────────────
    /// @notice Encode the TrustedOracleArbiter demand data for a code task
    function encodeDemand(uint256 taskId, bytes32 repoHash, bytes32 specHash, address oracle)
        external
        pure
        returns (bytes memory)
    {
        return
            abi.encode(TrustedOracleArbiter.DemandData({oracle: oracle, data: abi.encode(taskId, repoHash, specHash)}));
    }

    // ─── Internal Bond Helpers ───────────────────────────────────────────

    /// @dev Transfer tokens from `from` into this contract as a bond deposit.
    function _depositBond(address from, address token, uint256 amount) internal {
        IERC20(token).safeTransferFrom(from, address(this), amount);
        emit BondDeposited(from, token, amount);
    }

    /// @dev Return bonded tokens from this contract to `to`.
    function _returnBond(address to, address token, uint256 amount) internal {
        IERC20(token).safeTransfer(to, amount);
        emit BondReturned(to, token, amount);
    }

    /// @dev Slash bonded tokens: transfer from this contract to `to` (the beneficiary).
    function _slashBond(address from, address to, address token, uint256 amount) internal {
        IERC20(token).safeTransfer(to, amount);
        emit BondSlashed(from, to, token, amount);
    }
}
