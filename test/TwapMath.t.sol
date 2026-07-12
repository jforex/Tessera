// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "../src/Oracles.sol";

/// @notice Fake pool that replays a known tick, so we can check the maths
///         against a real observation from Base mainnet.
contract FakePool {
    int24 public tick;

    constructor(int24 _tick) {
        tick = _tick;
    }

    function observe(uint32[] calldata secondsAgos)
        external
        view
        returns (int56[] memory tickCumulatives, uint160[] memory spl)
    {
        uint32 window = secondsAgos[0];

        tickCumulatives = new int56[](2);
        spl = new uint160[](2);

        // Constant tick over the window: cumulative delta = tick * window
        tickCumulatives[0] = 0;
        tickCumulatives[1] = int56(tick) * int56(uint56(window));
    }
}

contract TwapMathTest is Test {
    /// @notice Real observation from Base mainnet USDC/WETH pool:
    ///         slot0().tick == -201325
    ///         Chainlink said $1808.93, Pyth said $1806.58 at the same moment.
    ///         The TWAP must land in that neighbourhood or the maths is wrong.
    function test_tick_matches_live_base_pool_price() public {
        FakePool pool = new FakePool(-201325);
        UniswapTwapAdapter twap = new UniswapTwapAdapter(address(pool), 1800);

        (uint256 price, uint64 ts) = twap.read();

        emit log_named_uint("TWAP price (8dp)", price);
        emit log_named_uint("TWAP price (USD)", price / 1e8);

        assertGt(ts, 0, "no timestamp");

        // Must sit within ~2% of the ~$1807 the other two feeds reported
        // at the same block. 8 decimals: $1807 == 180_700_000_000
        assertGt(price, 1_770e8, "price too low - maths wrong");
        assertLt(price, 1_850e8, "price too high - maths wrong");
    }

    function test_price_is_eight_decimals() public {
        FakePool pool = new FakePool(-201325);
        UniswapTwapAdapter twap = new UniswapTwapAdapter(address(pool), 1800);

        (uint256 price,) = twap.read();

        // $1807 at 8dp is ~1.8e11. Anything wildly off means a scaling bug.
        assertGt(price, 1e11, "scale too small");
        assertLt(price, 1e13, "scale too large");
    }
}
