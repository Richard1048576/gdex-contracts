// SPDX-License-Identifier: MIT

pragma solidity 0.6.12;
pragma experimental ABIEncoderV2;

import "../contracts/core/NativeOracleAdapter.sol";
import "../contracts/core/Vault.sol";
import "../contracts/core/VaultUtils.sol";
import "../contracts/core/GlpManager.sol";
import "../contracts/oracle/interfaces/INativeOracle.sol";
import "../contracts/libraries/token/IERC20.sol";
import "../contracts/tokens/Token.sol";

interface VaultVm {
    function warp(uint256) external;
    function roll(uint256) external;
    function prank(address) external;
    function expectRevert() external;
}

contract VaultMockNativeOracle is INativeOracle {
    mapping(uint32 => mapping(uint256 => mapping(uint128 => DataRecord))) public records;
    mapping(uint32 => mapping(uint256 => uint128)) public nonces;

    function pushPrice(uint256 sourceId, uint128 nonce, uint256 priceE8) external {
        nonces[3][sourceId] = nonce;
        records[3][sourceId][nonce] = DataRecord({
            recordedAt: uint64(block.timestamp),
            blockNumber: block.number,
            data: abi.encode(priceE8, uint8(8), uint64(block.timestamp))
        });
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
}

contract ReentrantStableToken is IERC20 {
    string public name = "Reentrant Stable";
    string public symbol = "RST";
    uint8 public decimals = 18;
    uint256 public override totalSupply;
    mapping(address => uint256) public override balanceOf;
    mapping(address => mapping(address => uint256)) public override allowance;

    address public vault;
    address public receiver;
    bool public attack;
    bool public attempted;

    function mint(address account, uint256 amount) external {
        balanceOf[account] += amount;
        totalSupply += amount;
        emit Transfer(address(0), account, amount);
    }

    function approve(address spender, uint256 amount) external override returns (bool) {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    function transfer(address recipient, uint256 amount) external override returns (bool) {
        _transfer(msg.sender, recipient, amount);
        return true;
    }

    function transferFrom(address sender, address recipient, uint256 amount) external override returns (bool) {
        allowance[sender][msg.sender] -= amount;
        _transfer(sender, recipient, amount);
        return true;
    }

    function arm(address _vault, address _receiver) external {
        vault = _vault;
        receiver = _receiver;
        attack = true;
        attempted = false;
    }

    function _transfer(address sender, address recipient, uint256 amount) private {
        balanceOf[sender] -= amount;
        balanceOf[recipient] += amount;
        emit Transfer(sender, recipient, amount);

        if (attack && sender == vault) {
            attack = false;
            attempted = true;
            (bool ok, ) = vault.call(
                abi.encodeWithSignature("withdrawPoolAmount(address,uint256,address)", address(this), uint256(1), receiver)
            );
            require(!ok, "reentrancy succeeded");
        }
    }
}

contract VaultSingleCollateralTest {
    VaultVm internal constant vm = VaultVm(address(uint160(uint256(keccak256("hevm cheat code")))));

    uint256 internal constant PRICE_PRECISION = 10 ** 30;
    uint256 internal constant STABLE_SOURCE = 1;
    uint256 internal constant BTC_SOURCE = 2;

    VaultMockNativeOracle internal oracle;
    NativeOracleAdapter internal adapter;
    Vault internal vault;
    VaultUtils internal vaultUtils;
    Token internal stable;
    Token internal btc;

    function setUp() public {
        vm.warp(1_000_000);
        vm.roll(100);

        stable = new Token();
        btc = new Token();
        oracle = new VaultMockNativeOracle();
        oracle.pushPrice(STABLE_SOURCE, 1, 1 * 10 ** 8);
        oracle.pushPrice(BTC_SOURCE, 1, 20_000 * 10 ** 8);

        adapter = new NativeOracleAdapter(address(oracle));
        adapter.setMaxStrictPriceDeviation(1 * 10 ** 28); // 1 cent at 1e30 precision
        adapter.setTokenConfig(address(stable), STABLE_SOURCE, true, 9 * 10 ** 29, 11 * 10 ** 29, 30 minutes, 60, 10_000, 5 minutes, 2);
        adapter.setTokenConfig(address(btc), BTC_SOURCE, false, 1 * 10 ** 30, 1_000_000 * 10 ** 30, 30 minutes, 60, 10_000, 5 minutes, 2);

        vault = new Vault();
        vault.initialize(address(0), address(0), address(adapter), 5 * PRICE_PRECISION, 100, 100);
        vaultUtils = new VaultUtils(vault);
        vault.setVaultUtils(vaultUtils);

        vault.setTokenConfig(address(stable), 18, 0, 0, 0, true, false);
        vault.setTokenConfig(address(btc), 18, 1, 0, 0, false, true);
        vault.setMaxGlobalLongSize(address(btc), 1_000_000 * PRICE_PRECISION);
        vault.setMaxGlobalShortSize(address(btc), 1_000_000 * PRICE_PRECISION);

        stable.mint(address(this), 1_000_000 * 10 ** 18);
        stable.transfer(address(vault), 1_000_000 * 10 ** 18);
        vault.directPoolDeposit(address(stable));
    }

    function testLongUsesStableCollateralAndTracksLongOi() public {
        _openLong(100 * 10 ** 18, 1_000 * PRICE_PRECISION);

        (uint256 size, uint256 collateral, , , uint256 reserveAmount, , , ) =
            vault.getPosition(address(this), address(stable), address(btc), true);

        require(size == 1_000 * PRICE_PRECISION, "bad size");
        require(collateral > 98 * PRICE_PRECISION && collateral < 100 * PRICE_PRECISION, "bad collateral");
        require(reserveAmount == 1_000 * 10 ** 18, "bad stable reserve");
        require(vault.globalLongSizes(address(btc)) == 1_000 * PRICE_PRECISION, "bad long OI");
    }

    function testMandatoryLongOiCap() public {
        vault.setMaxGlobalLongSize(address(btc), 500 * PRICE_PRECISION);

        // below the cap succeeds ...
        _openLong(100 * 10 ** 18, 400 * PRICE_PRECISION);
        require(vault.globalLongSizes(address(btc)) == 400 * PRICE_PRECISION, "open below cap failed");

        // ... and crossing it reverts (400 + 200 > 500), pinning the revert to the OI cap, not some
        // unrelated failure (the same call shape just succeeded).
        stable.mint(address(this), 100 * 10 ** 18);
        stable.transfer(address(vault), 100 * 10 ** 18);
        vm.expectRevert();
        vault.increasePosition(address(this), address(stable), address(btc), 200 * PRICE_PRECISION, true);

        require(vault.globalLongSizes(address(btc)) == 400 * PRICE_PRECISION, "OI cap not enforced");
    }

    function testSameBlockAndSameNonceCloseGuard() public {
        _openLong(100 * 10 ** 18, 1_000 * PRICE_PRECISION);

        vm.expectRevert();
        vault.decreasePosition(address(this), address(stable), address(btc), 0, 1_000 * PRICE_PRECISION, true, address(this));

        vm.roll(block.number + 1);
        vm.expectRevert();
        vault.decreasePosition(address(this), address(stable), address(btc), 0, 1_000 * PRICE_PRECISION, true, address(this));

        oracle.pushPrice(BTC_SOURCE, 2, 20_000 * 10 ** 8);
        vault.decreasePosition(address(this), address(stable), address(btc), 0, 1_000 * PRICE_PRECISION, true, address(this));

        (uint256 size, , , , , , , ) = vault.getPosition(address(this), address(stable), address(btc), true);
        require(size == 0, "position not closed");
        require(vault.globalLongSizes(address(btc)) == 0, "long OI not cleared");
    }

    function testLiquidationUsesTwapNotSingleLatestSpike() public {
        _openLong(50 * 10 ** 18, 1_000 * PRICE_PRECISION);
        vm.roll(block.number + 1);

        oracle.pushPrice(BTC_SOURCE, 2, 19_200 * 10 ** 8);
        vm.expectRevert();
        vault.liquidatePosition(address(this), address(stable), address(btc), true, address(this));

        vm.roll(block.number + 1);
        oracle.pushPrice(BTC_SOURCE, 3, 19_200 * 10 ** 8);
        vault.liquidatePosition(address(this), address(stable), address(btc), true, address(this));

        (uint256 size, , , , , , , ) = vault.getPosition(address(this), address(stable), address(btc), true);
        require(size == 0, "position not liquidated");
    }

    function testOnlyGovOrManagerCanWithdrawPoolAmount() public {
        vm.prank(address(0x1234));
        vm.expectRevert();
        vault.withdrawPoolAmount(address(stable), 1, address(0x1234));

        vault.setManager(address(this), true);
        uint256 balanceBefore = stable.balanceOf(address(this));
        vault.withdrawPoolAmount(address(stable), 10 ** 18, address(this));
        require(stable.balanceOf(address(this)) == balanceBefore + 10 ** 18, "withdraw failed");
    }

    function testPoolWithdrawalReentrancyGuard() public {
        ReentrantStableToken rst = new ReentrantStableToken();
        VaultMockNativeOracle localOracle = new VaultMockNativeOracle();
        localOracle.pushPrice(STABLE_SOURCE, 1, 1 * 10 ** 8);
        localOracle.pushPrice(BTC_SOURCE, 1, 20_000 * 10 ** 8);

        NativeOracleAdapter localAdapter = new NativeOracleAdapter(address(localOracle));
        localAdapter.setTokenConfig(address(rst), STABLE_SOURCE, true, 9 * 10 ** 29, 11 * 10 ** 29, 30 minutes, 60, 10_000, 5 minutes, 2);
        localAdapter.setTokenConfig(address(btc), BTC_SOURCE, false, 1 * 10 ** 30, 1_000_000 * 10 ** 30, 30 minutes, 60, 10_000, 5 minutes, 2);

        Vault localVault = new Vault();
        localVault.initialize(address(0), address(0), address(localAdapter), 5 * PRICE_PRECISION, 100, 100);
        localVault.setVaultUtils(new VaultUtils(localVault));
        localVault.setTokenConfig(address(rst), 18, 0, 0, 0, true, false);
        localVault.setTokenConfig(address(btc), 18, 1, 0, 0, false, true);
        localVault.setManager(address(rst), true);

        rst.mint(address(this), 1_000 * 10 ** 18);
        rst.transfer(address(localVault), 1_000 * 10 ** 18);
        localVault.directPoolDeposit(address(rst));

        rst.arm(address(localVault), address(this));
        localVault.withdrawPoolAmount(address(rst), 10 ** 18, address(this));
        require(rst.attempted(), "reentry not attempted");
        require(localVault.poolAmounts(address(rst)) == 999 * 10 ** 18, "unexpected pool amount");
    }

    // NOTE: the previous `invariantReservedNeverExceedsPoolAndOiCaps` was removed. Without forge-std's
    // targetContract it fuzzed every deployed contract (~81% reverts) and exercised almost no state, so
    // it proved nothing (false green). Real accounting coverage now lives in GlpConservationTest
    // (a deterministic multi-operation conservation check that catches the P0-1 AUM class).

    function _openLong(uint256 collateralAmount, uint256 sizeDelta) internal {
        stable.mint(address(this), collateralAmount);
        stable.transfer(address(vault), collateralAmount);
        vault.increasePosition(address(this), address(stable), address(btc), sizeDelta, true);
    }
}

// Acceptance P0-1 regression: long collateral lands in poolAmounts[collateralToken] (Vault L561)
// but belongs to the trader, not LPs. GlpManager.getAum must exclude it, otherwise GLP is
// overvalued and mint -> open long -> redeem drains other LPs. The prior test suite never
// instantiated GlpManager, which is exactly why this P0 hid behind a green build.
contract GlpAumTest {
    VaultVm internal constant vm = VaultVm(address(uint160(uint256(keccak256("hevm cheat code")))));

    uint256 internal constant PRICE_PRECISION = 10 ** 30;
    uint256 internal constant STABLE_SOURCE = 1;
    uint256 internal constant BTC_SOURCE = 2;

    VaultMockNativeOracle internal oracle;
    NativeOracleAdapter internal adapter;
    Vault internal vault;
    GlpManager internal glpManager;
    Token internal stable;
    Token internal btc;

    function setUp() public {
        vm.warp(1_000_000);
        vm.roll(100);

        stable = new Token();
        btc = new Token();
        oracle = new VaultMockNativeOracle();
        oracle.pushPrice(STABLE_SOURCE, 1, 1 * 10 ** 8);
        oracle.pushPrice(BTC_SOURCE, 1, 20_000 * 10 ** 8);

        adapter = new NativeOracleAdapter(address(oracle));
        adapter.setMaxStrictPriceDeviation(1 * 10 ** 28);
        adapter.setTokenConfig(address(stable), STABLE_SOURCE, true, 9 * 10 ** 29, 11 * 10 ** 29, 30 minutes, 60, 10_000, 5 minutes, 2);
        adapter.setTokenConfig(address(btc), BTC_SOURCE, false, 1 * 10 ** 30, 1_000_000 * 10 ** 30, 30 minutes, 60, 10_000, 5 minutes, 2);

        vault = new Vault();
        vault.initialize(address(0), address(0), address(adapter), 5 * PRICE_PRECISION, 100, 100);
        vault.setVaultUtils(new VaultUtils(vault));
        vault.setTokenConfig(address(stable), 18, 0, 0, 0, true, false);
        vault.setTokenConfig(address(btc), 18, 1, 0, 0, false, true);
        vault.setMaxGlobalLongSize(address(btc), 1_000_000 * PRICE_PRECISION);
        vault.setMaxGlobalShortSize(address(btc), 1_000_000 * PRICE_PRECISION);

        // glp param is a dummy: getAum never touches the GLP token, only vault accounting.
        glpManager = new GlpManager(address(vault), address(stable), address(stable), address(0), 0);
        vault.setManager(address(glpManager), true);

        stable.mint(address(this), 1_000_000 * 10 ** 18);
        stable.transfer(address(vault), 1_000_000 * 10 ** 18);
        vault.directPoolDeposit(address(stable));
    }

    function testAumExcludesLongCollateralAtBreakEven() public {
        uint256 aumBefore = glpManager.getAum(true);

        // open a long at the current price (break-even), depositing 100 stable of collateral
        stable.mint(address(this), 100 * 10 ** 18);
        stable.transfer(address(vault), 100 * 10 ** 18);
        vault.increasePosition(address(this), address(stable), address(btc), 1_000 * PRICE_PRECISION, true);

        uint256 aumAfter = glpManager.getAum(true);

        // The trader's collateral is now in poolAmounts[stable] but must NOT inflate AUM.
        // At break-even the only pool delta is the margin fee, which exits to feeReserves, so
        // AUM is unchanged. Before the fix, aumAfter == aumBefore + ~collateral (the drain).
        require(aumAfter <= aumBefore, "AUM inflated by long collateral");
        require(aumBefore <= aumAfter + 2 * PRICE_PRECISION, "AUM understated");
    }

    function testAumTracksLongPnlOnlyNotCollateral() public {
        _seedLong(200 * 10 ** 18, 2_000 * PRICE_PRECISION); // 10x long from 20000
        uint256 aumFlat = glpManager.getAum(false);

        // price rises 10% -> the long is in profit; LP AUM must fall by ~that profit, not by collateral
        vm.roll(block.number + 1);
        oracle.pushPrice(BTC_SOURCE, 2, 22_000 * 10 ** 8);

        uint256 aumUp = glpManager.getAum(false);
        require(aumUp < aumFlat, "AUM did not absorb long profit");
        // long profit ~= 2000 * 10% = 200 USD; assert AUM dropped by roughly that, not by ~collateral+profit
        uint256 drop = aumFlat - aumUp;
        require(drop >= 150 * PRICE_PRECISION && drop <= 260 * PRICE_PRECISION, "AUM delta not bounded to long PnL");
    }

    // A break-even open->close round trip must return AUM to its start and clear the long-collateral
    // term (globalLongSizes and guaranteedUsd both back to 0), proving the fix holds across the full
    // position lifecycle, not just at open.
    function testAumRoundTripLongCloseRestoresAum() public {
        uint256 aum0 = glpManager.getAum(true);

        _seedLong(100 * 10 ** 18, 1_000 * PRICE_PRECISION);

        // advance a block + price nonce so the same-block/same-nonce close guard passes; price flat
        vm.roll(block.number + 1);
        oracle.pushPrice(BTC_SOURCE, 2, 20_000 * 10 ** 8);
        vault.decreasePosition(address(this), address(stable), address(btc), 0, 1_000 * PRICE_PRECISION, true, address(this));

        require(vault.globalLongSizes(address(btc)) == 0, "long OI not cleared");
        require(vault.guaranteedUsd(address(stable)) == 0, "guaranteedUsd not cleared");

        uint256 aum1 = glpManager.getAum(true);
        // fees leave the pool for feeReserves, so AUM is unchanged by a break-even round trip
        require(aum1 <= aum0 + 1 * PRICE_PRECISION && aum0 <= aum1 + 1 * PRICE_PRECISION, "aum drifted on round trip");
    }

    // An underwater, not-yet-liquidated long must credit LPs only up to its collateral, not the full
    // (uncollectable) loss -- otherwise AUM/GLP is transiently over-valued by trader bad debt.
    function testAumCapsLongLossAtCollateral() public {
        _seedLong(100 * 10 ** 18, 1_000 * PRICE_PRECISION); // 10x long, collateral ~99
        uint256 aumFlat = glpManager.getAum(true);

        // -15% price: loss ~150 USD exceeds the ~99 collateral (deviation cap is 100% in this config)
        vm.roll(block.number + 1);
        oracle.pushPrice(BTC_SOURCE, 2, 17_000 * 10 ** 8);

        uint256 aumDown = glpManager.getAum(true);
        require(aumDown > aumFlat, "long loss not captured by LPs");
        // capped at ~collateral (99), NOT the full ~150 loss -> no phantom bad-debt over-credit
        require(aumDown <= aumFlat + 105 * PRICE_PRECISION, "long loss credit exceeds collateral (uncapped)");
    }

    function testTwapMinSamplesEnforced() public {
        adapter.setTwapMinSamples(2);
        // only nonce 1 exists for btc -> the TWAP path has 1 sample < 2 -> revert
        vm.expectRevert();
        adapter.getPrice(address(btc), true, false, false);

        // add a second in-window sample -> 2 samples -> ok
        vm.roll(block.number + 1);
        oracle.pushPrice(BTC_SOURCE, 2, 20_000 * 10 ** 8);
        adapter.getPrice(address(btc), true, false, false);
    }

    function _seedLong(uint256 collateralAmount, uint256 sizeDelta) internal {
        stable.mint(address(this), collateralAmount);
        stable.transfer(address(vault), collateralAmount);
        vault.increasePosition(address(this), address(stable), address(btc), sizeDelta, true);
    }
}

// A REAL conservation test (deterministic multi-operation scenario, not a fuzz invariant -- the repo
// has no forge-std, so a fuzz invariant would target every deployed contract and garble prices, exactly
// the false-green trap the previous invariant fell into). At a fixed price there is no unrealized PnL, so
// LP-owned assets == vaultAssets - traderCollateral, and GLP AUM must equal it. The P0-1 double-count
// made AUM exceed LP-owned assets; _assertConservation() (checked after every step) catches that class.
contract GlpConservationTest {
    VaultVm internal constant vm = VaultVm(address(uint160(uint256(keccak256("hevm cheat code")))));

    uint256 internal constant PRICE_PRECISION = 10 ** 30;
    uint256 internal constant TO_USD = 10 ** 12; // 1e18 stable token -> 1e30 USD at $1
    uint256 internal constant STABLE_SOURCE = 1;
    uint256 internal constant BTC_SOURCE = 2;

    VaultMockNativeOracle internal oracle;
    NativeOracleAdapter internal adapter;
    Vault internal vault;
    GlpManager internal glpManager;
    Token internal stable;
    Token internal btc;

    // ghost: total gross stablecoin collateral traders have deposited, in USD (1e30)
    uint256 internal ghostTraderCollateralUsd;

    function setUp() public {
        vm.warp(1_000_000);
        vm.roll(100);

        stable = new Token();
        btc = new Token();
        oracle = new VaultMockNativeOracle();
        oracle.pushPrice(STABLE_SOURCE, 1, 1 * 10 ** 8);
        oracle.pushPrice(BTC_SOURCE, 1, 20_000 * 10 ** 8);

        adapter = new NativeOracleAdapter(address(oracle));
        adapter.setMaxStrictPriceDeviation(1 * 10 ** 28);
        adapter.setTokenConfig(address(stable), STABLE_SOURCE, true, 9 * 10 ** 29, 11 * 10 ** 29, 30 minutes, 60, 10_000, 5 minutes, 2);
        adapter.setTokenConfig(address(btc), BTC_SOURCE, false, 1 * 10 ** 30, 1_000_000 * 10 ** 30, 30 minutes, 60, 10_000, 5 minutes, 2);

        vault = new Vault();
        vault.initialize(address(0), address(0), address(adapter), 5 * PRICE_PRECISION, 100, 100);
        vault.setVaultUtils(new VaultUtils(vault));
        vault.setTokenConfig(address(stable), 18, 0, 0, 0, true, false);
        vault.setTokenConfig(address(btc), 18, 1, 0, 0, false, true);
        vault.setMaxGlobalLongSize(address(btc), 1_000_000 * PRICE_PRECISION);
        vault.setMaxGlobalShortSize(address(btc), 1_000_000 * PRICE_PRECISION);

        glpManager = new GlpManager(address(vault), address(stable), address(stable), address(0), 0);
        vault.setManager(address(glpManager), true);

        stable.mint(address(this), 1_000_000 * 10 ** 18);
        stable.transfer(address(vault), 1_000_000 * 10 ** 18);
        vault.directPoolDeposit(address(stable));
    }

    function testConservationAcrossOperations() public {
        _assertConservation();
        _openLong(100 * 10 ** 18, 5);    _assertConservation();
        _openShort(200 * 10 ** 18, 3);   _assertConservation();
        _lpDeposit(50_000 * 10 ** 18);   _assertConservation();
        _openLong(500 * 10 ** 18, 10);   _assertConservation();
        _openShort(300 * 10 ** 18, 8);   _assertConservation();
        _openLong(50 * 10 ** 18, 20);    _assertConservation();
        _lpDeposit(10_000 * 10 ** 18);   _assertConservation();
    }

    function _lpDeposit(uint256 amount) internal {
        stable.mint(address(this), amount);
        stable.transfer(address(vault), amount);
        vault.directPoolDeposit(address(stable));
    }

    function _openLong(uint256 collateral, uint256 leverage) internal {
        _open(collateral, leverage, true);
    }

    function _openShort(uint256 collateral, uint256 leverage) internal {
        _open(collateral, leverage, false);
    }

    function _open(uint256 collateral, uint256 leverage, bool isLong) internal {
        uint256 sizeUsd = collateral * TO_USD * leverage;
        stable.mint(address(this), collateral);
        stable.transfer(address(vault), collateral);
        vault.increasePosition(address(this), address(stable), address(btc), sizeUsd, isLong);
        ghostTraderCollateralUsd = ghostTraderCollateralUsd + collateral * TO_USD;
    }

    function _assertConservation() internal view {
        uint256 assetsUsd = stable.balanceOf(address(vault)) * TO_USD;
        uint256 lpOwned = assetsUsd > ghostTraderCollateralUsd ? assetsUsd - ghostTraderCollateralUsd : 0;
        uint256 aum = glpManager.getAum(false);
        // AUM (LP value) must never exceed LP-owned assets; the P0-1 double-count violated this.
        require(aum <= lpOwned + 10 * PRICE_PRECISION, "GLP AUM over-values LP-owned assets");
    }
}
