// SPDX-License-Identifier: MIT

pragma solidity 0.6.12;
pragma experimental ABIEncoderV2;

// ABI-compatible shim for Gravity's deployed INativeOracle interface. The deployed
// source uses pragma ^0.8.30; GMX v1 core remains on 0.6.12 for this fork.
interface INativeOracle {
    struct DataRecord {
        uint64 recordedAt;
        uint256 blockNumber;
        bytes data;
    }

    function getRecord(
        uint32 sourceType,
        uint256 sourceId,
        uint128 nonce
    ) external view returns (DataRecord memory record);

    function getLatestNonce(
        uint32 sourceType,
        uint256 sourceId
    ) external view returns (uint128 nonce);

    function isSyncedPast(
        uint32 sourceType,
        uint256 sourceId,
        uint128 nonce
    ) external view returns (bool);
}

interface IOracleCallback {
    function onOracleEvent(
        uint32 sourceType,
        uint256 sourceId,
        uint128 nonce,
        bytes calldata payload
    ) external returns (bool shouldStore);
}
