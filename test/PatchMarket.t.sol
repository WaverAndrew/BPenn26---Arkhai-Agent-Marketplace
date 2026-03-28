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
import {MockUSDC} from "../src/MockUSDC.sol";

contract PatchMarketTest is Test {
    PatchMarket public market;
    MockUSDC public usdc;
    ERC20EscrowObligation public erc20Escrow;
    StringObligation public stringObligation;
    TrustedOracleArbiter public trustedOracleArbiter;
    IEAS public eas;

    address buyer = address(0xBEEF);
    address seller = address(0xCAFE);
    address oracle = address(0x0AC1E);

    uint256 constant REWARD = 100 ether;

    function setUp() public {
        // Deploy EAS infrastructure
        EASDeployer easDeployer = new EASDeployer();
        ISchemaRegistry schemaRegistry;
        (eas, schemaRegistry) = easDeployer.deployEAS();

        // Deploy Alkahest primitives
        trustedOracleArbiter = new TrustedOracleArbiter(eas);
        erc20Escrow = new ERC20EscrowObligation(eas, schemaRegistry);
        stringObligation = new StringObligation(eas, schemaRegistry);

        // Deploy MockUSDC and distribute
        usdc = new MockUSDC();
        usdc.mint(buyer, 10_000 ether);

        // Deploy PatchMarket
        market = new PatchMarket(
            address(eas),
            payable(address(erc20Escrow)),
            payable(address(stringObligation)),
            address(trustedOracleArbiter)
        );
    }

    // ─── Helpers ─────────────────────────────────────────────────────────

    /// @dev Buyer deposits escrow directly into Alkahest, then registers task in PatchMarket
    function _createTask() internal returns (uint256 taskId, bytes32 escrowUid) {
        uint256 futureTaskId = market.nextTaskId();
        bytes32 repoHash = keccak256("repo-hash");
        bytes32 specHash = keccak256("spec-hash");
        uint64 deadline = uint64(block.timestamp + 1 days);

        // Encode demand
        bytes memory demandData = market.encodeDemand(futureTaskId, repoHash, specHash, oracle);

        vm.startPrank(buyer);

        // 1. Approve and deposit into Alkahest escrow
        usdc.approve(address(erc20Escrow), REWARD);
        escrowUid = erc20Escrow.doObligation(
            ERC20EscrowObligation.ObligationData({
                arbiter: address(trustedOracleArbiter),
                demand: demandData,
                token: address(usdc),
                amount: REWARD
            }),
            deadline
        );

        // 2. Register task in marketplace
        taskId = market.createTask(
            PatchMarket.TaskType.BugFix,
            address(usdc),
            REWARD,
            repoHash,
            specHash,
            oracle,
            deadline,
            escrowUid
        );

        vm.stopPrank();
    }

    /// @dev Seller creates fulfillment attestation and registers submission
    function _submitSolution(uint256 taskId, bytes32 escrowUid)
        internal
        returns (bytes32 fulfillmentUid)
    {
        string memory submissionData = '{"taskId":0,"artifact":"test"}';

        vm.startPrank(seller);

        // 1. Create fulfillment attestation via StringObligation
        fulfillmentUid = stringObligation.doObligation(
            StringObligation.ObligationData({
                item: submissionData,
                schema: keccak256("PatchMarket.CodeSubmission.v1")
            }),
            escrowUid  // Reference the escrow being fulfilled
        );

        // 2. Request arbitration from oracle
        PatchMarket.Task memory task = market.getTask(taskId);
        bytes memory demandForArbitration = abi.encode(taskId, task.repoHash, task.specHash);
        trustedOracleArbiter.requestArbitration(fulfillmentUid, oracle, demandForArbitration);

        // 3. Register submission in marketplace
        market.submitSolution(
            taskId,
            keccak256("artifact-data"),
            "QmTestCID123",
            fulfillmentUid
        );

        vm.stopPrank();
    }

    // ─── Tests ───────────────────────────────────────────────────────────

    function test_createTask() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();

        PatchMarket.Task memory task = market.getTask(taskId);
        assertEq(task.buyer, buyer);
        assertEq(uint8(task.status), uint8(PatchMarket.TaskStatus.Open));
        assertEq(task.rewardAmount, REWARD);
        assertEq(task.oracle, oracle);
        assertEq(task.escrowUid, escrowUid);
        assertTrue(task.escrowUid != bytes32(0));

        // USDC should have left buyer's wallet (held in escrow contract)
        assertEq(usdc.balanceOf(buyer), 10_000 ether - REWARD);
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
        // 1. Create task
        (uint256 taskId, bytes32 escrowUid) = _createTask();

        // 2. Submit solution
        bytes32 fulfillmentUid = _submitSolution(taskId, escrowUid);

        PatchMarket.Task memory task = market.getTask(taskId);

        // 3. Oracle approves the fulfillment
        bytes memory demandData = abi.encode(taskId, task.repoHash, task.specHash);
        vm.prank(oracle);
        trustedOracleArbiter.arbitrate(fulfillmentUid, demandData, true);

        // 4. Seller claims reward via Alkahest directly
        uint256 sellerBalBefore = usdc.balanceOf(seller);
        vm.prank(seller);
        erc20Escrow.collectEscrow(escrowUid, fulfillmentUid);

        assertEq(usdc.balanceOf(seller), sellerBalBefore + REWARD);

        // 5. Update marketplace state
        vm.prank(seller);
        market.markSettled(taskId);

        task = market.getTask(taskId);
        assertEq(uint8(task.status), uint8(PatchMarket.TaskStatus.Settled));
    }

    function test_reclaimExpired() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();

        // Fast forward past deadline
        vm.warp(block.timestamp + 2 days);

        // Buyer reclaims via Alkahest directly
        uint256 buyerBalBefore = usdc.balanceOf(buyer);
        vm.prank(buyer);
        erc20Escrow.reclaimExpired(escrowUid);

        assertEq(usdc.balanceOf(buyer), buyerBalBefore + REWARD);

        // Update marketplace state
        vm.prank(buyer);
        market.markExpired(taskId);

        PatchMarket.Task memory task = market.getTask(taskId);
        assertEq(uint8(task.status), uint8(PatchMarket.TaskStatus.Expired));
    }

    function test_cannotSubmitAfterDeadline() public {
        (uint256 taskId, bytes32 escrowUid) = _createTask();
        vm.warp(block.timestamp + 2 days);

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
}
