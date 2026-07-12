// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Script.sol";
import "../src/Tessera.sol";
import "../src/Oracles.sol";

/// @notice Deploys Tessera to Base mainnet.
///
/// ============================= WHY TWO ASSETS =============================
///
/// We set out to ship five. We shipped two, and the reason IS the argument for
/// this protocol.
///
/// Probing Base mainnet for live oracle feeds, measured against the block
/// timestamp at the moment of checking:
///
///     ASSET   CHAINLINK        PYTH              VERDICT
///     ETH     fresh (<1 min)   fresh (<1 min)    SHIPPED
///     BTC     fresh (<1 min)   fresh (<5 min)    SHIPPED
///     SOL     ~57 min stale    fresh             REJECTED
///     LINK    fresh            ~80 min stale     REJECTED
///     AERO    fresh            ~25 DAYS stale    REJECTED
///     DAI     fresh            ~101 DAYS stale   REJECTED
///
/// Pyth is pull-based: a feed only updates when somebody pays to push it.
/// Chainlink pushes on a heartbeat or deviation threshold, so a quiet feed on
/// an L2 can sit idle for the better part of an hour. Either way,
/// getPriceUnsafe() and latestRoundData() will serve you the last price they
/// ever saw — no error, no warning. The staleness is only visible if you check
/// the timestamp, and most integrations do not.
///
/// A protocol reading Pyth's DAI feed on Base today receives $1.00000061 and
/// believes it is current. That price is 101 days old.
///
/// The FIRST deployment attempt of this very script aborted with
/// "Chainlink SOL: STALE" and refused to deploy. That is not a bug. That is the
/// product working before it even reached mainnet.
///
/// So: two assets, every feed verified live and fast.
///
///     ETH   3 feeds  2-of-3   Chainlink + Pyth + Uniswap TWAP
///     BTC   2 feeds  2-of-2   Chainlink + Pyth
///
/// Only ETH has deep enough Base liquidity for a trustworthy TWAP, so only ETH
/// gets a third, structurally independent oracle class. With three feeds the
/// gate can OUTVOTE a compromised source. With two it can only DETECT
/// disagreement and fail closed. That is a real difference in assurance, and
/// assetInfo() exposes it rather than hiding it.
///
/// ==========================================================================
///
/// Usage:
///   forge script script/Deploy.s.sol:Deploy --rpc-url $BASE_RPC --broadcast -vvvv
contract Deploy is Script {
    address constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;

    // Chainlink aggregators — each verified via description()
    address constant CL_ETH = 0x71041dddad3595F9CEd3DcCFBe3D1F4b0a16Bb70;  // "ETH / USD"
    address constant CL_BTC = 0x64c911996D3c6aC71f9b455B1E8E7266BcbD848F;  // "BTC / USD"

    // Pyth — one contract, many feed IDs. All three verified fresh.
    address constant PYTH = 0x8250f4aF4B972684F7b336503E2D6dFeDeB1487a;

    bytes32 constant PY_ETH =
        0xff61491a931112ddf1bd8147cd1b641375f79f5825126d665480874634fd0ace;
    bytes32 constant PY_BTC =
        0xe62df6c8b4a85fe1a67db44dc12de5db330f7ac66b72dc658afedf0f4a415b43;

    // Uniswap V3 USDC/WETH on Base. token0 = WETH (18), token1 = USDC (6).
    // Verified: tick -201325 -> $1807.19, landing between Chainlink ($1808.93)
    // and Pyth ($1806.58) at the same block.
    address constant UNI_ETH_POOL = 0xd0b53D9277642d899DF5C87A3966A349A798F224;
    uint32  constant TWAP_WINDOW  = 1800;   // 30 min

    function run() external {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        address keeper = vm.envAddress("KEEPER_ADDRESS");

        vm.startBroadcast(pk);

        // -------------------------------------------------------------
        // Adapters
        // -------------------------------------------------------------

        ChainlinkAdapter clEth = new ChainlinkAdapter(CL_ETH);
        ChainlinkAdapter clBtc = new ChainlinkAdapter(CL_BTC);

        PythAdapter pyEth = new PythAdapter(PYTH, PY_ETH);
        PythAdapter pyBtc = new PythAdapter(PYTH, PY_BTC);

        UniswapTwapAdapter twapEth = new UniswapTwapAdapter(UNI_ETH_POOL, TWAP_WINDOW);

        // -------------------------------------------------------------
        // Read every feed before trusting any of them with money.
        // A dead or stale feed aborts the deploy.
        //
        // This is the check that caught DAI (101 days stale) and AERO (25 days)
        // and kept them out of this deployment.
        // -------------------------------------------------------------

        _verifyFeeds(clEth, clBtc, pyEth, pyBtc, twapEth);

        // -------------------------------------------------------------
        // Production
        // -------------------------------------------------------------

        Tessera tessera = new Tessera(USDC, keeper);

        // ETH — three independent oracle CLASSES: two reporting networks plus
        // onchain liquidity. Can identify and discard one compromised feed.
        tessera.registerAsset(
            "ETH",
            [address(clEth), address(pyEth), address(twapEth)],
            2   // 2-of-3
        );

        // BTC — two reporting networks. No Base pool deep enough to trust as a
        // third source, so this fails closed on disagreement but cannot outvote
        // a liar. Weaker than ETH, and declared as such.
        tessera.registerAsset("BTC", [address(clBtc), address(pyBtc), address(0)], 2);

        // Demo-scale limits: real money, tiny amounts.
        tessera.setLimits(1e6, 5e6, 2_000, 60);

        // -------------------------------------------------------------
        // Demo instance
        //
        // Identical, except ETH's third oracle is a MockOracle we control.
        // This lets the consensus gate be shown REFUSING a manipulated feed on
        // a live chain — not in a unit test, on Base mainnet.
        // -------------------------------------------------------------

        MockOracle mock = new MockOracle("Compromised-Feed");

        Tessera demo = new Tessera(USDC, keeper);
        demo.registerAsset(
            "ETH",
            [address(clEth), address(pyEth), address(mock)],
            2
        );
        demo.setLimits(1e6, 5e6, 2_000, 60);

        vm.stopBroadcast();

        // -------------------------------------------------------------
        // Summary
        // -------------------------------------------------------------

        console.log("");
        console.log("=========== TESSERA / BASE MAINNET ===========");
        console.log("USDC              ", USDC);
        console.log("Keeper (KeeperHub)", keeper);
        console.log("");
        console.log("TESSERA (prod)    ", address(tessera));
        console.log("TESSERA (demo)    ", address(demo));
        console.log("MockOracle (demo) ", address(mock));
        console.log("");
        console.log("--- adapters ---");
        console.log("Chainlink ETH     ", address(clEth));
        console.log("Chainlink BTC     ", address(clBtc));
        console.log("Pyth ETH          ", address(pyEth));
        console.log("Pyth BTC          ", address(pyBtc));
        console.log("Uniswap TWAP ETH  ", address(twapEth));
        console.log("");
        console.log("ETH : 3 feeds, 2-of-3  (can outvote a compromised source)");
        console.log("BTC : 2 feeds, 2-of-2  (fails closed, cannot outvote)");
        console.log("");
        console.log("SOL / LINK / AERO / DAI rejected: feeds too stale to trust.");
        console.log("=============================================");
    }

    /// @dev Read and validate every feed. Aborts the deploy on dead or stale.
    function _verifyFeeds(
        ChainlinkAdapter clEth,
        ChainlinkAdapter clBtc,
        PythAdapter pyEth,
        PythAdapter pyBtc,
        UniswapTwapAdapter twapEth
    ) internal view {
        console.log("--- live oracle readings (8dp) ---");

        _check("Chainlink ETH", clEth.read);
        _check("Chainlink BTC", clBtc.read);
        _check("Pyth      ETH", pyEth.read);
        _check("Pyth      BTC", pyBtc.read);
        _check("TWAP      ETH", twapEth.read);
    }

    /// @dev A feed must be alive AND fresh. Pyth on Base will happily serve you
    ///      a 101-day-old price with no error, so freshness is not optional.
    function _check(
        string memory label,
        function() external view returns (uint256, uint64) readFn
    ) internal view {
        (uint256 price, uint64 ts) = readFn();

        console.log(label, price);

        require(price > 0, string.concat(label, ": DEAD"));
        require(
            uint64(block.timestamp) - ts <= 3600,
            string.concat(label, ": STALE")
        );
    }
}
