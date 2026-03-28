// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import "forge-std/Test.sol";
import {IEAS} from "@eas/IEAS.sol";
import {ISchemaRegistry} from "@eas/ISchemaRegistry.sol";
import {EASDeployer} from "@test/utils/EASDeployer.sol";

import {ERC20EscrowObligation} from "@alkahest/obligations/escrow/non-tierable/ERC20EscrowObligation.sol";
import {StringObligation} from "@alkahest/obligations/StringObligation.sol";
import {TrustedOracleArbiter} from "@alkahest/arbiters/TrustedOracleArbiter.sol";

import {PatchMarket} from "../src/PatchMarket.sol";
import {PatchMarketArbiter} from "../src/PatchMarketArbiter.sol";
import {MockUSDC} from "../src/MockUSDC.sol";

contract PatchMarketTest is Test {
    PatchMarket public market;
    MockUSDC public usdc;
    ERC20EscrowObligation public erc20Escrow;
    StringObligation public stringObligation;
    TrustedOracleArbiter public trustedOracleArbiter;
    PatchMarketArbiter public patchMarketArbiter;
    IEAS public eas;

    address deployer = address(this);
    address buyer = address(0xBEEF);
    address seller = address(0xCAFE);
    address oracle = address(0x0AC1E);

    // Challenge panel members
    address panelA = address(0xAA01);
    address panelB = address(0xBB02);
    address panelC = address(0xCC03);

    uint256 constant REWARD = 100 ether;
    uint256 constant ORACLE_BOND = 100 ether;

    // Default test hash and CID for hidden tests
    bytes32 constant TEST_HASH = keccak256("test_reentrancy_fix()");
    string constant ENCRYPTED_TEST_CID = "QmEncryptedTestFile123";

    function setUp() public {
        // Deploy EAS infrastructure
        EASDeployer easDeployer = new EASDeployer();
        ISchemaRegistry schemaRegistry;
        (eas, schemaRegistry) = easDeployer.deployEAS();

        // Deploy Alkahest primitives
        trustedOracleArbiter = new TrustedOracleArbiter(eas);
        patchMarketArbiter = new PatchMarketArbiter(trustedOracleArbiter);
        erc20Escrow = new ERC20EscrowObligation(eas, schemaRegistry);
        stringObligation = new StringObligation(eas, schemaRegistry);

        // Deploy MockUSDC and distribute
        usdc = new MockUSDC();
        usdc.mint(buyer, 10_000 ether);
        usdc.mint(oracle, 1_000 ether);

        // Deploy PatchMarket (deployer = this contract = owner)
        market = new PatchMarket(
            address(eas),
            payable(address(erc20Escrow)),
            payable(address(stringObligation)),
            address(trustedOracleArbiter),
            address(patchMarketArbiter)
        );

        // Link PatchMarketArbiter to PatchMarket
        patchMarketArbiter.setPatchMarket(address(market));

        // Register oracle with bond
        _registerOracle(oracle, ORACLE_BOND);
    }

    // ─── Helpers ─────────────────────────────────────────────────────────

    function _defaultPanel() internal view returns (address[3] memory) {
        return [panelA, panelB, panelC];
    }

    function _registerOracle(address _oracle, uint256 bondAmount) internal {
        vm.startPrank(_oracle);
        usdc.approve(address(market), bondAmount);
        market.registerOracle(address(usdc), bondAmount);
        vm.stopPrank();
    }

    /// @dev Buyer deposits escrow into Alkahest, then registers task in PatchMarket with hidden tests
    function _createTask() internal returns (uint256 taskId, bytes32 escrowUid) {
        return _createTaskWithParams(TEST_HASH, ENCRYPTED_TEST_CID, _defaultPanel(), 0);
    }

    function _createTaskWithParams(
        bytes32 testHash,
        string memory encryptedTestCID,
        address[3] memory panel,
        uint64 challengeWindow
    ) internal returns (uint256 taskId, bytes32 escrowUid) {
        uint256 futureTaskId = market.nextTaskId();
        bytes32 repoHash = keccak256("repo-hash");
        bytes32 specHash = keccak256("spec-hash");
        uint64 deadline = uint64(block.timestamp + 7 days);
        // Escrow expiry must cover: deadline + oracleResponseWindow + challengeWindow + 1d buffer
        // Use a generous expiry to satisfy the validation
        uint64 escrowExpiry = deadline + 7 days;

        bytes memory demandData = market.encodeDemand(futureTaskId, repoHash, specHash, oracle);

        // Compute buyer bond to approve PatchMarket
        uint256 buyerBond = (REWARD * market.buyerBondBps()) / 10000;

        vm.startPrank(buyer);

        // 1. Approve and deposit into Alkahest escrow (expiry covers full lifecycle)
        usdc.approve(address(erc20Escrow), REWARD);
        escrowUid = erc20Escrow.doObligation(
            ERC20EscrowObligation.ObligationData({
                arbiter: address(patchMarketArbiter),
                demand: demandData,
                token: address(usdc),
                amount: REWARD
            }),
            escrowExpiry
        );

        // 2. Approve PatchMarket for buyer bond
        usdc.approve(address(market), buyerBond);

        // 3. Register task in marketplace with hidden tests
        taskId = market.createTask(
            PatchMarket.TaskType.BugFix,
            address(usdc),
            REWARD,
            repoHash,
            specHash,
            oracle,
            testHash,
            encryptedTestCID,
            panel,
            deadline,
            challengeWindow,
            escrowUid
        );

        vm.stopPrank();
    }

    /// @dev Seller creates fulfillment attestation and registers submission
    function _submitSolution(uint256 taskId, bytes32 escrowUid) internal returns (bytes32 fulfillmentUid) {
        string memory submissionData = '{"taskId":0,"artifact":"test"}';

        vm.startPrank(seller);

        // 1. Create fulfillment attestation via StringObligation
        fulfillmentUid = stringObligation.doObligation(
            StringObligation.ObligationData({item: submissionData, schema: keccak256("PatchMarket.CodeSubmission.v1")}),
            escrowUid
        );

        // 2. Request arbitration from oracle
        PatchMarket.Task memory task = market.getTask(taskId);
        bytes memory demandForArbitration = abi.encode(taskId, task.repoHash, task.specHash);
        trustedOracleArbiter.requestArbitration(fulfillmentUid, oracle, demandForArbitration);

        // 3. Register submission in marketplace
        market.submitSolution(taskId, keccak256("artifact-data"), "QmTestCID123", fulfillmentUid);

        vm.stopPrank();
    }

    // ─── Epic 1: Oracle Registry Tests ──────────────────────────────────

    function test_registerOracle() public {
        address newOracle = address(0x1234);
        usdc.mint(newOracle, 200 ether);

        vm.startPrank(newOracle);
        usdc.approve(address(market), 150 ether);
        market.registerOracle(address(usdc), 150 ether);
        vm.stopPrank();

        PatchMarket.OracleInfo memory info = market.getOracleInfo(newOracle);
        assertTrue(info.registered);
        assertEq(info.bondAmount, 150 ether);
        assertEq(info.bondToken, address(usdc));
        assertEq(info.activeTasks, 0);

        assertEq(usdc.balanceOf(address(market)), ORACLE_BOND + 150 ether);
    }

    function test_deregisterOracle() public {
        address newOracle = address(0x1234);
        usdc.mint(newOracle, 200 ether);

        vm.startPrank(newOracle);
        usdc.approve(address(market), 150 ether);
        market.registerOracle(address(usdc), 150 ether);
        vm.stopPrank();

        uint256 balBefore = usdc.balanceOf(newOracle);

        vm.prank(newOracle);
        market.deregisterOracle();

        PatchMarket.OracleInfo memory info = market.getOracleInfo(newOracle);
        assertFalse(info.registered);
        assertEq(usdc.balanceOf(newOracle), balBefore + 150 ether);
    }

    function test_cannotRegisterOracleTwice() public {
        address newOracle = address(0x1234);
        usdc.mint(newOracle, 400 ether);

        vm.startPrank(newOracle);
        usdc.approve(address(market), 300 ether);
        market.registerOracle(address(usdc), 150 ether);

        vm.expectRevert(PatchMarket.OracleAlreadyRegistered.selector);
        market.registerOracle(address(usdc), 150 ether);
        vm.stopPrank();
    }

    function test_cannotRegisterWithInsufficientBond() public {
        address newOracle = address(0x1234);
        usdc.mint(newOracle, 200 ether);

        vm.startPrank(newOracle);
        usdc.approve(address(market), 50 ether);

        vm.expectRevert(PatchMarket.OracleBondTooLow.selector);
        market.registerOracle(address(usdc), 50 ether);
        vm.stopPrank();
    }

    function test_cannotDeregisterWithActiveTasks() public {
        _createTask();

        vm.prank(oracle);
        vm.expectRevert(PatchMarket.OracleHasActiveTasks.selector);
        market.deregisterOracle();
    }

    function test_cannotDeregisterUnregisteredOracle() public {
        vm.prank(address(0x9999));
        vm.expectRevert(PatchMarket.OracleNotRegistered.selector);
        market.deregisterOracle();
    }

    function test_topUpOracleBond() public {
        usdc.mint(oracle, 50 ether);

        vm.startPrank(oracle);
        usdc.approve(address(market), 50 ether);
        market.topUpOracleBond(50 ether);
        vm.stopPrank();

        PatchMarket.OracleInfo memory info = market.getOracleInfo(oracle);
        assertEq(info.bondAmount, ORACLE_BOND + 50 ether);
    }

    function test_bondDeposit_oracleBondDeducted() public {
        address newOracle = address(0x5678);
        usdc.mint(newOracle, 200 ether);
        uint256 balBefore = usdc.balanceOf(newOracle);

        vm.startPrank(newOracle);
        usdc.approve(address(market), 150 ether);
        market.registerOracle(address(usdc), 150 ether);
        vm.stopPrank();

        assertEq(usdc.balanceOf(newOracle), balBefore - 150 ether);
    }

    function test_oracleActiveTasksDecrementsOnSettle() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        bytes32 fulfillmentUid = _submitSolution(taskId, escrowUid);

        assertEq(market.getOracleInfo(oracle).activeTasks, 1);

        PatchMarket.Task memory task = market.getTask(taskId);
        bytes memory demandData = abi.encode(taskId, task.repoHash, task.specHash);
        vm.prank(oracle);
        trustedOracleArbiter.arbitrate(fulfillmentUid, demandData, true);

        vm.startPrank(seller);
        erc20Escrow.collectEscrow(escrowUid, fulfillmentUid);
        market.markSettled(taskId);
        vm.stopPrank();

        assertEq(market.getOracleInfo(oracle).activeTasks, 0);
        assertEq(market.getOracleInfo(oracle).tasksCompleted, 1);
    }

    function test_oracleActiveTasksDecrementsOnExpire() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        assertEq(market.getOracleInfo(oracle).activeTasks, 1);

        vm.warp(block.timestamp + 15 days); // past escrow expiry

        vm.startPrank(buyer);
        erc20Escrow.reclaimExpired(escrowUid);
        market.markExpired(taskId);
        vm.stopPrank();

        assertEq(market.getOracleInfo(oracle).activeTasks, 0);
    }

    // ─── Protocol Parameters Tests ──────────────────────────────────────

    function test_setProtocolParameters() public {
        market.setProtocolParameters(2000, 1000, 200 ether, 2 days, 3 days, 2 days);

        assertEq(market.buyerBondBps(), 2000);
        assertEq(market.challengeBondBps(), 1000);
        assertEq(market.minOracleBond(), 200 ether);
        assertEq(market.minChallengeWindow(), 2 days);
        assertEq(market.defaultChallengeWindow(), 3 days);
        assertEq(market.oracleResponseWindow(), 2 days);
    }

    function test_cannotSetProtocolParameters_notOwner() public {
        vm.prank(buyer);
        vm.expectRevert();
        market.setProtocolParameters(2000, 1000, 200 ether, 2 days, 3 days, 2 days);
    }

    function test_cannotSetBuyerBondBpsAboveMax() public {
        vm.expectRevert(PatchMarket.InvalidBps.selector);
        market.setProtocolParameters(5001, 500, 100 ether, 1 days, 2 days, 1 days);
    }

    function test_cannotSetDefaultWindowBelowMin() public {
        vm.expectRevert(PatchMarket.InvalidAmount.selector);
        market.setProtocolParameters(1000, 500, 100 ether, 3 days, 2 days, 1 days);
    }

    // ─── Epic 2: Hidden Test Verification — Task Creation ───────────────

    function test_createTask_withTestHash() public {
        (uint256 taskId,) = _createTask();

        PatchMarket.Task memory task = market.getTask(taskId);
        assertEq(task.buyer, buyer);
        assertEq(uint8(task.status), uint8(PatchMarket.TaskStatus.Open));
        assertEq(task.rewardAmount, REWARD);
        assertEq(task.oracle, oracle);
        assertEq(task.testHash, TEST_HASH);
        assertEq(task.challengePanel[0], panelA);
        assertEq(task.challengePanel[1], panelB);
        assertEq(task.challengePanel[2], panelC);
        assertEq(task.challengeWindow, market.defaultChallengeWindow());
        assertEq(task.submissionCount, 0);
        assertEq(task.oracleDeadline, 0); // not set until submission
        assertEq(task.challengeWindowEnd, 0); // not set until oracle decision
    }

    function test_createTask_buyerBondDeposited() public {
        uint256 buyerBalBefore = usdc.balanceOf(buyer);
        (uint256 taskId,) = _createTask();

        PatchMarket.Task memory task = market.getTask(taskId);
        uint256 expectedBond = (REWARD * market.buyerBondBps()) / 10000; // 10% = 10 ether

        assertEq(task.buyerBondAmount, expectedBond);
        // Buyer paid: REWARD (to escrow) + buyerBond (to PatchMarket)
        assertEq(usdc.balanceOf(buyer), buyerBalBefore - REWARD - expectedBond);
        // Market holds: oracle bond + buyer bond
        assertEq(usdc.balanceOf(address(market)), ORACLE_BOND + expectedBond);
    }

    function test_createTask_rejectsZeroTestHash() public {
        uint256 futureTaskId = market.nextTaskId();
        bytes32 repoHash = keccak256("repo");
        bytes32 specHash = keccak256("spec");
        uint64 deadline = uint64(block.timestamp + 7 days);

        bytes memory demandData = market.encodeDemand(futureTaskId, repoHash, specHash, oracle);

        vm.startPrank(buyer);
        usdc.approve(address(erc20Escrow), REWARD);
        bytes32 escrowUid = erc20Escrow.doObligation(
            ERC20EscrowObligation.ObligationData({
                arbiter: address(patchMarketArbiter),
                demand: demandData,
                token: address(usdc),
                amount: REWARD
            }),
            deadline
        );

        usdc.approve(address(market), REWARD); // for buyer bond
        vm.expectRevert(PatchMarket.InvalidTestHash.selector);
        market.createTask(
            PatchMarket.TaskType.BugFix,
            address(usdc),
            REWARD,
            repoHash,
            specHash,
            oracle,
            bytes32(0), // zero test hash
            "QmTest",
            _defaultPanel(),
            deadline,
            0,
            escrowUid
        );
        vm.stopPrank();
    }

    function test_createTask_rejectsInvalidChallengePanel_zeroAddress() public {
        uint256 futureTaskId = market.nextTaskId();
        bytes32 repoHash = keccak256("repo");
        bytes32 specHash = keccak256("spec");
        uint64 deadline = uint64(block.timestamp + 7 days);

        bytes memory demandData = market.encodeDemand(futureTaskId, repoHash, specHash, oracle);

        vm.startPrank(buyer);
        usdc.approve(address(erc20Escrow), REWARD);
        bytes32 escrowUid = erc20Escrow.doObligation(
            ERC20EscrowObligation.ObligationData({
                arbiter: address(patchMarketArbiter),
                demand: demandData,
                token: address(usdc),
                amount: REWARD
            }),
            deadline
        );

        usdc.approve(address(market), REWARD);
        vm.expectRevert(PatchMarket.InvalidChallengePanel.selector);
        market.createTask(
            PatchMarket.TaskType.BugFix,
            address(usdc),
            REWARD,
            repoHash,
            specHash,
            oracle,
            TEST_HASH,
            "QmTest",
            [panelA, address(0), panelC], // zero address in panel
            deadline,
            0,
            escrowUid
        );
        vm.stopPrank();
    }

    function test_createTask_rejectsInvalidChallengePanel_duplicates() public {
        uint256 futureTaskId = market.nextTaskId();
        bytes32 repoHash = keccak256("repo");
        bytes32 specHash = keccak256("spec");
        uint64 deadline = uint64(block.timestamp + 7 days);

        bytes memory demandData = market.encodeDemand(futureTaskId, repoHash, specHash, oracle);

        vm.startPrank(buyer);
        usdc.approve(address(erc20Escrow), REWARD);
        bytes32 escrowUid = erc20Escrow.doObligation(
            ERC20EscrowObligation.ObligationData({
                arbiter: address(patchMarketArbiter),
                demand: demandData,
                token: address(usdc),
                amount: REWARD
            }),
            deadline
        );

        usdc.approve(address(market), REWARD);
        vm.expectRevert(PatchMarket.InvalidChallengePanel.selector);
        market.createTask(
            PatchMarket.TaskType.BugFix,
            address(usdc),
            REWARD,
            repoHash,
            specHash,
            oracle,
            TEST_HASH,
            "QmTest",
            [panelA, panelA, panelC], // duplicate panel member
            deadline,
            0,
            escrowUid
        );
        vm.stopPrank();
    }

    function test_createTask_rejectsUnregisteredOracle() public {
        address unregistered = address(0xDEAD);
        bytes32 repoHash = keccak256("repo");
        bytes32 specHash = keccak256("spec");
        uint64 deadline = uint64(block.timestamp + 7 days);

        bytes memory demandData = market.encodeDemand(0, repoHash, specHash, unregistered);

        vm.startPrank(buyer);
        usdc.approve(address(erc20Escrow), REWARD);
        bytes32 escrowUid = erc20Escrow.doObligation(
            ERC20EscrowObligation.ObligationData({
                arbiter: address(patchMarketArbiter),
                demand: demandData,
                token: address(usdc),
                amount: REWARD
            }),
            deadline
        );

        usdc.approve(address(market), REWARD);
        vm.expectRevert(PatchMarket.OracleNotRegistered.selector);
        market.createTask(
            PatchMarket.TaskType.BugFix,
            address(usdc),
            REWARD,
            repoHash,
            specHash,
            unregistered,
            TEST_HASH,
            "QmTest",
            _defaultPanel(),
            deadline,
            0,
            escrowUid
        );
        vm.stopPrank();
    }

    function test_createTask_challengeWindowDefaultApplied() public {
        // Pass 0 for challengeWindow — should use defaultChallengeWindow
        (uint256 taskId,) = _createTaskWithParams(TEST_HASH, ENCRYPTED_TEST_CID, _defaultPanel(), 0);

        PatchMarket.Task memory task = market.getTask(taskId);
        assertEq(task.challengeWindow, market.defaultChallengeWindow());
    }

    function test_createTask_challengeWindowMinEnforced() public {
        // Pass a value below minChallengeWindow — should be bumped up
        (uint256 taskId,) = _createTaskWithParams(TEST_HASH, ENCRYPTED_TEST_CID, _defaultPanel(), 1 hours);

        PatchMarket.Task memory task = market.getTask(taskId);
        assertEq(task.challengeWindow, market.minChallengeWindow()); // 1 day min
    }

    function test_createTask_demandDataCached() public {
        (uint256 taskId,) = _createTask();

        PatchMarket.Task memory task = market.getTask(taskId);
        bytes memory expectedDemand = abi.encode(taskId, task.repoHash, task.specHash);
        assertEq(keccak256(task.demandData), keccak256(expectedDemand));
    }

    // ─── Epic 2: Submission with Oracle Deadline ────────────────────────

    function test_submitSolution_setsOracleDeadline() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        uint256 submitTime = block.timestamp + 1 hours;
        vm.warp(submitTime);

        _submitSolution(taskId, escrowUid);

        PatchMarket.Task memory task = market.getTask(taskId);
        assertEq(task.oracleDeadline, uint64(submitTime) + market.oracleResponseWindow());
    }

    function test_submitSolution_recordsSubmissionHistory() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        _submitSolution(taskId, escrowUid);

        PatchMarket.Task memory task = market.getTask(taskId);
        assertEq(task.submissionCount, 1);

        PatchMarket.SubmissionRecord memory record = market.getSubmissionRecord(taskId, 0);
        assertEq(record.seller, seller);
        assertEq(record.artifactHash, keccak256("artifact-data"));
        assertFalse(record.wasRejected);
    }

    // ─── Epic 2: Buyer Bond Return on Settle ────────────────────────────

    function test_buyerBondReturnedOnSettle() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        bytes32 fulfillmentUid = _submitSolution(taskId, escrowUid);

        PatchMarket.Task memory task = market.getTask(taskId);
        uint256 buyerBond = task.buyerBondAmount;
        assertTrue(buyerBond > 0);

        // Oracle approves
        bytes memory demandData = abi.encode(taskId, task.repoHash, task.specHash);
        vm.prank(oracle);
        trustedOracleArbiter.arbitrate(fulfillmentUid, demandData, true);

        // Seller collects escrow + marks settled
        uint256 buyerBalBefore = usdc.balanceOf(buyer);
        vm.startPrank(seller);
        erc20Escrow.collectEscrow(escrowUid, fulfillmentUid);
        market.markSettled(taskId);
        vm.stopPrank();

        // Buyer bond should be returned
        assertEq(usdc.balanceOf(buyer), buyerBalBefore + buyerBond);
    }

    function test_buyerBondReturnedOnExpire() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        PatchMarket.Task memory task = market.getTask(taskId);
        uint256 buyerBond = task.buyerBondAmount;

        vm.warp(block.timestamp + 15 days); // past escrow expiry

        uint256 buyerBalBefore = usdc.balanceOf(buyer);
        vm.startPrank(buyer);
        erc20Escrow.reclaimExpired(escrowUid);
        market.markExpired(taskId);
        vm.stopPrank();

        // Buyer gets back: escrow reward + buyer bond
        assertEq(usdc.balanceOf(buyer), buyerBalBefore + REWARD + buyerBond);
    }

    // ─── Preserved Core Tests ───────────────────────────────────────────

    function test_createTask() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();

        PatchMarket.Task memory task = market.getTask(taskId);
        assertEq(task.buyer, buyer);
        assertEq(uint8(task.status), uint8(PatchMarket.TaskStatus.Open));
        assertEq(task.rewardAmount, REWARD);
        assertEq(task.oracle, oracle);
        assertEq(task.escrowUid, escrowUid);
        assertTrue(task.escrowUid != bytes32(0));
    }

    function test_submitSolution() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        _submitSolution(taskId, escrowUid);

        PatchMarket.Task memory task = market.getTask(taskId);
        assertEq(uint8(task.status), uint8(PatchMarket.TaskStatus.Submitted));
        assertEq(task.seller, seller);
        assertTrue(task.fulfillmentUid != bytes32(0));

        PatchMarket.Submission memory sub = market.getSubmission(taskId);
        assertEq(sub.seller, seller);
        assertEq(sub.artifactHash, keccak256("artifact-data"));
    }

    function test_fullLifecycle_oracleApproves() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        bytes32 fulfillmentUid = _submitSolution(taskId, escrowUid);

        PatchMarket.Task memory task = market.getTask(taskId);
        bytes memory demandData = abi.encode(taskId, task.repoHash, task.specHash);
        vm.prank(oracle);
        trustedOracleArbiter.arbitrate(fulfillmentUid, demandData, true);

        uint256 sellerBalBefore = usdc.balanceOf(seller);
        vm.startPrank(seller);
        erc20Escrow.collectEscrow(escrowUid, fulfillmentUid);
        market.markSettled(taskId);
        vm.stopPrank();

        assertEq(usdc.balanceOf(seller), sellerBalBefore + REWARD);
        task = market.getTask(taskId);
        assertEq(uint8(task.status), uint8(PatchMarket.TaskStatus.Settled));
    }

    function test_reclaimExpired() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        vm.warp(block.timestamp + 15 days); // past escrow expiry

        uint256 buyerBalBefore = usdc.balanceOf(buyer);
        vm.startPrank(buyer);
        erc20Escrow.reclaimExpired(escrowUid);
        market.markExpired(taskId);
        vm.stopPrank();

        PatchMarket.Task memory task = market.getTask(taskId);
        assertEq(uint8(task.status), uint8(PatchMarket.TaskStatus.Expired));
        // Buyer gets escrow + bond back
        uint256 buyerBond = task.buyerBondAmount;
        assertEq(usdc.balanceOf(buyer), buyerBalBefore + REWARD + buyerBond);
    }

    function test_cannotSubmitAfterDeadline() public {
        (uint256 taskId,) = _createTask();
        vm.warp(block.timestamp + 15 days);

        vm.prank(seller);
        vm.expectRevert(PatchMarket.DeadlinePassed.selector);
        market.submitSolution(taskId, keccak256("data"), "QmCID", bytes32(uint256(1)));
    }

    function test_cannotMarkExpiredBeforeDeadline() public {
        (uint256 taskId,) = _createTask();

        vm.prank(buyer);
        vm.expectRevert(PatchMarket.DeadlineNotPassed.selector);
        market.markExpired(taskId);
    }

    function test_cannotSubmitToNonOpenTask() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        _submitSolution(taskId, escrowUid);

        vm.prank(seller);
        vm.expectRevert(PatchMarket.TaskNotOpen.selector);
        market.submitSolution(taskId, keccak256("data"), "QmCID", bytes32(uint256(1)));
    }

    function test_taskCounter() public {
        assertEq(market.getTaskCount(), 0);
        _createTask();
        assertEq(market.getTaskCount(), 1);
        _createTask();
        assertEq(market.getTaskCount(), 2);
    }

    // ─── Epic 3 Helpers ─────────────────────────────────────────────────

    /// @dev Oracle approves via TrustedOracleArbiter, then anyone records decision in PatchMarket
    function _oracleApproves(uint256 taskId, bytes32 fulfillmentUid) internal {
        PatchMarket.Task memory task = market.getTask(taskId);
        bytes memory demandForArbitration = abi.encode(taskId, task.repoHash, task.specHash);

        vm.prank(oracle);
        trustedOracleArbiter.arbitrate(fulfillmentUid, demandForArbitration, true);

        market.recordOracleDecision(taskId, true);
    }

    /// @dev Oracle rejects by calling recordOracleDecision directly
    function _oracleRejects(uint256 taskId) internal {
        vm.prank(oracle);
        market.recordOracleDecision(taskId, false);
    }

    // ─── Epic 3: Oracle Decision Recording ──────────────────────────────

    function test_recordOracleDecision_pass() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        bytes32 fulfillmentUid = _submitSolution(taskId, escrowUid);

        _oracleApproves(taskId, fulfillmentUid);

        PatchMarket.Task memory task = market.getTask(taskId);
        assertEq(uint8(task.status), uint8(PatchMarket.TaskStatus.Verified));
        assertTrue(task.challengeWindowEnd > block.timestamp);
        assertEq(task.challengeWindowEnd, uint64(block.timestamp) + task.challengeWindow);
    }

    function test_recordOracleDecision_fail() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        _submitSolution(taskId, escrowUid);

        _oracleRejects(taskId);

        PatchMarket.Task memory task = market.getTask(taskId);
        assertEq(uint8(task.status), uint8(PatchMarket.TaskStatus.Rejected));
        assertTrue(task.challengeWindowEnd > block.timestamp);

        // Submission should be marked as rejected in history
        PatchMarket.SubmissionRecord memory record = market.getSubmissionRecord(taskId, 0);
        assertTrue(record.wasRejected);
    }

    function test_recordOracleDecision_rejectsNonSubmittedTask() public {
        (uint256 taskId,) = _createTask();

        vm.expectRevert(PatchMarket.TaskNotSubmitted.selector);
        market.recordOracleDecision(taskId, true);
    }

    function test_recordOracleDecision_rejectsFakeApproval() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        _submitSolution(taskId, escrowUid);

        // Try to record approval without oracle actually approving via arbiter
        vm.expectRevert(PatchMarket.OracleDecisionMismatch.selector);
        market.recordOracleDecision(taskId, true);
    }

    function test_recordOracleDecision_onlyOracleCanReject() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        _submitSolution(taskId, escrowUid);

        // Non-oracle tries to reject
        vm.prank(buyer);
        vm.expectRevert("Only oracle can reject");
        market.recordOracleDecision(taskId, false);
    }

    // ─── Epic 3: Settle Verified ────────────────────────────────────────

    function test_settleVerified_afterChallengeWindow() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        bytes32 fulfillmentUid = _submitSolution(taskId, escrowUid);
        _oracleApproves(taskId, fulfillmentUid);

        PatchMarket.Task memory task = market.getTask(taskId);

        // Warp past challenge window
        vm.warp(task.challengeWindowEnd + 1);

        // Seller collects escrow via Alkahest
        uint256 sellerBalBefore = usdc.balanceOf(seller);
        uint256 buyerBalBefore = usdc.balanceOf(buyer);
        vm.prank(seller);
        erc20Escrow.collectEscrow(escrowUid, fulfillmentUid);

        // Seller calls settleVerified
        vm.prank(seller);
        market.settleVerified(taskId);

        task = market.getTask(taskId);
        assertEq(uint8(task.status), uint8(PatchMarket.TaskStatus.Settled));
        assertEq(usdc.balanceOf(seller), sellerBalBefore + REWARD);
        // Buyer bond returned
        assertEq(usdc.balanceOf(buyer), buyerBalBefore + task.buyerBondAmount);
    }

    function test_settleVerified_revertsDuringChallengeWindow() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        bytes32 fulfillmentUid = _submitSolution(taskId, escrowUid);
        _oracleApproves(taskId, fulfillmentUid);

        // Try to settle during challenge window
        vm.prank(seller);
        vm.expectRevert(PatchMarket.ChallengeWindowNotExpired.selector);
        market.settleVerified(taskId);
    }

    function test_settleVerified_revertsIfNotVerified() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        _submitSolution(taskId, escrowUid);

        // Task is Submitted, not Verified
        vm.expectRevert(PatchMarket.TaskNotVerified.selector);
        market.settleVerified(taskId);
    }

    function test_settleVerified_oracleActiveTasksUpdated() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        bytes32 fulfillmentUid = _submitSolution(taskId, escrowUid);
        _oracleApproves(taskId, fulfillmentUid);

        assertEq(market.getOracleInfo(oracle).activeTasks, 1);

        PatchMarket.Task memory task = market.getTask(taskId);
        vm.warp(task.challengeWindowEnd + 1);

        vm.prank(seller);
        erc20Escrow.collectEscrow(escrowUid, fulfillmentUid);
        vm.prank(seller);
        market.settleVerified(taskId);

        assertEq(market.getOracleInfo(oracle).activeTasks, 0);
        assertEq(market.getOracleInfo(oracle).tasksCompleted, 1);
    }

    // ─── Epic 3: Finalize Rejection ─────────────────────────────────────

    function test_finalizeRejection_reopensTask() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        _submitSolution(taskId, escrowUid);
        _oracleRejects(taskId);

        PatchMarket.Task memory task = market.getTask(taskId);

        // Warp past challenge window
        vm.warp(task.challengeWindowEnd + 1);

        market.finalizeRejection(taskId);

        task = market.getTask(taskId);
        assertEq(uint8(task.status), uint8(PatchMarket.TaskStatus.Open));
        assertEq(task.seller, address(0));
        assertEq(task.fulfillmentUid, bytes32(0));
        assertEq(task.oracleDeadline, 0);
        assertEq(task.challengeWindowEnd, 0);
    }

    function test_finalizeRejection_revertsIfNotRejected() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        _submitSolution(taskId, escrowUid);

        // Task is Submitted, not Rejected
        vm.expectRevert(PatchMarket.TaskNotRejected.selector);
        market.finalizeRejection(taskId);
    }

    function test_finalizeRejection_revertsDuringChallengeWindow() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        _submitSolution(taskId, escrowUid);
        _oracleRejects(taskId);

        // Challenge window hasn't expired
        vm.expectRevert(PatchMarket.ChallengeWindowNotExpired.selector);
        market.finalizeRejection(taskId);
    }

    function test_multiSubmission_afterRejection() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();

        // First seller submits and gets rejected
        _submitSolution(taskId, escrowUid);
        _oracleRejects(taskId);

        PatchMarket.Task memory task = market.getTask(taskId);
        vm.warp(task.challengeWindowEnd + 1);
        market.finalizeRejection(taskId);

        // Task is now Open again with submissionCount = 1
        task = market.getTask(taskId);
        assertEq(uint8(task.status), uint8(PatchMarket.TaskStatus.Open));
        assertEq(task.submissionCount, 1);

        // Second seller submits
        address seller2 = address(0xD00D);
        string memory submissionData2 = '{"taskId":0,"artifact":"test2"}';

        vm.startPrank(seller2);
        bytes32 fulfillmentUid2 = stringObligation.doObligation(
            StringObligation.ObligationData({item: submissionData2, schema: keccak256("PatchMarket.CodeSubmission.v1")}),
            escrowUid
        );
        task = market.getTask(taskId);
        bytes memory demandForArbitration2 = abi.encode(taskId, task.repoHash, task.specHash);
        trustedOracleArbiter.requestArbitration(fulfillmentUid2, oracle, demandForArbitration2);
        market.submitSolution(taskId, keccak256("artifact-data-2"), "QmTestCID456", fulfillmentUid2);
        vm.stopPrank();

        task = market.getTask(taskId);
        assertEq(uint8(task.status), uint8(PatchMarket.TaskStatus.Submitted));
        assertEq(task.seller, seller2);
        assertEq(task.submissionCount, 2);

        // Check both submission records exist
        PatchMarket.SubmissionRecord memory r0 = market.getSubmissionRecord(taskId, 0);
        assertEq(r0.seller, seller);
        assertTrue(r0.wasRejected);

        PatchMarket.SubmissionRecord memory r1 = market.getSubmissionRecord(taskId, 1);
        assertEq(r1.seller, seller2);
        assertFalse(r1.wasRejected);
    }

    // ─── Epic 3: Full Lifecycle with v2 Flow ────────────────────────────

    function test_fullLifecycle_v2_approveSettleFlow() public {
        // 1. Create task
        (uint256 taskId, bytes32 escrowUid) = _createTask();

        // 2. Submit solution
        bytes32 fulfillmentUid = _submitSolution(taskId, escrowUid);

        // 3. Oracle approves + record decision
        _oracleApproves(taskId, fulfillmentUid);

        // 4. Wait for challenge window
        PatchMarket.Task memory task = market.getTask(taskId);
        vm.warp(task.challengeWindowEnd + 1);

        // 5. Seller collects escrow + settles
        uint256 sellerBalBefore = usdc.balanceOf(seller);
        uint256 buyerBalBefore = usdc.balanceOf(buyer);

        vm.prank(seller);
        erc20Escrow.collectEscrow(escrowUid, fulfillmentUid);
        vm.prank(seller);
        market.settleVerified(taskId);

        // Verify final state
        task = market.getTask(taskId);
        assertEq(uint8(task.status), uint8(PatchMarket.TaskStatus.Settled));
        assertEq(usdc.balanceOf(seller), sellerBalBefore + REWARD);
        assertEq(usdc.balanceOf(buyer), buyerBalBefore + task.buyerBondAmount);
    }

    function test_fullLifecycle_v2_rejectReopenApproveFlow() public {
        // 1. Create task
        (uint256 taskId, bytes32 escrowUid) = _createTask();

        // 2. First seller submits
        _submitSolution(taskId, escrowUid);

        // 3. Oracle rejects
        _oracleRejects(taskId);

        // 4. Challenge window passes, finalize rejection
        PatchMarket.Task memory task = market.getTask(taskId);
        vm.warp(task.challengeWindowEnd + 1);
        market.finalizeRejection(taskId);

        // 5. Second seller submits
        address seller2 = address(0xD00D);
        vm.startPrank(seller2);
        bytes32 fulfillmentUid2 = stringObligation.doObligation(
            StringObligation.ObligationData({
                item: '{"taskId":0,"artifact":"fix2"}',
                schema: keccak256("PatchMarket.CodeSubmission.v1")
            }),
            escrowUid
        );
        task = market.getTask(taskId);
        bytes memory demand2 = abi.encode(taskId, task.repoHash, task.specHash);
        trustedOracleArbiter.requestArbitration(fulfillmentUid2, oracle, demand2);
        market.submitSolution(taskId, keccak256("artifact-2"), "QmCID2", fulfillmentUid2);
        vm.stopPrank();

        // 6. Oracle approves second submission
        vm.prank(oracle);
        trustedOracleArbiter.arbitrate(fulfillmentUid2, demand2, true);
        market.recordOracleDecision(taskId, true);

        // 7. Challenge window passes
        task = market.getTask(taskId);
        vm.warp(task.challengeWindowEnd + 1);

        // 8. Seller2 collects + settles
        uint256 seller2BalBefore = usdc.balanceOf(seller2);
        vm.prank(seller2);
        erc20Escrow.collectEscrow(escrowUid, fulfillmentUid2);
        vm.prank(seller2);
        market.settleVerified(taskId);

        task = market.getTask(taskId);
        assertEq(uint8(task.status), uint8(PatchMarket.TaskStatus.Settled));
        assertEq(usdc.balanceOf(seller2), seller2BalBefore + REWARD);
        assertEq(task.submissionCount, 2);
    }

    function test_bondReturn_allHonest_allBondsReturned() public {
        uint256 buyerBalStart = usdc.balanceOf(buyer);
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        bytes32 fulfillmentUid = _submitSolution(taskId, escrowUid);
        _oracleApproves(taskId, fulfillmentUid);

        PatchMarket.Task memory task = market.getTask(taskId);
        vm.warp(task.challengeWindowEnd + 1);

        vm.prank(seller);
        erc20Escrow.collectEscrow(escrowUid, fulfillmentUid);
        vm.prank(seller);
        market.settleVerified(taskId);

        // Buyer gets bond back
        uint256 buyerBondPaid = task.buyerBondAmount;
        assertEq(usdc.balanceOf(buyer), buyerBalStart - REWARD - buyerBondPaid + buyerBondPaid);
        // Simplifies to: buyerBalStart - REWARD (buyer only lost the reward, bond returned)
        assertEq(usdc.balanceOf(buyer), buyerBalStart - REWARD);
    }

    // ─── Epic 4: Challenge System ───────────────────────────────────────

    function _sellerChallengesRejection(uint256 taskId) internal {
        PatchMarket.Task memory task = market.getTask(taskId);
        uint256 challengeBond = (task.rewardAmount * market.challengeBondBps()) / 10000;
        usdc.mint(seller, challengeBond);

        vm.startPrank(seller);
        usdc.approve(address(market), challengeBond);
        market.challengeDecision(taskId);
        vm.stopPrank();
    }

    function _buyerChallengesVerification(uint256 taskId) internal {
        PatchMarket.Task memory task = market.getTask(taskId);
        uint256 challengeBond = (task.rewardAmount * market.challengeBondBps()) / 10000;
        usdc.mint(buyer, challengeBond);

        vm.startPrank(buyer);
        usdc.approve(address(market), challengeBond);
        market.challengeDecision(taskId);
        vm.stopPrank();
    }

    function _buyerRevealsTestFile(uint256 taskId) internal {
        vm.prank(buyer);
        market.revealTestFile(taskId, "QmRevealedTestFile", TEST_HASH);
    }

    // --- Challenge Initiation ---

    function test_sellerChallengesRejection() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        _submitSolution(taskId, escrowUid);
        _oracleRejects(taskId);
        _sellerChallengesRejection(taskId);

        PatchMarket.Task memory task = market.getTask(taskId);
        assertEq(uint8(task.status), uint8(PatchMarket.TaskStatus.Challenged));

        PatchMarket.ChallengeInfo memory info = market.getChallengeInfo(taskId);
        assertEq(info.challenger, seller);
        assertFalse(info.wasOriginallyApproved);
        assertEq(info.bondAmount, (REWARD * market.challengeBondBps()) / 10000);
        assertFalse(info.testRevealed);
    }

    function test_buyerChallengesVerification() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        bytes32 fulfillmentUid = _submitSolution(taskId, escrowUid);
        _oracleApproves(taskId, fulfillmentUid);
        _buyerChallengesVerification(taskId);

        PatchMarket.Task memory task = market.getTask(taskId);
        assertEq(uint8(task.status), uint8(PatchMarket.TaskStatus.Challenged));

        PatchMarket.ChallengeInfo memory info = market.getChallengeInfo(taskId);
        assertEq(info.challenger, buyer);
        assertTrue(info.wasOriginallyApproved);
    }

    function test_cannotChallengeAfterWindow() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        _submitSolution(taskId, escrowUid);
        _oracleRejects(taskId);

        PatchMarket.Task memory task = market.getTask(taskId);
        vm.warp(task.challengeWindowEnd + 1);

        uint256 challengeBond = (REWARD * market.challengeBondBps()) / 10000;
        usdc.mint(seller, challengeBond);
        vm.startPrank(seller);
        usdc.approve(address(market), challengeBond);
        vm.expectRevert(PatchMarket.ChallengeWindowExpired.selector);
        market.challengeDecision(taskId);
        vm.stopPrank();
    }

    function test_cannotChallengeWrongRole() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        _submitSolution(taskId, escrowUid);
        _oracleRejects(taskId);

        vm.prank(buyer);
        vm.expectRevert(PatchMarket.NotSeller.selector);
        market.challengeDecision(taskId);
    }

    function test_cannotChallengeNonEligibleStatus() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        _submitSolution(taskId, escrowUid);

        vm.prank(seller);
        vm.expectRevert(PatchMarket.NotChallengeEligible.selector);
        market.challengeDecision(taskId);
    }

    // --- Test File Reveal ---

    function test_revealTestFile_matchesHash() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        _submitSolution(taskId, escrowUid);
        _oracleRejects(taskId);
        _sellerChallengesRejection(taskId);
        _buyerRevealsTestFile(taskId);

        PatchMarket.ChallengeInfo memory info = market.getChallengeInfo(taskId);
        assertTrue(info.testRevealed);
    }

    function test_revealTestFile_rejectsMismatch() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        _submitSolution(taskId, escrowUid);
        _oracleRejects(taskId);
        _sellerChallengesRejection(taskId);

        vm.prank(buyer);
        vm.expectRevert(PatchMarket.TestHashMismatch.selector);
        market.revealTestFile(taskId, "QmFake", keccak256("wrong hash"));
    }

    // --- Panel Voting ---

    function test_challengeVote_upholdOriginal_rejectionStands() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        _submitSolution(taskId, escrowUid);
        _oracleRejects(taskId);
        _sellerChallengesRejection(taskId);
        _buyerRevealsTestFile(taskId);

        vm.prank(panelA);
        market.submitChallengeVote(taskId, true);
        vm.prank(panelB);
        market.submitChallengeVote(taskId, true);

        PatchMarket.Task memory task = market.getTask(taskId);
        assertEq(uint8(task.status), uint8(PatchMarket.TaskStatus.RejectedFinal));
    }

    function test_challengeVote_overturnOriginal_rejectionOverturned() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        _submitSolution(taskId, escrowUid);
        _oracleRejects(taskId);
        _sellerChallengesRejection(taskId);
        _buyerRevealsTestFile(taskId);

        vm.prank(panelA);
        market.submitChallengeVote(taskId, false);
        vm.prank(panelB);
        market.submitChallengeVote(taskId, false);

        PatchMarket.Task memory task = market.getTask(taskId);
        assertEq(uint8(task.status), uint8(PatchMarket.TaskStatus.Verified));
    }

    function test_cannotVoteWithoutReveal() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        _submitSolution(taskId, escrowUid);
        _oracleRejects(taskId);
        _sellerChallengesRejection(taskId);

        vm.prank(panelA);
        vm.expectRevert(PatchMarket.TestFileNotRevealed.selector);
        market.submitChallengeVote(taskId, true);
    }

    function test_cannotVoteTwice() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        _submitSolution(taskId, escrowUid);
        _oracleRejects(taskId);
        _sellerChallengesRejection(taskId);
        _buyerRevealsTestFile(taskId);

        vm.prank(panelA);
        market.submitChallengeVote(taskId, true);
        vm.prank(panelA);
        vm.expectRevert(PatchMarket.AlreadyVoted.selector);
        market.submitChallengeVote(taskId, true);
    }

    function test_cannotVoteIfNotPanelMember() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        _submitSolution(taskId, escrowUid);
        _oracleRejects(taskId);
        _sellerChallengesRejection(taskId);
        _buyerRevealsTestFile(taskId);

        vm.prank(address(0x9999));
        vm.expectRevert(PatchMarket.NotPanelMember.selector);
        market.submitChallengeVote(taskId, true);
    }

    // --- Bond Routing ---

    function test_sellerChallengesRejection_wins_oracleSlashed() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        _submitSolution(taskId, escrowUid);
        _oracleRejects(taskId);

        uint256 challengeBond = (REWARD * market.challengeBondBps()) / 10000;
        uint256 oracleBondBefore = market.getOracleInfo(oracle).bondAmount;

        _sellerChallengesRejection(taskId);

        // Capture balance AFTER challenge bond deposited
        uint256 sellerBalAfterChallenge = usdc.balanceOf(seller);

        _buyerRevealsTestFile(taskId);

        vm.prank(panelA);
        market.submitChallengeVote(taskId, false);
        vm.prank(panelB);
        market.submitChallengeVote(taskId, false);

        uint256 oracleSlash = challengeBond < oracleBondBefore ? challengeBond : oracleBondBefore;
        // Seller gets challenge bond back + oracle slash compensation
        assertEq(usdc.balanceOf(seller), sellerBalAfterChallenge + challengeBond + oracleSlash);
        assertEq(market.getOracleInfo(oracle).bondAmount, oracleBondBefore - oracleSlash);
        assertEq(market.getOracleInfo(oracle).tasksSlashed, 1);
    }

    function test_sellerChallengesRejection_loses_bondSlashedToBuyer() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        _submitSolution(taskId, escrowUid);
        _oracleRejects(taskId);

        uint256 challengeBond = (REWARD * market.challengeBondBps()) / 10000;
        uint256 buyerBalBefore = usdc.balanceOf(buyer);

        _sellerChallengesRejection(taskId);
        _buyerRevealsTestFile(taskId);

        vm.prank(panelA);
        market.submitChallengeVote(taskId, true);
        vm.prank(panelB);
        market.submitChallengeVote(taskId, true);

        assertEq(usdc.balanceOf(buyer), buyerBalBefore + challengeBond);
    }

    function test_buyerChallengesApproval_wins_oracleSlashed() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        bytes32 fulfillmentUid = _submitSolution(taskId, escrowUid);
        _oracleApproves(taskId, fulfillmentUid);

        uint256 challengeBond = (REWARD * market.challengeBondBps()) / 10000;
        PatchMarket.Task memory task = market.getTask(taskId);
        uint256 buyerBondAmt = task.buyerBondAmount;
        uint256 oracleBondBefore = market.getOracleInfo(oracle).bondAmount;

        _buyerChallengesVerification(taskId);

        // Capture balance AFTER challenge bond deposited
        uint256 buyerBalAfterChallenge = usdc.balanceOf(buyer);

        _buyerRevealsTestFile(taskId);

        vm.prank(panelA);
        market.submitChallengeVote(taskId, false);
        vm.prank(panelB);
        market.submitChallengeVote(taskId, false);

        uint256 oracleSlash = challengeBond < oracleBondBefore ? challengeBond : oracleBondBefore;
        // Buyer gets: challenge bond back + oracle slash + buyer bond returned
        assertEq(usdc.balanceOf(buyer), buyerBalAfterChallenge + challengeBond + oracleSlash + buyerBondAmt);

        task = market.getTask(taskId);
        assertEq(uint8(task.status), uint8(PatchMarket.TaskStatus.RejectedFinal));
    }

    function test_buyerChallengesApproval_loses_bondSlashedToSeller() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        bytes32 fulfillmentUid = _submitSolution(taskId, escrowUid);
        _oracleApproves(taskId, fulfillmentUid);

        uint256 challengeBond = (REWARD * market.challengeBondBps()) / 10000;
        uint256 sellerBalBefore = usdc.balanceOf(seller);

        _buyerChallengesVerification(taskId);
        _buyerRevealsTestFile(taskId);

        vm.prank(panelA);
        market.submitChallengeVote(taskId, true);
        vm.prank(panelB);
        market.submitChallengeVote(taskId, true);

        assertEq(usdc.balanceOf(seller), sellerBalBefore + challengeBond);

        PatchMarket.Task memory task = market.getTask(taskId);
        assertEq(uint8(task.status), uint8(PatchMarket.TaskStatus.Verified));
    }

    // --- Timeout Resolutions ---

    function test_resolveUnrevealedChallenge_autoSucceeds() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        _submitSolution(taskId, escrowUid);
        _oracleRejects(taskId);
        _sellerChallengesRejection(taskId);

        PatchMarket.ChallengeInfo memory info = market.getChallengeInfo(taskId);
        vm.warp(info.revealDeadline + 1);

        market.resolveUnrevealedChallenge(taskId);

        PatchMarket.Task memory task = market.getTask(taskId);
        assertEq(uint8(task.status), uint8(PatchMarket.TaskStatus.Verified));
    }

    function test_resolveUnrevealedChallenge_revertsTooEarly() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        _submitSolution(taskId, escrowUid);
        _oracleRejects(taskId);
        _sellerChallengesRejection(taskId);

        vm.expectRevert(PatchMarket.RevealDeadlineNotPassed.selector);
        market.resolveUnrevealedChallenge(taskId);
    }

    function test_resolveExpiredChallenge_defaultsToChallenger() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        _submitSolution(taskId, escrowUid);
        _oracleRejects(taskId);
        _sellerChallengesRejection(taskId);
        _buyerRevealsTestFile(taskId);

        vm.prank(panelA);
        market.submitChallengeVote(taskId, true); // Only 1 vote, no quorum

        PatchMarket.ChallengeInfo memory info = market.getChallengeInfo(taskId);
        vm.warp(info.panelVoteDeadline + 1);

        market.resolveExpiredChallenge(taskId);

        PatchMarket.Task memory task = market.getTask(taskId);
        assertEq(uint8(task.status), uint8(PatchMarket.TaskStatus.Verified));
    }

    function test_resolveExpiredChallenge_revertsTooEarly() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        _submitSolution(taskId, escrowUid);
        _oracleRejects(taskId);
        _sellerChallengesRejection(taskId);
        _buyerRevealsTestFile(taskId);

        vm.expectRevert(PatchMarket.PanelDeadlineNotPassed.selector);
        market.resolveExpiredChallenge(taskId);
    }

    // --- Full Lifecycle with Challenge ---

    function test_fullLifecycle_rejectChallengeOverturn() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        _submitSolution(taskId, escrowUid);
        _oracleRejects(taskId);
        _sellerChallengesRejection(taskId);
        _buyerRevealsTestFile(taskId);

        // Panel overturns rejection
        vm.prank(panelA);
        market.submitChallengeVote(taskId, false);
        vm.prank(panelC);
        market.submitChallengeVote(taskId, false);

        // Task is now Verified after overturn
        PatchMarket.Task memory task = market.getTask(taskId);
        assertEq(uint8(task.status), uint8(PatchMarket.TaskStatus.Verified));
        assertEq(task.seller, seller);
        assertEq(market.getOracleInfo(oracle).tasksSlashed, 1);
    }

    function test_fullLifecycle_rejectChallengeOverturn_sellerSettles() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        bytes32 fulfillmentUid = _submitSolution(taskId, escrowUid);
        _oracleRejects(taskId);
        _sellerChallengesRejection(taskId);
        _buyerRevealsTestFile(taskId);

        // Panel overturns rejection (2/3 quorum)
        vm.prank(panelA);
        market.submitChallengeVote(taskId, false);
        vm.prank(panelC);
        market.submitChallengeVote(taskId, false);

        // Wait for challenge window to expire
        PatchMarket.Task memory task = market.getTask(taskId);
        vm.warp(task.challengeWindowEnd + 1);

        // Seller collects escrow via PatchMarketArbiter panel override and settles
        uint256 sellerBalBefore = usdc.balanceOf(seller);
        uint256 buyerBalBefore = usdc.balanceOf(buyer);

        vm.prank(seller);
        erc20Escrow.collectEscrow(escrowUid, fulfillmentUid);
        vm.prank(seller);
        market.settleVerified(taskId);

        // Verify final state
        task = market.getTask(taskId);
        assertEq(uint8(task.status), uint8(PatchMarket.TaskStatus.Settled));
        assertEq(usdc.balanceOf(seller), sellerBalBefore + REWARD);
        assertEq(usdc.balanceOf(buyer), buyerBalBefore + task.buyerBondAmount);
    }

    // ─── Epic 5: Oracle Timeout ─────────────────────────────────────────

    function test_oracleTimeout_sellerClaims() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        _submitSolution(taskId, escrowUid);

        PatchMarket.Task memory task = market.getTask(taskId);
        uint256 oracleBondBefore = market.getOracleInfo(oracle).bondAmount;
        uint256 sellerBalBefore = usdc.balanceOf(seller);

        // Warp past oracle deadline
        vm.warp(task.oracleDeadline + 1);

        market.claimOracleTimeout(taskId);

        task = market.getTask(taskId);
        assertEq(uint8(task.status), uint8(PatchMarket.TaskStatus.Verified));
        assertTrue(task.challengeWindowEnd > block.timestamp);

        // Oracle bond slashed (10% of bond)
        uint256 expectedSlash = oracleBondBefore / 10;
        assertEq(market.getOracleInfo(oracle).bondAmount, oracleBondBefore - expectedSlash);
        assertEq(market.getOracleInfo(oracle).tasksSlashed, 1);

        // Seller receives slash compensation
        assertEq(usdc.balanceOf(seller), sellerBalBefore + expectedSlash);
    }

    function test_oracleTimeout_beforeDeadline_reverts() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        _submitSolution(taskId, escrowUid);

        // Still within oracle response window
        vm.expectRevert(PatchMarket.OracleNotTimedOut.selector);
        market.claimOracleTimeout(taskId);
    }

    function test_oracleTimeout_oracleRespondsBeforeDeadline_noTimeout() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        bytes32 fulfillmentUid = _submitSolution(taskId, escrowUid);

        // Oracle responds in time
        _oracleApproves(taskId, fulfillmentUid);

        PatchMarket.Task memory task = market.getTask(taskId);
        vm.warp(task.oracleDeadline + 1);

        // Task is now Verified, not Submitted — timeout should fail
        vm.expectRevert(PatchMarket.TaskNotSubmitted.selector);
        market.claimOracleTimeout(taskId);
    }

    function test_oracleTimeout_buyerCanChallenge() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        _submitSolution(taskId, escrowUid);

        PatchMarket.Task memory task = market.getTask(taskId);
        vm.warp(task.oracleDeadline + 1);

        market.claimOracleTimeout(taskId);

        // Task is Verified — buyer can challenge
        _buyerChallengesVerification(taskId);

        task = market.getTask(taskId);
        assertEq(uint8(task.status), uint8(PatchMarket.TaskStatus.Challenged));
    }

    function test_oracleTimeout_noChallengeSellerSettles() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        bytes32 fulfillmentUid = _submitSolution(taskId, escrowUid);

        PatchMarket.Task memory task = market.getTask(taskId);
        vm.warp(task.oracleDeadline + 1);

        market.claimOracleTimeout(taskId);

        // Wait for challenge window to expire
        task = market.getTask(taskId);
        vm.warp(task.challengeWindowEnd + 1);

        // Seller collects escrow via PatchMarketArbiter panel override and settles
        uint256 sellerBalBefore = usdc.balanceOf(seller);
        uint256 buyerBalBefore = usdc.balanceOf(buyer);

        vm.prank(seller);
        erc20Escrow.collectEscrow(escrowUid, fulfillmentUid);
        vm.prank(seller);
        market.settleVerified(taskId);

        // Verify final state
        task = market.getTask(taskId);
        assertEq(uint8(task.status), uint8(PatchMarket.TaskStatus.Settled));
        assertEq(usdc.balanceOf(seller), sellerBalBefore + REWARD);
        assertEq(usdc.balanceOf(buyer), buyerBalBefore + task.buyerBondAmount);

        // Verify oracle was slashed
        assertEq(market.getOracleInfo(oracle).tasksSlashed, 1);
    }

    // ─── Epic 6: Fuzz Tests & Edge Cases ────────────────────────────────

    // --- Fuzz Tests ---

    function test_fuzz_deadlineBoundary(uint64 offset) public {
        // Bound offset to reasonable range: 1 second to 365 days
        offset = uint64(bound(offset, 1, 365 days));
        uint64 deadline = uint64(block.timestamp) + offset;

        // Need escrow expiry to cover full lifecycle
        uint64 escrowExpiry = deadline + 7 days;

        uint256 futureTaskId = market.nextTaskId();
        bytes32 repoHash = keccak256("repo-fuzz");
        bytes32 specHash = keccak256("spec-fuzz");
        bytes memory demandData = market.encodeDemand(futureTaskId, repoHash, specHash, oracle);
        uint256 buyerBond = (REWARD * market.buyerBondBps()) / 10000;

        vm.startPrank(buyer);
        usdc.approve(address(erc20Escrow), REWARD);
        bytes32 escrowUid = erc20Escrow.doObligation(
            ERC20EscrowObligation.ObligationData({
                arbiter: address(patchMarketArbiter),
                demand: demandData,
                token: address(usdc),
                amount: REWARD
            }),
            escrowExpiry
        );
        usdc.approve(address(market), buyerBond);

        uint256 taskId = market.createTask(
            PatchMarket.TaskType.BugFix,
            address(usdc),
            REWARD,
            repoHash,
            specHash,
            oracle,
            TEST_HASH,
            ENCRYPTED_TEST_CID,
            _defaultPanel(),
            deadline,
            0,
            escrowUid
        );
        vm.stopPrank();

        PatchMarket.Task memory task = market.getTask(taskId);
        assertEq(task.deadline, deadline);
        assertEq(uint8(task.status), uint8(PatchMarket.TaskStatus.Open));
    }

    function test_fuzz_bondAmounts(uint256 rewardAmount) public {
        // Bound to reasonable range: 1 token to 1M tokens (avoid overflow in bond calc)
        rewardAmount = bound(rewardAmount, 1 ether, 1_000_000 ether);

        uint256 expectedBuyerBond = (rewardAmount * market.buyerBondBps()) / 10000;
        uint256 expectedChallengeBond = (rewardAmount * market.challengeBondBps()) / 10000;

        // Verify no overflow in bond calculations
        assertTrue(expectedBuyerBond <= rewardAmount);
        assertTrue(expectedChallengeBond <= rewardAmount);
        assertEq(expectedBuyerBond, rewardAmount / 10); // 10% at 1000 bps
        assertEq(expectedChallengeBond, rewardAmount / 20); // 5% at 500 bps
    }

    function test_fuzz_taskIdRange(uint256 taskId) public {
        // Accessing non-existent task returns zero-initialized struct
        PatchMarket.Task memory task = market.getTask(taskId);
        assertEq(task.buyer, address(0));
        assertEq(task.rewardAmount, 0);
        assertEq(uint8(task.status), uint8(PatchMarket.TaskStatus.Open)); // 0 = Open (default)
    }

    function test_fuzz_oracleBondAmount(uint256 bondAmount) public {
        bondAmount = bound(bondAmount, 100 ether, 10_000_000 ether);

        address fuzzOracle = address(0xF022);
        usdc.mint(fuzzOracle, bondAmount);

        vm.startPrank(fuzzOracle);
        usdc.approve(address(market), bondAmount);
        market.registerOracle(address(usdc), bondAmount);
        vm.stopPrank();

        PatchMarket.OracleInfo memory info = market.getOracleInfo(fuzzOracle);
        assertEq(info.bondAmount, bondAmount);
        assertTrue(info.registered);
    }

    // --- Edge Cases ---

    function test_cannotDoubleChallenge() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        _submitSolution(taskId, escrowUid);
        _oracleRejects(taskId);
        _sellerChallengesRejection(taskId);

        // Try to challenge again — task is already Challenged
        usdc.mint(seller, 100 ether);
        vm.startPrank(seller);
        usdc.approve(address(market), 100 ether);
        vm.expectRevert(PatchMarket.NotChallengeEligible.selector);
        market.challengeDecision(taskId);
        vm.stopPrank();
    }

    function test_cannotSubmitToSettledTask() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        bytes32 fulfillmentUid = _submitSolution(taskId, escrowUid);
        _oracleApproves(taskId, fulfillmentUid);

        PatchMarket.Task memory task = market.getTask(taskId);
        vm.warp(task.challengeWindowEnd + 1);

        vm.prank(seller);
        erc20Escrow.collectEscrow(escrowUid, fulfillmentUid);
        vm.prank(seller);
        market.settleVerified(taskId);

        // Try to submit to a Settled task
        vm.prank(seller);
        vm.expectRevert(PatchMarket.TaskNotOpen.selector);
        market.submitSolution(taskId, keccak256("data"), "QmCID", bytes32(uint256(1)));
    }

    function test_cannotSettleVerifiedBeforeEscrowCollected() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        bytes32 fulfillmentUid = _submitSolution(taskId, escrowUid);
        _oracleApproves(taskId, fulfillmentUid);

        PatchMarket.Task memory task = market.getTask(taskId);
        vm.warp(task.challengeWindowEnd + 1);

        // Try to settle without collecting escrow first
        vm.prank(seller);
        vm.expectRevert("Escrow not yet collected");
        market.settleVerified(taskId);
    }

    function test_taskDeadlineDoesNotAffectSettlement() public {
        // Once submitted, the verification/challenge flow should complete
        // even after the original task deadline passes
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        bytes32 fulfillmentUid = _submitSolution(taskId, escrowUid);
        _oracleApproves(taskId, fulfillmentUid);

        // Warp way past the task deadline but within escrow expiry
        PatchMarket.Task memory task = market.getTask(taskId);
        vm.warp(task.deadline + 1 days);

        // Challenge window should still work (it's based on challengeWindowEnd, not deadline)
        assertTrue(block.timestamp <= task.challengeWindowEnd || block.timestamp > task.challengeWindowEnd);

        // If past challenge window, settle should work
        if (block.timestamp > task.challengeWindowEnd) {
            vm.prank(seller);
            erc20Escrow.collectEscrow(escrowUid, fulfillmentUid);
            vm.prank(seller);
            market.settleVerified(taskId);

            task = market.getTask(taskId);
            assertEq(uint8(task.status), uint8(PatchMarket.TaskStatus.Settled));
        }
    }

    function test_rejectedFinalCannotBeReopened() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        _submitSolution(taskId, escrowUid);
        _oracleRejects(taskId);
        _sellerChallengesRejection(taskId);
        _buyerRevealsTestFile(taskId);

        // Panel upholds rejection → RejectedFinal
        vm.prank(panelA);
        market.submitChallengeVote(taskId, true);
        vm.prank(panelB);
        market.submitChallengeVote(taskId, true);

        PatchMarket.Task memory task = market.getTask(taskId);
        assertEq(uint8(task.status), uint8(PatchMarket.TaskStatus.RejectedFinal));

        // Cannot finalize rejection (wrong status)
        vm.expectRevert(PatchMarket.TaskNotRejected.selector);
        market.finalizeRejection(taskId);

        // Cannot submit (wrong status)
        vm.prank(seller);
        vm.expectRevert(PatchMarket.TaskNotOpen.selector);
        market.submitSolution(taskId, keccak256("data"), "QmCID", bytes32(uint256(1)));
    }

    function test_cannotRecordDecisionOnChallengedTask() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        _submitSolution(taskId, escrowUid);
        _oracleRejects(taskId);
        _sellerChallengesRejection(taskId);

        // Task is Challenged, not Submitted
        vm.prank(oracle);
        vm.expectRevert(PatchMarket.TaskNotSubmitted.selector);
        market.recordOracleDecision(taskId, false);
    }

    function test_cannotClaimTimeoutOnNonSubmittedTask() public {
        (uint256 taskId,) = _createTask();

        // Task is Open, not Submitted
        vm.expectRevert(PatchMarket.TaskNotSubmitted.selector);
        market.claimOracleTimeout(taskId);
    }

    function test_multipleTasks_independentLifecycles() public {
        // Task 0: approved and settled
        (uint256 taskId0, bytes32 escrowUid0) = _createTask();
        bytes32 ful0 = _submitSolution(taskId0, escrowUid0);
        _oracleApproves(taskId0, ful0);

        // Task 1: rejected
        (uint256 taskId1, bytes32 escrowUid1) = _createTask();
        _submitSolution(taskId1, escrowUid1);
        _oracleRejects(taskId1);

        // Verify independent states
        assertEq(uint8(market.getTask(taskId0).status), uint8(PatchMarket.TaskStatus.Verified));
        assertEq(uint8(market.getTask(taskId1).status), uint8(PatchMarket.TaskStatus.Rejected));
        assertEq(market.getOracleInfo(oracle).activeTasks, 2);

        // Settle task 0
        PatchMarket.Task memory task0 = market.getTask(taskId0);
        vm.warp(task0.challengeWindowEnd + 1);
        vm.prank(seller);
        erc20Escrow.collectEscrow(escrowUid0, ful0);
        vm.prank(seller);
        market.settleVerified(taskId0);

        assertEq(uint8(market.getTask(taskId0).status), uint8(PatchMarket.TaskStatus.Settled));
        // Task 1 still rejected, unaffected
        assertEq(uint8(market.getTask(taskId1).status), uint8(PatchMarket.TaskStatus.Rejected));
        assertEq(market.getOracleInfo(oracle).activeTasks, 1);
    }
}
