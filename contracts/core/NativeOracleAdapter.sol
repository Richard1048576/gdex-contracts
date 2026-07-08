// SPDX-License-Identifier: MIT

pragma solidity 0.6.12;
pragma experimental ABIEncoderV2;

import "../access/Governable.sol";
import "../libraries/math/SafeMath.sol";
import "../oracle/interfaces/INativeOracle.sol";
import "./interfaces/IVaultPriceFeed.sol";

contract NativeOracleAdapter is IVaultPriceFeed, Governable {
    using SafeMath for uint256;

    uint32 public constant SOURCE_TYPE_PRICE_FEED = 3;
    uint256 public constant PRICE_PRECISION = 10 ** 30;
    uint256 public constant ONE_USD = PRICE_PRECISION;
    uint256 public constant BASIS_POINTS_DIVISOR = 10000;
    uint256 public constant MAX_SPREAD_BASIS_POINTS = 50;
    uint256 public constant MAX_ADJUSTMENT_BASIS_POINTS = 20;
    uint256 public constant MAX_TIME_PARAMETER = 30 days;
    uint256 public constant MAX_TWAP_SAMPLES = 64;

    struct TokenConfig {
        bool isConfigured;
        bool isStrictStable;
        uint256 sourceId;
        uint256 minPrice;
        uint256 maxPrice;
        uint256 maxAge;
        uint256 maxSrcTsDivergence;
        uint256 maxDeviationBasisPoints;
        uint256 twapInterval;
        uint256 twapMaxSamples;
    }

    INativeOracle public nativeOracle;

    bool public isAmmEnabled = false;
    bool public isSecondaryPriceEnabled = false;
    bool public useV2Pricing = false;
    bool public favorPrimaryPrice = false;
    uint256 public priceSampleSpace = 3;
    uint256 public maxStrictPriceDeviation = 0;
    uint256 public spreadThresholdBasisPoints = 30;
    // Minimum number of in-window samples a TWAP must average. Default 1 preserves behaviour;
    // set >1 so a single-nonce spike cannot drive liquidation pricing (requires push cadence
    // faster than twapInterval / twapMinSamples, else TWAP reads revert -- fail-safe, not fail-open).
    uint256 public twapMinSamples = 1;

    mapping(address => TokenConfig) public tokenConfigs;
    mapping(address => uint256) public spreadBasisPoints;
    mapping(address => uint256) public override adjustmentBasisPoints;
    mapping(address => bool) public override isAdjustmentAdditive;
    mapping(address => uint256) public lastAdjustmentTimings;

    event SetNativeOracle(address nativeOracle);
    event SetNativeTokenConfig(
        address indexed token,
        uint256 sourceId,
        bool isStrictStable,
        uint256 minPrice,
        uint256 maxPrice,
        uint256 maxAge,
        uint256 maxSrcTsDivergence,
        uint256 maxDeviationBasisPoints,
        uint256 twapInterval,
        uint256 twapMaxSamples
    );

    constructor(address _nativeOracle) public {
        require(_nativeOracle != address(0), "NativeOracleAdapter: invalid oracle");
        nativeOracle = INativeOracle(_nativeOracle);
    }

    function setNativeOracle(address _nativeOracle) external onlyGov {
        require(_nativeOracle != address(0), "NativeOracleAdapter: invalid oracle");
        nativeOracle = INativeOracle(_nativeOracle);
        emit SetNativeOracle(_nativeOracle);
    }

    function setAdjustment(address _token, bool _isAdditive, uint256 _adjustmentBps) external override onlyGov {
        require(_adjustmentBps <= MAX_ADJUSTMENT_BASIS_POINTS, "NativeOracleAdapter: invalid adjustment");
        isAdjustmentAdditive[_token] = _isAdditive;
        adjustmentBasisPoints[_token] = _adjustmentBps;
        lastAdjustmentTimings[_token] = block.timestamp;
    }

    function setUseV2Pricing(bool _useV2Pricing) external override onlyGov {
        useV2Pricing = _useV2Pricing;
    }

    function setIsAmmEnabled(bool _isEnabled) external override onlyGov {
        require(!_isEnabled, "NativeOracleAdapter: AMM disabled");
        isAmmEnabled = false;
    }

    function setIsSecondaryPriceEnabled(bool _isEnabled) external override onlyGov {
        require(!_isEnabled, "NativeOracleAdapter: secondary disabled");
        isSecondaryPriceEnabled = false;
    }

    function setSpreadBasisPoints(address _token, uint256 _spreadBasisPoints) external override onlyGov {
        require(_spreadBasisPoints <= MAX_SPREAD_BASIS_POINTS, "NativeOracleAdapter: invalid spread");
        spreadBasisPoints[_token] = _spreadBasisPoints;
    }

    function setSpreadThresholdBasisPoints(uint256 _spreadThresholdBasisPoints) external override onlyGov {
        spreadThresholdBasisPoints = _spreadThresholdBasisPoints;
    }

    function setFavorPrimaryPrice(bool _favorPrimaryPrice) external override onlyGov {
        favorPrimaryPrice = _favorPrimaryPrice;
    }

    function setPriceSampleSpace(uint256 _priceSampleSpace) external override onlyGov {
        require(_priceSampleSpace > 0 && _priceSampleSpace <= MAX_TWAP_SAMPLES, "NativeOracleAdapter: invalid samples");
        priceSampleSpace = _priceSampleSpace;
    }

    function setMaxStrictPriceDeviation(uint256 _maxStrictPriceDeviation) external override onlyGov {
        maxStrictPriceDeviation = _maxStrictPriceDeviation;
    }

    function setTwapMinSamples(uint256 _twapMinSamples) external onlyGov {
        require(_twapMinSamples > 0 && _twapMinSamples <= MAX_TWAP_SAMPLES, "NativeOracleAdapter: invalid twap min");
        twapMinSamples = _twapMinSamples;
    }

    function setTokenConfig(
        address _token,
        address _priceFeed,
        uint256,
        bool _isStrictStable
    ) external override onlyGov {
        TokenConfig memory config = tokenConfigs[_token];
        _setTokenConfig(
            _token,
            uint256(uint160(_priceFeed)),
            _isStrictStable,
            config.minPrice,
            config.maxPrice,
            config.maxAge == 0 ? 30 minutes : config.maxAge,
            config.maxSrcTsDivergence == 0 ? 5 minutes : config.maxSrcTsDivergence,
            config.maxDeviationBasisPoints == 0 ? 500 : config.maxDeviationBasisPoints,
            config.twapInterval == 0 ? 5 minutes : config.twapInterval,
            config.twapMaxSamples == 0 ? priceSampleSpace : config.twapMaxSamples
        );
    }

    function setTokenConfig(
        address _token,
        uint256 _sourceId,
        bool _isStrictStable,
        uint256 _minPrice,
        uint256 _maxPrice,
        uint256 _maxAge,
        uint256 _maxSrcTsDivergence,
        uint256 _maxDeviationBasisPoints,
        uint256 _twapInterval,
        uint256 _twapMaxSamples
    ) external onlyGov {
        _setTokenConfig(
            _token,
            _sourceId,
            _isStrictStable,
            _minPrice,
            _maxPrice,
            _maxAge,
            _maxSrcTsDivergence,
            _maxDeviationBasisPoints,
            _twapInterval,
            _twapMaxSamples
        );
    }

    function getPrice(
        address _token,
        bool _maximise,
        bool _includeAmmPrice,
        bool
    ) public override view returns (uint256) {
        uint256 price = _includeAmmPrice ? _getLatestPrice(_token) : _getTwapPrice(_token);
        price = _applyStrictStable(_token, price, _maximise);
        price = _applySpread(_token, price, _maximise);
        return _applyAdjustment(_token, price);
    }

    function getAmmPrice(address) external override view returns (uint256) {
        return 0;
    }

    function getLatestPrimaryPrice(address _token) public override view returns (uint256) {
        return _getLatestPrice(_token);
    }

    function getPrimaryPrice(address _token, bool) external override view returns (uint256) {
        return _getLatestPrice(_token);
    }

    function getLatestNonce(address _token) external view returns (uint128) {
        TokenConfig memory config = _getConfig(_token);
        return nativeOracle.getLatestNonce(SOURCE_TYPE_PRICE_FEED, config.sourceId);
    }

    function getSourceId(address _token) external view returns (uint256) {
        return _getConfig(_token).sourceId;
    }

    function _setTokenConfig(
        address _token,
        uint256 _sourceId,
        bool _isStrictStable,
        uint256 _minPrice,
        uint256 _maxPrice,
        uint256 _maxAge,
        uint256 _maxSrcTsDivergence,
        uint256 _maxDeviationBasisPoints,
        uint256 _twapInterval,
        uint256 _twapMaxSamples
    ) private {
        require(_token != address(0), "NativeOracleAdapter: invalid token");
        require(_maxAge > 0 && _maxAge <= MAX_TIME_PARAMETER, "NativeOracleAdapter: maxAge seconds");
        require(_maxSrcTsDivergence <= MAX_TIME_PARAMETER, "NativeOracleAdapter: srcTs seconds");
        require(_twapInterval > 0 && _twapInterval <= MAX_TIME_PARAMETER, "NativeOracleAdapter: twap seconds");
        require(_twapMaxSamples > 0 && _twapMaxSamples <= MAX_TWAP_SAMPLES, "NativeOracleAdapter: invalid twap samples");
        require(_maxDeviationBasisPoints <= BASIS_POINTS_DIVISOR, "NativeOracleAdapter: invalid deviation");
        require(_maxPrice == 0 || _minPrice <= _maxPrice, "NativeOracleAdapter: invalid bounds");

        tokenConfigs[_token] = TokenConfig({
            isConfigured: true,
            isStrictStable: _isStrictStable,
            sourceId: _sourceId,
            minPrice: _minPrice,
            maxPrice: _maxPrice,
            maxAge: _maxAge,
            maxSrcTsDivergence: _maxSrcTsDivergence,
            maxDeviationBasisPoints: _maxDeviationBasisPoints,
            twapInterval: _twapInterval,
            twapMaxSamples: _twapMaxSamples
        });

        emit SetNativeTokenConfig(
            _token,
            _sourceId,
            _isStrictStable,
            _minPrice,
            _maxPrice,
            _maxAge,
            _maxSrcTsDivergence,
            _maxDeviationBasisPoints,
            _twapInterval,
            _twapMaxSamples
        );

        _getLatestPrice(_token);
    }

    function _getConfig(address _token) private view returns (TokenConfig memory) {
        TokenConfig memory config = tokenConfigs[_token];
        require(config.isConfigured, "NativeOracleAdapter: token not configured");
        return config;
    }

    function _getLatestPrice(address _token) private view returns (uint256) {
        TokenConfig memory config = _getConfig(_token);
        uint128 nonce = nativeOracle.getLatestNonce(SOURCE_TYPE_PRICE_FEED, config.sourceId);
        require(nonce > 0, "NativeOracleAdapter: no price nonce");

        INativeOracle.DataRecord memory record = nativeOracle.getRecord(SOURCE_TYPE_PRICE_FEED, config.sourceId, nonce);
        uint256 price = _decodeAndValidateRecord(config, record, true);
        _validateAdjacentDeviation(config, nonce, price);
        return price;
    }

    function _getTwapPrice(address _token) private view returns (uint256) {
        TokenConfig memory config = _getConfig(_token);
        uint128 nonce = nativeOracle.getLatestNonce(SOURCE_TYPE_PRICE_FEED, config.sourceId);
        require(nonce > 0, "NativeOracleAdapter: no price nonce");

        INativeOracle.DataRecord memory latestRecord =
            nativeOracle.getRecord(SOURCE_TYPE_PRICE_FEED, config.sourceId, nonce);
        uint256 latestPrice = _decodeAndValidateRecord(config, latestRecord, true);
        _validateAdjacentDeviation(config, nonce, latestPrice);

        uint256 total = 0;
        uint256 count = 0;
        uint256 checked = 0;
        uint128 cursor = nonce;
        while (cursor > 0 && checked < config.twapMaxSamples) {
            INativeOracle.DataRecord memory record =
                nativeOracle.getRecord(SOURCE_TYPE_PRICE_FEED, config.sourceId, cursor);
            if (record.recordedAt > 0) {
                if (uint256(record.recordedAt) > block.timestamp) {
                    revert("NativeOracleAdapter: future record");
                }
                if (block.timestamp.sub(uint256(record.recordedAt)) <= config.twapInterval) {
                    total = total.add(_decodeAndValidateRecord(config, record, true));
                    count = count.add(1);
                } else {
                    break;
                }
            }
            checked = checked.add(1);
            cursor = cursor - 1;
        }

        require(count >= twapMinSamples, "NativeOracleAdapter: insufficient twap samples");
        return total.div(count);
    }

    function _decodeAndValidateRecord(
        TokenConfig memory _config,
        INativeOracle.DataRecord memory _record,
        bool _checkFreshness
    ) private view returns (uint256) {
        require(_record.recordedAt > 0, "NativeOracleAdapter: no price");
        require(_record.data.length > 0, "NativeOracleAdapter: empty price");

        (uint256 rawPrice, uint8 decimals, uint64 srcTs) = abi.decode(_record.data, (uint256, uint8, uint64));
        require(rawPrice > 0, "NativeOracleAdapter: zero price");
        require(srcTs > 0, "NativeOracleAdapter: zero srcTs");
        require(decimals <= 60, "NativeOracleAdapter: invalid decimals");

        uint256 recordedAt = uint256(_record.recordedAt);
        uint256 sourceTs = uint256(srcTs);
        uint256 divergence = recordedAt > sourceTs ? recordedAt.sub(sourceTs) : sourceTs.sub(recordedAt);
        require(divergence <= _config.maxSrcTsDivergence, "NativeOracleAdapter: srcTs divergence");

        if (_checkFreshness) {
            require(recordedAt <= block.timestamp, "NativeOracleAdapter: future record");
            require(block.timestamp.sub(recordedAt) <= _config.maxAge, "NativeOracleAdapter: stale price");
        }

        uint256 price = _normalizePrice(rawPrice, decimals);
        require(price > 0, "NativeOracleAdapter: normalized zero");
        require(_config.minPrice == 0 || price >= _config.minPrice, "NativeOracleAdapter: below min");
        require(_config.maxPrice == 0 || price <= _config.maxPrice, "NativeOracleAdapter: above max");
        return price;
    }

    function _normalizePrice(uint256 _price, uint8 _decimals) private pure returns (uint256) {
        if (_decimals == 30) {
            return _price;
        }
        if (_decimals < 30) {
            return _price.mul(10 ** uint256(30 - _decimals));
        }
        return _price.div(10 ** uint256(_decimals - 30));
    }

    function _validateAdjacentDeviation(TokenConfig memory _config, uint128 _latestNonce, uint256 _latestPrice) private view {
        if (_config.maxDeviationBasisPoints == 0 || _latestNonce <= 1) {
            return;
        }

        uint256 checked = 0;
        uint128 cursor = _latestNonce - 1;
        while (cursor > 0 && checked < _config.twapMaxSamples) {
            INativeOracle.DataRecord memory record =
                nativeOracle.getRecord(SOURCE_TYPE_PRICE_FEED, _config.sourceId, cursor);
            if (record.recordedAt > 0) {
                uint256 previousPrice = _decodeAndValidateRecord(_config, record, false);
                uint256 diff = _latestPrice > previousPrice ? _latestPrice.sub(previousPrice) : previousPrice.sub(_latestPrice);
                require(
                    diff.mul(BASIS_POINTS_DIVISOR) <= previousPrice.mul(_config.maxDeviationBasisPoints),
                    "NativeOracleAdapter: max deviation"
                );
                return;
            }
            checked = checked.add(1);
            cursor = cursor - 1;
        }
    }

    function _applyStrictStable(address _token, uint256 _price, bool _maximise) private view returns (uint256) {
        if (!tokenConfigs[_token].isStrictStable) {
            return _price;
        }

        uint256 delta = _price > ONE_USD ? _price.sub(ONE_USD) : ONE_USD.sub(_price);
        if (delta <= maxStrictPriceDeviation) {
            return ONE_USD;
        }
        if (_maximise && _price > ONE_USD) {
            return _price;
        }
        if (!_maximise && _price < ONE_USD) {
            return _price;
        }
        return ONE_USD;
    }

    function _applySpread(address _token, uint256 _price, bool _maximise) private view returns (uint256) {
        uint256 spreadBps = spreadBasisPoints[_token];
        if (spreadBps == 0) {
            return _price;
        }
        if (_maximise) {
            return _price.mul(BASIS_POINTS_DIVISOR.add(spreadBps)).div(BASIS_POINTS_DIVISOR);
        }
        return _price.mul(BASIS_POINTS_DIVISOR.sub(spreadBps)).div(BASIS_POINTS_DIVISOR);
    }

    function _applyAdjustment(address _token, uint256 _price) private view returns (uint256) {
        uint256 adjustmentBps = adjustmentBasisPoints[_token];
        if (adjustmentBps == 0) {
            return _price;
        }
        if (isAdjustmentAdditive[_token]) {
            return _price.mul(BASIS_POINTS_DIVISOR.add(adjustmentBps)).div(BASIS_POINTS_DIVISOR);
        }
        return _price.mul(BASIS_POINTS_DIVISOR.sub(adjustmentBps)).div(BASIS_POINTS_DIVISOR);
    }
}
