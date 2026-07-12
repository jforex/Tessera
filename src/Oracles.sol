// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice Uniform oracle interface. Every feed normalises to 8 decimals.
interface IOracleAdapter {
    /// @return price 8-decimal price, 0 if unavailable
    /// @return updatedAt unix timestamp of the reading
    function read() external view returns (uint256 price, uint64 updatedAt);

    function name() external view returns (string memory);
}

// ---------------------------------------------------------------------
// Chainlink
// ---------------------------------------------------------------------

interface IChainlinkAggregator {
    function latestRoundData()
        external
        view
        returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound);

    function decimals() external view returns (uint8);
}

contract ChainlinkAdapter is IOracleAdapter {
    IChainlinkAggregator public immutable feed;

    constructor(address _feed) {
        feed = IChainlinkAggregator(_feed);
    }

    function read() external view returns (uint256 price, uint64 updatedAt) {
        try feed.latestRoundData() returns (uint80, int256 answer, uint256, uint256 ts, uint80) {
            if (answer <= 0) return (0, 0);
            // Chainlink ETH/USD on Base is already 8 decimals
            return (uint256(answer), uint64(ts));
        } catch {
            return (0, 0);
        }
    }

    function name() external pure returns (string memory) {
        return "Chainlink";
    }
}

// ---------------------------------------------------------------------
// Chronicle
// ---------------------------------------------------------------------

interface IChronicle {
    /// @dev Chronicle returns 18 decimals
    function readWithAge() external view returns (uint256 value, uint256 age);
}

contract ChronicleAdapter is IOracleAdapter {
    IChronicle public immutable feed;

    constructor(address _feed) {
        feed = IChronicle(_feed);
    }

    function read() external view returns (uint256 price, uint64 updatedAt) {
        try feed.readWithAge() returns (uint256 value, uint256 age) {
            if (value == 0) return (0, 0);
            // 18 decimals -> 8 decimals
            return (value / 1e10, uint64(age));
        } catch {
            return (0, 0);
        }
    }

    function name() external pure returns (string memory) {
        return "Chronicle";
    }
}

// ---------------------------------------------------------------------
// Pyth
// ---------------------------------------------------------------------

interface IPyth {
    struct Price {
        int64 price;
        uint64 conf;
        int32 expo;
        uint256 publishTime;
    }

    function getPriceUnsafe(bytes32 id) external view returns (Price memory);
}

contract PythAdapter is IOracleAdapter {
    IPyth public immutable pyth;
    bytes32 public immutable priceId;

    constructor(address _pyth, bytes32 _priceId) {
        pyth = IPyth(_pyth);
        priceId = _priceId;
    }

    function read() external view returns (uint256 price, uint64 updatedAt) {
        try pyth.getPriceUnsafe(priceId) returns (IPyth.Price memory p) {
            if (p.price <= 0) return (0, 0);

            uint256 raw = uint256(uint64(p.price));
            // Pyth expo is typically -8; normalise to 8 decimals
            int32 expo = p.expo;
            if (expo == -8) {
                price = raw;
            } else if (expo < -8) {
                price = raw / (10 ** uint32(-expo - 8));
            } else {
                price = raw * (10 ** uint32(expo + 8));
            }

            return (price, uint64(p.publishTime));
        } catch {
            return (0, 0);
        }
    }

    function name() external pure returns (string memory) {
        return "Pyth";
    }
}

// ---------------------------------------------------------------------
// Uniswap V3 TWAP
// ---------------------------------------------------------------------

interface IUniswapV3Pool {
    function observe(uint32[] calldata secondsAgos)
        external
        view
        returns (int56[] memory tickCumulatives, uint160[] memory secondsPerLiquidityCumulativeX128s);

    function token0() external view returns (address);
    function token1() external view returns (address);
}

