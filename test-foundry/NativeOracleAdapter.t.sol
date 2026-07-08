// SPDX-License-Identifier: MIT

pragma solidity 0.6.12;
pragma experimental ABIEncoderV2;

import "../contracts/core/NativeOracleAdapter.sol";
import "../contracts/oracle/interfaces/INativeOracle.sol";

interface Vm {
    function warp(uint256) external;
    function expectRevert() external;
}

contract MockNativeOracle is INativeOracle {
    mapping(uint32 => mapping(uint256 => mapping(uint128 => DataRecord))) public records;
    mapping(uint32 => mapping(uint256 => uint128)) public nonces;

    function pushPrice(
        uint256 sourceId,
        uint128 nonce,
        uint64 recordedAt,
        uint256 price,
        uint8 decimals,
        uint64 srcTs,
        bool shouldStore
    ) external {
        nonces[SOURCE_TYPE_PRICE_FEED()][sourceId] = nonce;
        if (shouldStore) {
            records[SOURCE_TYPE_PRICE_FEED()][sourceId][nonce] = DataRecord({
                recordedAt: recordedAt,
                blockNumber: block.number,
                data: abi.encode(price, decimals, srcTs)
            });
        }
    }

    function getRecord(uint32 sourceType, uint256 sourceId, uint128 nonce)
        external
        override
        view
        returns (DataRecord memory record)
    {
        return records[sourceType][sourceId][nonce];
    }

    function getLatestNonce(uint32 sourceType, uint256 sourceId) external override view returns (uint128 nonce) {
        return nonces[sourceType][sourceId];
    }

    function isSyncedPast(uint32 sourceType, uint256 sourceId, uint128 nonce) external override view returns (bool) {
        return nonces[sourceType][sourceId] > 0 && nonces[sourceType][sourceId] >= nonce;
    }

    function SOURCE_TYPE_PRICE_FEED() public pure returns (uint32) {
        return 3;
    }
}

contract NativeOracleAdapterTest {
    Vm internal constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    MockNativeOracle internal oracle;
    NativeOracleAdapter internal adapter;
    address internal token = address(0xBEEF);
    uint256 internal sourceId = 42;

    function setUp() public {
        oracle = new MockNativeOracle();
        adapter = new NativeOracleAdapter(address(oracle));
        vm.warp(1_000_000);
        oracle.pushPrice(sourceId, 1, uint64(block.timestamp), 100 * 10 ** 8, 8, uint64(block.timestamp), true);
        adapter.setTokenConfig(
            token,
            sourceId,
            false,
            1 * 10 ** 30,
            1_000_000 * 10 ** 30,
            30 minutes,
            60,
            1_000,
            5 minutes,
            8
        );
    }

    function testLatestPriceNormalizesToGmxPrecision() public view {
        uint256 price = adapter.getPrice(token, true, true, false);
        require(price == 100 * 10 ** 30, "bad normalized price");
    }

    function testSkippedLatestNonceRevertsEvenWhenSyncedPast() public {
        oracle.pushPrice(sourceId, 2, uint64(block.timestamp), 0, 8, uint64(block.timestamp), false);
        require(oracle.isSyncedPast(3, sourceId, 2), "nonce should advance");

        vm.expectRevert();
        adapter.getPrice(token, true, true, false);
    }

    function testStalePriceRevertsFromRecordedAtNotNonce() public {
        vm.warp(block.timestamp + 31 minutes);
        vm.expectRevert();
        adapter.getPrice(token, true, true, false);
    }

    function testZeroPriceReverts() public {
        oracle.pushPrice(sourceId, 2, uint64(block.timestamp), 0, 8, uint64(block.timestamp), true);
        vm.expectRevert();
        adapter.getPrice(token, true, true, false);
    }

    function testSourceTimestampFutureDivergenceReverts() public {
        oracle.pushPrice(sourceId, 2, uint64(block.timestamp), 100 * 10 ** 8, 8, uint64(block.timestamp + 61), true);
        vm.expectRevert();
        adapter.getPrice(token, true, true, false);
    }

    function testSourceTimestampPastDivergenceReverts() public {
        oracle.pushPrice(sourceId, 2, uint64(block.timestamp), 100 * 10 ** 8, 8, uint64(block.timestamp - 61), true);
        vm.expectRevert();
        adapter.getPrice(token, true, true, false);
    }

    function testAdjacentDeviationCapReverts() public {
        oracle.pushPrice(sourceId, 2, uint64(block.timestamp), 200 * 10 ** 8, 8, uint64(block.timestamp), true);
        vm.expectRevert();
        adapter.getPrice(token, true, true, false);
    }

    function testTwapDampensSingleBlockSpikeWhenDeviationCapAllowsIt() public {
        adapter.setTokenConfig(
            token,
            sourceId,
            false,
            1 * 10 ** 30,
            1_000_000 * 10 ** 30,
            30 minutes,
            60,
            10_000,
            5 minutes,
            8
        );
        oracle.pushPrice(sourceId, 2, uint64(block.timestamp), 50 * 10 ** 8, 8, uint64(block.timestamp), true);

        uint256 latest = adapter.getPrice(token, false, true, false);
        uint256 twap = adapter.getPrice(token, false, false, false);

        require(latest == 50 * 10 ** 30, "bad latest");
        require(twap == 75 * 10 ** 30, "bad twap");
    }
}
