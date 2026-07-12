// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Script.sol";
import "../src/Tessera.sol";
import "../src/Oracles.sol";

/// @notice Deploys Tessera to Base mainnet.
///
///   Two instances:
///     1. Tessera (production)  - Chainlink + Pyth + Uniswap TWAP
///     2. Tessera (demo)        - Chainlink + Pyth + MockOracle
///
///   The demo instance exists so the consensus gate can be shown REJECTING a
///   manipulated feed on a live chain. The production instance is the honest
///   article. Both are real deployments; neither is a mockup.
///
/// Usage:
///   forge script script/Deploy.s.sol:Deploy \
///     --rpc-url $BASE_RPC --broadcast --verify -vvvv
contract Deploy is Script {
    // ---- Base mainnet addresses (all verified live) ----

    address constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;

    /// Chainlink ETH/USD. description() == "ETH / USD", 8 decimals.
    address constant CHAINLINK_ETH_USD = 0x71041dddad3595F9CEd3DcCFBe3D1F4b0a16Bb70;

    /// Pyth on Base. expo == -8.
    address constant PYTH = 0x8250f4aF4B972684F7b336503E2D6dFeDeB1487a;
    bytes32 constant PYTH_ETH_USD =
        0xff61491a931112ddf1bd8147cd1b641375f79f5825126d665480874634fd0ace;

    /// Uniswap V3 USDC/WETH pool. token0 = WETH (18), token1 = USDC (6).
    address constant UNI_POOL = 0xd0b53D9277642d899DF5C87A3966A349A798F224;
    uint32 constant TWAP_WINDOW = 1800;   // 30 min

    function run() external {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        address keeper = vm.envAddress("KEEPER_ADDRESS");

        vm.startBroadcast(pk);

        // -------------------------------------------------------------
        // Oracle adapters
        // -------------------------------------------------------------

        ChainlinkAdapter chainlink = new ChainlinkAdapter(CHAINLINK_ETH_USD);
        PythAdapter pyth = new PythAdapter(PYTH, PYTH_ETH_USD);
        UniswapTwapAdapter twap = new UniswapTwapAdapter(UNI_POOL, TWAP_WINDOW);

        console.log("ChainlinkAdapter :", address(chainlink));
        console.log("PythAdapter      :", address(pyth));
        console.log("UniswapTwapAdapter:", address(twap));

        // Sanity-read all three before we trust them with money
        (uint256 clPrice,) = chainlink.read();
        (uint256 pyPrice,) = pyth.read();
        (uint256 twPrice,) = twap.read();

        console.log("--- live readings (8dp) ---");
        console.log("Chainlink:", clPrice);
        console.log("Pyth     :", pyPrice);
        console.log("TWAP     :", twPrice);

        require(clPrice > 0, "chainlink dead");
        require(pyPrice > 0, "pyth dead");
        require(twPrice > 0, "twap dead");

        // -------------------------------------------------------------
        // 1. Production instance — three independent real feeds
        // -------------------------------------------------------------

        address[3] memory prodOracles =
            [address(chainlink), address(pyth), address(twap)];

        Tessera tessera = new Tessera(USDC, keeper, prodOracles);
        console.log("");
        console.log("TESSERA (production):", address(tessera));

        // -------------------------------------------------------------
        // 2. Demo instance — one feed is settable, so the consensus gate
        //    can be shown refusing a manipulated reading on a live chain.
        // -------------------------------------------------------------

        MockOracle mock = new MockOracle("Compromised-Feed");
        console.log("MockOracle (demo)  :", address(mock));

        address[3] memory demoOracles =
            [address(chainlink), address(pyth), address(mock)];

        Tessera demo = new Tessera(USDC, keeper, demoOracles);
        console.log("TESSERA (demo)     :", address(demo));

        // -------------------------------------------------------------
        // Demo-scale limits: real money, tiny amounts.
        // maxPayout 1 USDC, dailyCap 5 USDC, 20% floor, 60s cooldown.
        // -------------------------------------------------------------

        tessera.setLimits(1e6, 5e6, 2_000, 60);
        demo.setLimits(1e6, 5e6, 2_000, 60);

        console.log("");
        console.log("Limits set: maxPayout=1 USDC, dailyCap=5 USDC, floor=20%, cooldown=60s");

        vm.stopBroadcast();

        // -------------------------------------------------------------
        // Summary for the README / submission
        // -------------------------------------------------------------

        console.log("");
        console.log("=========== DEPLOYED ===========");
        console.log("USDC              ", USDC);
        console.log("Keeper (KeeperHub)", keeper);
        console.log("");
        console.log("ChainlinkAdapter  ", address(chainlink));
        console.log("PythAdapter       ", address(pyth));
        console.log("UniswapTwapAdapter", address(twap));
        console.log("MockOracle (demo) ", address(mock));
        console.log("");
        console.log("Tessera PROD      ", address(tessera));
        console.log("Tessera DEMO      ", address(demo));
        console.log("================================");
    }
}