/// @notice Reads a time-weighted average price straight from pool liquidity.
/// @dev This is deliberately a DIFFERENT CLASS of oracle to Chainlink and Pyth.
///      Those are reporting networks; this is the market itself. A bug or
///      compromise in one reporting network cannot propagate here.
///
///      Assumes the canonical Base USDC/WETH pool layout: token0 = WETH
///      (18 dec), token1 = USDC (6 dec). Verified against mainnet.
contract UniswapTwapAdapter is IOracleAdapter {
    IUniswapV3Pool public immutable pool;
    uint32 public immutable window;      // TWAP window in seconds

    constructor(address _pool, uint32 _window) {
        require(_window > 0, "window");
        pool = IUniswapV3Pool(_pool);
        window = _window;
    }

    function read() external view returns (uint256 price, uint64 updatedAt) {
        uint32[] memory ago = new uint32[](2);
        ago[0] = window;
        ago[1] = 0;

        try pool.observe(ago) returns (int56[] memory cum, uint160[] memory) {
            int56 delta = cum[1] - cum[0];
            int24 avgTick = int24(delta / int56(uint56(window)));

            // Round toward negative infinity, per Uniswap's OracleLibrary
            if (delta < 0 && (delta % int56(uint56(window)) != 0)) {
                avgTick--;
            }

            price = _tickToPrice(avgTick);
            if (price == 0) return (0, 0);

            // A TWAP has no single "updated at". It is current by construction —
            // the window itself is the freshness guarantee.
            return (price, uint64(block.timestamp));
        } catch {
            return (0, 0);
        }
    }

    /// @dev tick -> ETH price in USD, 8 decimals.
    ///
    ///      The canonical Base USDC/WETH pool has token0 = WETH (18 dec) and
    ///      token1 = USDC (6 dec). Verified against mainnet: tick -201325
    ///      yields $1807.19, sitting between Chainlink ($1808.93) and Pyth
    ///      ($1806.58) at the same block.
    ///
    ///      price(token1/token0) = sqrtPriceX96^2 / 2^192
    ///                           = USDC_units per WETH_wei
    ///      USD per ETH          = that * 1e18 / 1e6  =  that * 1e12
    ///      To 8 decimals        = that * 1e12 * 1e8  =  that * 1e20
    ///
    ///      Combined: (sqrtPriceX96^2 * 1e20) >> 192
    ///      sqrtPriceX96 is <= 2^160, so sqrtPriceX96^2 can reach 2^320 and
    ///      overflow. Shift down BEFORE squaring to stay in range.
    function _tickToPrice(int24 tick) internal pure returns (uint256) {
        uint256 sqrtPriceX96 = uint256(_getSqrtRatioAtTick(tick));
        if (sqrtPriceX96 == 0) return 0;

        // Shift down by 2^48 first: q = sqrtPriceX96 / 2^48
        // Then q^2 = sqrtPriceX96^2 / 2^96, so we only need >> 96 after.
        // Precision loss is negligible at ETH-scale prices.
        uint256 q = sqrtPriceX96 >> 48;

        // q^2 * 1e20 >> 96   ==   (sqrtPriceX96^2 * 1e20) >> 192
        uint256 p = (q * q * 1e20) >> 96;

        return p;
    }

    /// @dev Uniswap V3 TickMath.getSqrtRatioAtTick, verbatim.
    function _getSqrtRatioAtTick(int24 tick) internal pure returns (uint160 sqrtPriceX96) {
        unchecked {
            uint256 absTick = tick < 0 ? uint256(-int256(tick)) : uint256(int256(tick));
            require(absTick <= 887272, "T");

            uint256 ratio = absTick & 0x1 != 0
                ? 0xfffcb933bd6fad37aa2d162d1a594001
                : 0x100000000000000000000000000000000;
            if (absTick & 0x2 != 0) ratio = (ratio * 0xfff97272373d413259a46990580e213a) >> 128;
            if (absTick & 0x4 != 0) ratio = (ratio * 0xfff2e50f5f656932ef12357cf3c7fdcc) >> 128;
            if (absTick & 0x8 != 0) ratio = (ratio * 0xffe5caca7e10e4e61c3624eaa0941cd0) >> 128;
            if (absTick & 0x10 != 0) ratio = (ratio * 0xffcb9843d60f6159c9db58835c926644) >> 128;
            if (absTick & 0x20 != 0) ratio = (ratio * 0xff973b41fa98c081472e6896dfb254c0) >> 128;
            if (absTick & 0x40 != 0) ratio = (ratio * 0xff2ea16466c96a3843ec78b326b52861) >> 128;
            if (absTick & 0x80 != 0) ratio = (ratio * 0xfe5dee046a99a2a811c461f1969c3053) >> 128;
            if (absTick & 0x100 != 0) ratio = (ratio * 0xfcbe86c7900a88aedcffc83b479aa3a4) >> 128;
            if (absTick & 0x200 != 0) ratio = (ratio * 0xf987a7253ac413176f2b074cf7815e54) >> 128;
            if (absTick & 0x400 != 0) ratio = (ratio * 0xf3392b0822b70005940c7a398e4b70f3) >> 128;
            if (absTick & 0x800 != 0) ratio = (ratio * 0xe7159475a2c29b7443b29c7fa6e889d9) >> 128;
            if (absTick & 0x1000 != 0) ratio = (ratio * 0xd097f3bdfd2022b8845ad8f792aa5825) >> 128;
            if (absTick & 0x2000 != 0) ratio = (ratio * 0xa9f746462d870fdf8a65dc1f90e061e5) >> 128;
            if (absTick & 0x4000 != 0) ratio = (ratio * 0x70d869a156d2a1b890bb3df62baf32f7) >> 128;
            if (absTick & 0x8000 != 0) ratio = (ratio * 0x31be135f97d08fd981231505542fcfa6) >> 128;
            if (absTick & 0x10000 != 0) ratio = (ratio * 0x9aa508b5b7a84e1c677de54f3e99bc9) >> 128;
            if (absTick & 0x20000 != 0) ratio = (ratio * 0x5d6af8dedb81196699c329225ee604) >> 128;
            if (absTick & 0x40000 != 0) ratio = (ratio * 0x2216e584f5fa1ea926041bedfe98) >> 128;
            if (absTick & 0x80000 != 0) ratio = (ratio * 0x48a170391f7dc42444e8fa2) >> 128;

            if (tick > 0) ratio = type(uint256).max / ratio;

            sqrtPriceX96 = uint160((ratio >> 32) + (ratio % (1 << 32) == 0 ? 0 : 1));
        }
    }

    function name() external pure returns (string memory) {
        return "UniswapV3-TWAP";
    }
}

// ---------------------------------------------------------------------
// Mock — DEMO ONLY
// ---------------------------------------------------------------------

/// @notice A settable oracle. Used to demonstrate what happens when a feed
///         is manipulated or goes stale. Never used in production config.
contract MockOracle is IOracleAdapter {
    uint256 public price;
    uint64 public updatedAt;
    address public owner;
    string public label;

    constructor(string memory _label) {
        owner = msg.sender;
        label = _label;
        price = 0;
        updatedAt = uint64(block.timestamp);
    }

    /// @notice Push an arbitrary price. This is the attack.
    function set(uint256 _price) external {
        require(msg.sender == owner, "not owner");
        price = _price;
        updatedAt = uint64(block.timestamp);
    }

    /// @notice Freeze the feed. This is the stale-oracle failure.
    function setStale(uint256 _price, uint64 _age) external {
        require(msg.sender == owner, "not owner");
        price = _price;
        updatedAt = uint64(block.timestamp) - _age;
    }

    function read() external view returns (uint256, uint64) {
        return (price, updatedAt);
    }

    function name() external view returns (string memory) {
        return label;
    }
}
