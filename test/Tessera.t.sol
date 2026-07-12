// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "../src/Tessera.sol";
import "../src/Oracles.sol";

contract MockUSDC {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address to, uint256 amt) external { balanceOf[to] += amt; }
    function approve(address s, uint256 a) external returns (bool) { allowance[msg.sender][s] = a; return true; }
    function transfer(address to, uint256 a) external returns (bool) {
        require(balanceOf[msg.sender] >= a, "bal");
        balanceOf[msg.sender] -= a; balanceOf[to] += a; return true;
    }
    function transferFrom(address f, address to, uint256 a) external returns (bool) {
        require(balanceOf[f] >= a && allowance[f][msg.sender] >= a, "x");
        allowance[f][msg.sender] -= a; balanceOf[f] -= a; balanceOf[to] += a; return true;
    }
}

contract TesseraTest is Test {
    Tessera t;
    MockUSDC usdc;

    // ETH: three feeds, 2-of-3 (can outvote a liar)
    MockOracle ethChainlink;
    MockOracle ethPyth;
    MockOracle ethTwap;

    // BTC: two feeds, 2-of-2 (fails closed, cannot outvote)
    MockOracle btcChainlink;
    MockOracle btcPyth;

    address owner  = address(0xA1);
    address keeper = address(0xA2);
    address lp     = address(0xB1);
    address buyer  = address(0xB2);

    bytes32 ETH;
    bytes32 BTC;

    uint256 constant ETH_1800 = 1800e8;
    uint256 constant ETH_1500 = 1500e8;
    uint256 constant SOL_200  = 200e8;

    function setUp() public {
        vm.warp(1_000_000);

        usdc = new MockUSDC();

        ethChainlink = new MockOracle("Chainlink");
        ethPyth      = new MockOracle("Pyth");
        ethTwap      = new MockOracle("UniswapV3-TWAP");
        btcChainlink = new MockOracle("Chainlink");
        btcPyth      = new MockOracle("Pyth");

        vm.startPrank(owner);
        t = new Tessera(address(usdc), keeper);

        // ETH — three independent feeds, quorum 2
        t.registerAsset(
            "ETH",
            [address(ethChainlink), address(ethPyth), address(ethTwap)],
            2
        );

        // BTC — no Base liquidity, so only two reporting feeds, quorum 2-of-2
        t.registerAsset(
            "BTC",
            [address(btcChainlink), address(btcPyth), address(0)],
            2
        );
        vm.stopPrank();

        ETH = keccak256(bytes("ETH"));
        BTC = keccak256(bytes("BTC"));

        usdc.mint(lp, 100_000e6);
        vm.startPrank(lp);
        usdc.approve(address(t), type(uint256).max);
        t.deposit(100_000e6);
        vm.stopPrank();

        usdc.mint(buyer, 10_000e6);
        vm.prank(buyer);
        usdc.approve(address(t), type(uint256).max);
    }

    // -----------------------------------------------------------------
    // helpers
    // -----------------------------------------------------------------

    function _setEth(uint256 a, uint256 b, uint256 c) internal {
        ethChainlink.set(a);
        ethPyth.set(b);
        ethTwap.set(c);
    }

    function _setBtc(uint256 a, uint256 b) internal {
        btcChainlink.set(a);
        btcPyth.set(b);
    }

    function _ethPolicy() internal returns (uint256) {
        vm.prank(buyer);
        return t.openPolicy(ETH, ETH_1500, 1_000e6, 30 days);
    }

    function _btcPolicy() internal returns (uint256) {
        vm.prank(buyer);
        return t.openPolicy(BTC, 50000e8, 1_000e6, 30 days);
    }

    // =================================================================
    // Asset registry
    // =================================================================

    function test_registry_records_both_assets() public view {
        assertEq(t.assetCount(), 2);
    }

    function test_registry_reports_eth_as_three_feed_two_of_three() public view {
        (string memory sym,, uint8 count, uint8 quorum, bool enabled) = t.assetInfo(ETH);

        assertEq(sym, "ETH");
        assertEq(count, 3, "ETH should have 3 feeds");
        assertEq(quorum, 2, "ETH should be 2-of-3");
        assertTrue(enabled);
    }

    /// @notice BTC's weaker assurance is VISIBLE, not hidden. Two feeds means
    ///         the gate fails closed on disagreement but cannot outvote a liar.
    function test_registry_reports_sol_as_two_feed_two_of_two() public view {
        (string memory sym,, uint8 count, uint8 quorum, bool enabled) = t.assetInfo(BTC);

        assertEq(sym, "BTC");
        assertEq(count, 2, "BTC should have 2 feeds");
        assertEq(quorum, 2, "BTC should be 2-of-2");
        assertTrue(enabled);
    }

    /// @notice A single oracle is not a consensus gate. Refuse to pretend.
    function test_registry_rejects_single_oracle_asset() public {
        vm.prank(owner);
        vm.expectRevert(Tessera.BadPolicy.selector);
        t.registerAsset("FAKE", [address(ethChainlink), address(0), address(0)], 2);
    }

    function test_registry_rejects_quorum_above_oracle_count() public {
        vm.prank(owner);
        vm.expectRevert(Tessera.BadPolicy.selector);
        t.registerAsset("BAD", [address(btcChainlink), address(btcPyth), address(0)], 3);
    }

    function test_cannot_open_policy_on_unknown_asset() public {
        vm.prank(buyer);
        vm.expectRevert(Tessera.UnknownAsset.selector);
        t.openPolicy(keccak256(bytes("DOGE")), 1e8, 1_000e6, 30 days);
    }

    function test_disabled_asset_blocks_new_policies() public {
        vm.prank(owner);
        t.disableAsset(BTC);

        vm.prank(buyer);
        vm.expectRevert(Tessera.AssetNotEnabled.selector);
        t.openPolicy(BTC, 50000e8, 1_000e6, 30 days);
    }

    // =================================================================
    // Consensus — ETH, 2-of-3
    // =================================================================

    function test_eth_settles_when_all_three_agree_on_crash() public {
        uint256 id = _ethPolicy();
        uint256 before = usdc.balanceOf(buyer);

        _setEth(1400e8, 1400e8, 1400e8);   // below 1500 strike

        vm.prank(keeper);
        t.settleFromChain(id);

        assertEq(usdc.balanceOf(buyer), before + 1_000e6);
    }

    /// @notice THE DEMO. One feed is compromised and fakes a crash.
    ///         Two honest feeds outvote it. Nothing moves.
    function test_DEMO_eth_manipulated_feed_cannot_force_payout() public {
        uint256 id = _ethPolicy();
        uint256 before = usdc.balanceOf(buyer);

        _setEth(100e8, 1800e8, 1800e8);    // one liar screaming "crash"

        // Median is 1800 -> above the 1500 strike -> no crash
        vm.prank(keeper);
        vm.expectRevert(Tessera.StrikeNotBreached.selector);
        t.settleFromChain(id);

        assertEq(usdc.balanceOf(buyer), before, "vault leaked to a fake crash");
    }

    /// @notice The mirror image. One feed lies that all is WELL during a real
    ///         crash. The honest majority pays out anyway.
    function test_DEMO_eth_honest_majority_still_pays_real_crash() public {
        uint256 id = _ethPolicy();
        uint256 before = usdc.balanceOf(buyer);

        _setEth(1400e8, 1400e8, 9000e8);   // one liar saying "everything's fine"

        vm.prank(keeper);
        t.settleFromChain(id);

        assertEq(usdc.balanceOf(buyer), before + 1_000e6);
    }

    function test_DEMO_eth_divergent_feeds_block_settlement() public {
        uint256 id = _ethPolicy();

        _setEth(100e8, 1400e8, 3000e8);    // nobody agrees with anybody

        vm.prank(keeper);
        vm.expectRevert(Tessera.NoConsensus.selector);
        t.settleFromChain(id);
    }

    function test_DEMO_eth_stale_feed_is_dropped_but_others_settle() public {
        uint256 id = _ethPolicy();

        ethChainlink.set(1400e8);
        ethPyth.set(1400e8);
        ethTwap.setStale(9000e8, 7200);    // 2h old, ignored entirely

        vm.prank(keeper);
        t.settleFromChain(id);

        (,,,,,,, bool settled) = t.policies(id);
        assertTrue(settled);
    }

    function test_DEMO_eth_all_stale_blocks_payout() public {
        uint256 id = _ethPolicy();

        ethChainlink.setStale(1400e8, 7200);
        ethPyth.setStale(1400e8, 7200);
        ethTwap.setStale(1400e8, 7200);

        vm.prank(keeper);
        vm.expectRevert(Tessera.NoConsensus.selector);
        t.settleFromChain(id);
    }

    /// @notice Being RIGHT is not enough. You need agreement.
    function test_DEMO_eth_lone_honest_feed_cannot_pay() public {
        uint256 id = _ethPolicy();

        ethChainlink.set(1400e8);              // correct, and alone
        ethPyth.setStale(1400e8, 7200);
        ethTwap.setStale(1400e8, 7200);

        vm.prank(keeper);
        vm.expectRevert(Tessera.NoConsensus.selector);
        t.settleFromChain(id);
    }

    // =================================================================
    // Consensus — BTC, 2-of-2. Weaker, and provably so.
    // =================================================================

    function test_sol_settles_when_both_feeds_agree() public {
        uint256 id = _btcPolicy();
        uint256 before = usdc.balanceOf(buyer);

        _setBtc(45000e8, 45000e8);             // below 50000 strike

        vm.prank(keeper);
        t.settleFromChain(id);

        assertEq(usdc.balanceOf(buyer), before + 1_000e6);
    }

    /// @notice This is the DIFFERENCE that per-asset quorum makes visible.
    ///
    ///   With only two feeds, one liar cannot be OUTVOTED — there is no third
    ///   opinion to break the tie. But the gate still holds, because it FAILS
    ///   CLOSED: disagreement means no settlement.
    ///
    ///   Weaker than ETH (which can identify and discard the liar), but still
    ///   strictly safer than trusting a single feed.
    function test_DEMO_sol_two_feed_gate_fails_closed_on_disagreement() public {
        uint256 id = _btcPolicy();
        uint256 before = usdc.balanceOf(buyer);

        _setBtc(1000e8, 60000e8);              // one liar, one honest

        // Median of [1000, 60000] = 30500. Neither is within 2% of it.
        // agreed = 0 < quorum of 2 -> refuse.
        vm.prank(keeper);
        vm.expectRevert(Tessera.NoConsensus.selector);
        t.settleFromChain(id);

        assertEq(usdc.balanceOf(buyer), before, "two-feed gate leaked");
    }

    function test_sol_consensus_view_reports_its_own_quorum() public {
        _setBtc(SOL_200, SOL_200);

        (uint256 price, uint256 agreed, uint8 quorum) = t.currentConsensus(BTC);

        assertEq(price, SOL_200);
        assertEq(agreed, 2);
        assertEq(quorum, 2, "BTC must advertise its 2-of-2 requirement");
    }

    function test_eth_consensus_view_reports_its_own_quorum() public {
        _setEth(ETH_1800, ETH_1800, ETH_1800);

        (uint256 price, uint256 agreed, uint8 quorum) = t.currentConsensus(ETH);

        assertEq(price, ETH_1800);
        assertEq(agreed, 3);
        assertEq(quorum, 2, "ETH must advertise its 2-of-3 requirement");
    }

    // =================================================================
    // Assets are independent
    // =================================================================

    /// @notice A compromised ETH feed must not affect BTC policies, and vice
    ///         versa. The registry keeps them fully isolated.
    function test_compromised_eth_feed_does_not_affect_sol_policy() public {
        uint256 btcId = _btcPolicy();
        uint256 before = usdc.balanceOf(buyer);

        _setEth(1e8, 1e8, 1e8);            // ETH feeds all screaming crash
        _setBtc(60000e8, 60000e8);             // BTC is fine, above its 50000 strike

        vm.prank(keeper);
        vm.expectRevert(Tessera.StrikeNotBreached.selector);
        t.settleFromChain(btcId);

        assertEq(usdc.balanceOf(buyer), before);
    }

    function test_two_assets_settle_independently() public {
        uint256 ethId = _ethPolicy();
        uint256 btcId = _btcPolicy();
        uint256 before = usdc.balanceOf(buyer);

        _setEth(1400e8, 1400e8, 1400e8);   // ETH crashed
        _setBtc(60000e8, 60000e8);             // BTC did not

        vm.prank(keeper);
        t.settleFromChain(ethId);          // pays

        vm.prank(keeper);
        vm.expectRevert(Tessera.StrikeNotBreached.selector);
        t.settleFromChain(btcId);          // does not

        assertEq(usdc.balanceOf(buyer), before + 1_000e6);
    }

    // =================================================================
    // Vault limits
    // =================================================================

    function test_rejects_payout_above_per_policy_max() public {
        vm.prank(buyer);
        vm.expectRevert(Tessera.LimitExceeded.selector);
        t.openPolicy(ETH, ETH_1500, 6_000e6, 30 days);
    }

    function test_daily_cap_blocks_the_fifth_payout() public {
        // dailyCap 20k, each policy 5k -> four fit, fifth is blocked
        uint256[5] memory ids;
        for (uint256 i; i < 5; ++i) {
            vm.prank(buyer);
            ids[i] = t.openPolicy(ETH, ETH_1500, 5_000e6, 30 days);
        }

        _setEth(1400e8, 1400e8, 1400e8);

        for (uint256 i; i < 4; ++i) {
            vm.prank(keeper);
            t.settleFromChain(ids[i]);
        }

        vm.prank(keeper);
        vm.expectRevert(Tessera.LimitExceeded.selector);
        t.settleFromChain(ids[4]);
    }

    function test_daily_cap_resets_after_24h() public {
        uint256[5] memory ids;
        for (uint256 i; i < 5; ++i) {
            vm.prank(buyer);
            ids[i] = t.openPolicy(ETH, ETH_1500, 5_000e6, 30 days);
        }

        _setEth(1400e8, 1400e8, 1400e8);

        for (uint256 i; i < 4; ++i) {
            vm.prank(keeper);
            t.settleFromChain(ids[i]);
        }

        vm.warp(block.timestamp + 1 days + 1);
        _setEth(1400e8, 1400e8, 1400e8);   // refresh timestamps

        vm.prank(keeper);
        t.settleFromChain(ids[4]);         // now allowed
    }

    function test_lp_cannot_withdraw_below_reserve_floor() public {
        _ethPolicy();

        vm.prank(lp);
        vm.expectRevert(Tessera.InsufficientReserve.selector);
        t.withdraw(100_000e6);
    }

    function test_double_settle_reverts() public {
        uint256 id = _ethPolicy();
        _setEth(1400e8, 1400e8, 1400e8);

        vm.prank(keeper);
        t.settleFromChain(id);

        vm.prank(keeper);
        vm.expectRevert(Tessera.AlreadySettled.selector);
        t.settleFromChain(id);
    }

    function test_expired_policy_reverts() public {
        uint256 id = _ethPolicy();
        vm.warp(block.timestamp + 31 days);

        _setEth(1400e8, 1400e8, 1400e8);

        vm.prank(keeper);
        vm.expectRevert(Tessera.Expired.selector);
        t.settleFromChain(id);
    }

    // =================================================================
    // Access control
    // =================================================================

    function test_only_keeper_can_settle() public {
        uint256 id = _ethPolicy();
        _setEth(1400e8, 1400e8, 1400e8);

        vm.prank(buyer);
        vm.expectRevert(Tessera.NotKeeper.selector);
        t.settleFromChain(id);
    }

    function test_only_owner_can_register_assets() public {
        vm.prank(buyer);
        vm.expectRevert(Tessera.NotOwner.selector);
        t.registerAsset("HACK", [address(ethChainlink), address(ethPyth), address(0)], 2);
    }

    // =================================================================
    // Dry run — what KeeperHub reads before writing
    // =================================================================

    function test_canSettleFromChain_reports_ok_for_real_crash() public {
        uint256 id = _ethPolicy();
        _setEth(1400e8, 1400e8, 1400e8);

        (bool ok, string memory reason,, uint256 agreed) = t.canSettleFromChain(id);

        assertTrue(ok);
        assertEq(reason, "ok");
        assertEq(agreed, 3);
    }

    /// @notice REGRESSION. An external self-call (this.canSettle) passed every
    ///         Foundry test and then returned "no policy" against a real Base
    ///         RPC. _check is now called internally.
    function test_REGRESSION_canSettleFromChain_sees_existing_policy() public {
        uint256 id = _ethPolicy();
        _setEth(1400e8, 1400e8, 1400e8);

        (bool ok, string memory reason,,) = t.canSettleFromChain(id);

        assertTrue(ok);
        assertTrue(
            keccak256(bytes(reason)) != keccak256(bytes("no policy")),
            "regressed: reports 'no policy' for a real policy"
        );
    }

    function test_canSettleFromChain_predicts_manipulation_rejection() public {
        uint256 id = _ethPolicy();
        _setEth(100e8, 1800e8, 1800e8);

        (bool ok, string memory reason,, uint256 agreed) = t.canSettleFromChain(id);

        assertFalse(ok);
        assertEq(reason, "strike not breached");
        assertEq(agreed, 2, "the liar should have been discarded");
    }

    function test_canSettleFromChain_predicts_no_consensus() public {
        uint256 id = _ethPolicy();
        _setEth(100e8, 1400e8, 3000e8);

        (bool ok, string memory reason,,) = t.canSettleFromChain(id);

        assertFalse(ok);
        assertEq(reason, "no consensus");
    }
}
