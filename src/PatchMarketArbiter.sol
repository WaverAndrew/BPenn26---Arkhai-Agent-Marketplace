// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Attestation} from "@eas/Common.sol";
import {IArbiter} from "@alkahest/IArbiter.sol";
import {TrustedOracleArbiter} from "@alkahest/arbiters/TrustedOracleArbiter.sol";

/// @title PatchMarketArbiter — Wraps TrustedOracleArbiter with panel override support
/// @notice Delegates normal oracle approval checks to TrustedOracleArbiter, but also
///         allows PatchMarket to record panel overrides when a challenge overturns a
///         decision or an oracle times out. This unblocks Alkahest escrow collection
///         in cases where the oracle never submitted an approval.
contract PatchMarketArbiter is IArbiter {
    TrustedOracleArbiter public immutable underlyingArbiter;
    address public patchMarket;

    /// @dev Panel override decisions keyed by keccak256(fulfillmentUid, demandData)
    mapping(bytes32 => bool) public overrides;

    error OnlyPatchMarket();
    error PatchMarketAlreadySet();

    event PanelOverrideRecorded(bytes32 indexed decisionKey, bytes32 fulfillmentUid);

    constructor(TrustedOracleArbiter _underlyingArbiter) {
        underlyingArbiter = _underlyingArbiter;
    }

    /// @notice One-time initialization to set the PatchMarket address.
    ///         Called after both contracts are deployed (breaks circular dependency).
    function setPatchMarket(address _patchMarket) external {
        if (patchMarket != address(0)) revert PatchMarketAlreadySet();
        patchMarket = _patchMarket;
    }

    /// @notice Record a panel override approval for a fulfillment.
    ///         Called by PatchMarket when a challenge overturns a rejection or on oracle timeout.
    /// @param fulfillmentUid The fulfillment attestation UID
    /// @param demandData The task's cached demand data (taskId, repoHash, specHash)
    function approveByPanel(bytes32 fulfillmentUid, bytes memory demandData) external {
        if (msg.sender != patchMarket) revert OnlyPatchMarket();
        bytes32 decisionKey = keccak256(abi.encodePacked(fulfillmentUid, demandData));
        overrides[decisionKey] = true;
        emit PanelOverrideRecorded(decisionKey, fulfillmentUid);
    }

    /// @notice Check if a fulfillment satisfies the escrow's demand.
    ///         Returns true if either the oracle approved via TrustedOracleArbiter
    ///         OR PatchMarket recorded a panel override.
    function checkObligation(
        Attestation memory obligation,
        bytes memory demand,
        bytes32 fulfilling
    ) external view override returns (bool) {
        // Check panel override first
        TrustedOracleArbiter.DemandData memory demand_ = abi.decode(demand, (TrustedOracleArbiter.DemandData));
        bytes32 decisionKey = keccak256(abi.encodePacked(obligation.uid, demand_.data));
        if (overrides[decisionKey]) return true;

        // Delegate to underlying oracle arbiter
        return underlyingArbiter.checkObligation(obligation, demand, fulfilling);
    }
}
