// SPDX-License-Identifier: MIT

import "../libraries/math/SafeMath.sol";
import "../libraries/token/IERC20.sol";
import "../libraries/token/SafeERC20.sol";
import "../libraries/utils/ReentrancyGuard.sol";

import "./interfaces/IVault.sol";
import "./interfaces/IGlpManager.sol";
import "./interfaces/IShortsTracker.sol";
import "../tokens/interfaces/IUSDG.sol";
import "../tokens/interfaces/IMintable.sol";
import "../access/Governable.sol";

pragma solidity 0.6.12;

contract GlpManager is ReentrancyGuard, Governable, IGlpManager {
    using SafeMath for uint256;
    using SafeERC20 for IERC20;

    uint256 public constant PRICE_PRECISION = 10 ** 30;
    uint256 public constant USDG_DECIMALS = 18;
    uint256 public constant GLP_PRECISION = 10 ** 18;
    uint256 public constant MAX_COOLDOWN_DURATION = 48 hours;
    uint256 public constant BASIS_POINTS_DIVISOR = 10000;

    IVault public override vault;
    IShortsTracker public shortsTracker;
    address public override usdg;
    address public override glp;

    uint256 public override cooldownDuration;
    mapping (address => uint256) public override lastAddedAt;

    uint256 public aumAddition;
    uint256 public aumDeduction;

    bool public inPrivateMode;
    uint256 public shortsTrackerAveragePriceWeight;
    mapping (address => bool) public isHandler;

    event AddLiquidity(
        address account,
        address token,
        uint256 amount,
        uint256 aumInUsdg,
        uint256 glpSupply,
        uint256 usdgAmount,
        uint256 mintAmount
    );

    event RemoveLiquidity(
        address account,
        address token,
        uint256 glpAmount,
        uint256 aumInUsdg,
        uint256 glpSupply,
        uint256 usdgAmount,
        uint256 amountOut
    );

    constructor(address _vault, address _usdg, address _glp, address _shortsTracker, uint256 _cooldownDuration) public {
        gov = msg.sender;
        vault = IVault(_vault);
        usdg = _usdg;
        glp = _glp;
        shortsTracker = IShortsTracker(_shortsTracker);
        cooldownDuration = _cooldownDuration;
    }

    function setInPrivateMode(bool _inPrivateMode) external onlyGov {
        inPrivateMode = _inPrivateMode;
    }

    function setShortsTracker(IShortsTracker _shortsTracker) external onlyGov {
        shortsTracker = _shortsTracker;
    }

    function setShortsTrackerAveragePriceWeight(uint256 _shortsTrackerAveragePriceWeight) external override onlyGov {
        require(shortsTrackerAveragePriceWeight <= BASIS_POINTS_DIVISOR, "GlpManager: invalid weight");
        shortsTrackerAveragePriceWeight = _shortsTrackerAveragePriceWeight;
    }

    function setHandler(address _handler, bool _isActive) external onlyGov {
        isHandler[_handler] = _isActive;
    }

    function setCooldownDuration(uint256 _cooldownDuration) external override onlyGov {
        require(_cooldownDuration <= MAX_COOLDOWN_DURATION, "GlpManager: invalid _cooldownDuration");
        cooldownDuration = _cooldownDuration;
    }

    function setAumAdjustment(uint256 _aumAddition, uint256 _aumDeduction) external onlyGov {
        aumAddition = _aumAddition;
        aumDeduction = _aumDeduction;
    }

    function addLiquidity(address _token, uint256 _amount, uint256 _minUsdg, uint256 _minGlp) external override nonReentrant returns (uint256) {
        if (inPrivateMode) { revert("GlpManager: action not enabled"); }
        return _addLiquidity(msg.sender, msg.sender, _token, _amount, _minUsdg, _minGlp);
    }

    function addLiquidityForAccount(address _fundingAccount, address _account, address _token, uint256 _amount, uint256 _minUsdg, uint256 _minGlp) external override nonReentrant returns (uint256) {
        _validateHandler();
        return _addLiquidity(_fundingAccount, _account, _token, _amount, _minUsdg, _minGlp);
    }

    function removeLiquidity(address _tokenOut, uint256 _glpAmount, uint256 _minOut, address _receiver) external override nonReentrant returns (uint256) {
        if (inPrivateMode) { revert("GlpManager: action not enabled"); }
        return _removeLiquidity(msg.sender, _tokenOut, _glpAmount, _minOut, _receiver);
    }

    function removeLiquidityForAccount(address _account, address _tokenOut, uint256 _glpAmount, uint256 _minOut, address _receiver) external override nonReentrant returns (uint256) {
        _validateHandler();
        return _removeLiquidity(_account, _tokenOut, _glpAmount, _minOut, _receiver);
    }

    function getPrice(bool _maximise) external view returns (uint256) {
        uint256 aum = getAum(_maximise);
        uint256 supply = IERC20(glp).totalSupply();
        return aum.mul(GLP_PRECISION).div(supply);
    }

    function getAums() public view returns (uint256[] memory) {
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = getAum(true);
        amounts[1] = getAum(false);
        return amounts;
    }

    function getAumInUsdg(bool maximise) public override view returns (uint256) {
        uint256 aum = getAum(maximise);
        return aum.mul(10 ** USDG_DECIMALS).div(PRICE_PRECISION);
    }

    // Accumulators for getAum, held in a single memory struct to avoid stack-too-deep under 0.6.12.
    struct AumState {
        uint256 aum;
        uint256 shortProfits;
        uint256 longProfits;
        uint256 longLosses;
        uint256 totalLongSize;
    }

    function getAum(bool maximise) public view returns (uint256) {
        uint256 length = vault.allWhitelistedTokensLength();
        IVault _vault = vault;
        address _collateralToken = _vault.collateralToken();

        AumState memory s;
        s.aum = aumAddition;

        for (uint256 i = 0; i < length; i++) {
            address token = vault.allWhitelistedTokens(i);
            if (!vault.whitelistedTokens(token)) {
                continue;
            }

            uint256 price = maximise ? _vault.getMaxPrice(token) : _vault.getMinPrice(token);
            uint256 decimals = _vault.tokenDecimals(token);

            if (token == _collateralToken) {
                s.aum = s.aum.add(_vault.poolAmounts(token).mul(price).div(10 ** decimals));
            } else {
                _accumulateDeltas(s, _vault, token, price);
            }
        }

        uint256 traderProfits = s.shortProfits.add(s.longProfits);
        s.aum = traderProfits > s.aum ? 0 : s.aum.sub(traderProfits);

        // Long collateral is deposited into poolAmounts[collateralToken] (Vault.increasePosition),
        // but it belongs to traders, not LPs, and is returned on close. Counting it in AUM
        // overvalues GLP and lets an attacker mint -> open long -> redeem to drain other LPs.
        // Long collateral currently in the pool == sum(globalLongSizes) - guaranteedUsd[collateralToken]
        // (globalLongSizes, guaranteedUsd and the pool deposit move in lockstep on open/close/liq; fees cancel).
        uint256 guaranteed = _vault.guaranteedUsd(_collateralToken);
        uint256 longCollateral = s.totalLongSize > guaranteed ? s.totalLongSize.sub(guaranteed) : 0;

        // LPs can only capture a long's loss up to its collateral in the pool; any loss beyond
        // collateral is uncollectable trader bad debt. Cap the long-loss credit at longCollateral so
        // an underwater, not-yet-liquidated long cannot transiently over-value GLP.
        uint256 cappedLongLoss = s.longLosses < longCollateral ? s.longLosses : longCollateral;
        s.aum = s.aum.add(cappedLongLoss);

        s.aum = longCollateral > s.aum ? 0 : s.aum.sub(longCollateral);

        return aumDeduction > s.aum ? 0 : s.aum.sub(aumDeduction);
    }

    // Accumulate short/long P&L for a non-collateral (index) token into s (memory = by-reference).
    function _accumulateDeltas(AumState memory s, IVault _vault, address token, uint256 price) private view {
        uint256 shortSize = _vault.globalShortSizes(token);
        if (shortSize > 0) {
            (uint256 delta, bool hasProfit) = getGlobalShortDelta(token, price, shortSize);
            if (hasProfit) {
                s.shortProfits = s.shortProfits.add(delta);
            } else {
                s.aum = s.aum.add(delta);
            }
        }

        uint256 longSize = _vault.globalLongSizes(token);
        if (longSize > 0) {
            s.totalLongSize = s.totalLongSize.add(longSize);
            (uint256 delta, bool hasProfit) = getGlobalLongDelta(token, price, longSize);
            if (hasProfit) {
                s.longProfits = s.longProfits.add(delta);
            } else {
                // credited to AUM only up to the long collateral (capped in getAum)
                s.longLosses = s.longLosses.add(delta);
            }
        }
    }

    function getGlobalShortDelta(address _token, uint256 _price, uint256 _size) public view returns (uint256, bool) {
        uint256 averagePrice = getGlobalShortAveragePrice(_token);
        uint256 priceDelta = averagePrice > _price ? averagePrice.sub(_price) : _price.sub(averagePrice);
        uint256 delta = _size.mul(priceDelta).div(averagePrice);
        return (delta, averagePrice > _price);
    }

    function getGlobalShortAveragePrice(address _token) public view returns (uint256) {
        IShortsTracker _shortsTracker = shortsTracker;
        if (address(_shortsTracker) == address(0) || !_shortsTracker.isGlobalShortDataReady()) {
            return vault.globalShortAveragePrices(_token);
        }

        uint256 _shortsTrackerAveragePriceWeight = shortsTrackerAveragePriceWeight;
        if (_shortsTrackerAveragePriceWeight == 0) {
            return vault.globalShortAveragePrices(_token);
        } else if (_shortsTrackerAveragePriceWeight == BASIS_POINTS_DIVISOR) {
            return _shortsTracker.globalShortAveragePrices(_token);
        }

        uint256 vaultAveragePrice = vault.globalShortAveragePrices(_token);
        uint256 shortsTrackerAveragePrice = _shortsTracker.globalShortAveragePrices(_token);

        return vaultAveragePrice.mul(BASIS_POINTS_DIVISOR.sub(_shortsTrackerAveragePriceWeight))
            .add(shortsTrackerAveragePrice.mul(_shortsTrackerAveragePriceWeight))
            .div(BASIS_POINTS_DIVISOR);
    }

    function getGlobalLongDelta(address _token, uint256 _price, uint256 _size) public view returns (uint256, bool) {
        uint256 averagePrice = vault.globalLongAveragePrices(_token);
        uint256 priceDelta = averagePrice > _price ? averagePrice.sub(_price) : _price.sub(averagePrice);
        uint256 delta = _size.mul(priceDelta).div(averagePrice);
        return (delta, _price > averagePrice);
    }

    function _addLiquidity(address _fundingAccount, address _account, address _token, uint256 _amount, uint256 _minUsdg, uint256 _minGlp) private returns (uint256) {
        require(_amount > 0, "GlpManager: invalid _amount");
        require(_token == vault.collateralToken(), "GlpManager: invalid token");

        // calculate aum before the pool deposit
        uint256 aumInUsdg = getAumInUsdg(true);
        uint256 aum = getAum(true);
        uint256 glpSupply = IERC20(glp).totalSupply();

        IERC20(_token).safeTransferFrom(_fundingAccount, address(vault), _amount);
        uint256 usdAmount = vault.tokenToUsdMin(_token, _amount);
        uint256 usdgAmount = usdAmount.mul(10 ** USDG_DECIMALS).div(PRICE_PRECISION);
        require(usdgAmount >= _minUsdg, "GlpManager: insufficient USDG output");
        vault.directPoolDeposit(_token);

        uint256 mintAmount = aum == 0 ? usdgAmount : usdAmount.mul(glpSupply).div(aum);
        require(mintAmount >= _minGlp, "GlpManager: insufficient GLP output");

        IMintable(glp).mint(_account, mintAmount);

        lastAddedAt[_account] = block.timestamp;

        emit AddLiquidity(_account, _token, _amount, aumInUsdg, glpSupply, usdgAmount, mintAmount);

        return mintAmount;
    }

    function _removeLiquidity(address _account, address _tokenOut, uint256 _glpAmount, uint256 _minOut, address _receiver) private returns (uint256) {
        require(_glpAmount > 0, "GlpManager: invalid _glpAmount");
        require(lastAddedAt[_account].add(cooldownDuration) <= block.timestamp, "GlpManager: cooldown duration not yet passed");

        // calculate aum before sellUSDG
        uint256 aumInUsdg = getAumInUsdg(false);
        uint256 aum = getAum(false);
        uint256 glpSupply = IERC20(glp).totalSupply();

        uint256 usdAmount = _glpAmount.mul(aum).div(glpSupply);
        uint256 usdgAmount = usdAmount.mul(10 ** USDG_DECIMALS).div(PRICE_PRECISION);

        IMintable(glp).burn(_account, _glpAmount);

        require(_tokenOut == vault.collateralToken(), "GlpManager: invalid tokenOut");
        uint256 amountOut = vault.usdToTokenMin(_tokenOut, usdAmount);
        vault.withdrawPoolAmount(_tokenOut, amountOut, _receiver);
        require(amountOut >= _minOut, "GlpManager: insufficient output");

        emit RemoveLiquidity(_account, _tokenOut, _glpAmount, aumInUsdg, glpSupply, usdgAmount, amountOut);

        return amountOut;
    }

    function _validateHandler() private view {
        require(isHandler[msg.sender], "GlpManager: forbidden");
    }
}
