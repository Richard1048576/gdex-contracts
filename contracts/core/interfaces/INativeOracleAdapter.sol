// SPDX-License-Identifier: MIT

pragma solidity 0.6.12;

interface INativeOracleAdapter {
    function getLatestNonce(address _token) external view returns (uint128);
}
