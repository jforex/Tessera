// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "../src/Tessera.sol";
import "../src/Oracles.sol";

contract MockUSDC2 {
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

/// @notice Tests the on-chain oracle path — settleFromChain().
///         This is what KeeperHub actually calls in production.
contract OnChainOracleTest is Test {
    Tessera t;
    MockUSDC2 usdc;
    MockOracle o1;
    MockOracle o2;
    MockOracle o3;

    address owner  = address(0xA1);
    address keeper = address(0xA2);
    address lp     = address(0xB1);
    address buyer  = address(0xB2);

    uint256 constant STRIKE = 3000e8;

    function setUp() public {
        vm.warp(1_000_000);

        usdc = new MockUSDC2();

        // Three settable oracles standing in for Chainlink / Chronicle / Pyth
        o1 = new MockOracle("Chainlink");
        o2 = new MockOracle("Chronicle");
        o3 = new MockOracle("Pyth");

        address[3] memory oracles = [address(o1), address(o2), address(o3)];

        vm.prank(owner);
        t = new Tessera(address(usdc), keeper, oracles);

        usdc.mint(lp, 100_000e6);
        vm.startPrank(lp);
        usdc.approve(address(t), type(uint256).max);
        t.deposit(100_000e6);
        vm.stopPrank();

        usdc.mint(buyer, 10_000e6);
        vm.prank(buyer);
        usdc.approve(address(t), type(uint256).max);
    }

    function _policy() internal returns (uint256) {
        vm.prank(buyer);
        return t.openPolicy(STRIKE, 5_000e6, 30 days);
    }

    function _setAll(uint256 p) internal {
        o1.set(p);
        o2.set(p);
        o3.set(p);
    }

    // -----------------------------------------------------------------
    // Reading
    // -----------------------------------------------------------------

    function test_readOracles_returns_all_three() public {
        _setAll(2500e8);

        Tessera.Attestation[3] memory r = t.readOracles();

        assertEq(r[0].price, 2500e8);
        assertEq(r[1].price, 2500e8);
        assertEq(r[2].price, 2500e8);
    }

    function test_currentConsensus_reports_median_and_agreement() public {
        _setAll(2500e8);

        (uint256 price, uint256 agreed) = t.currentConsensus();

        assertEq(price, 2500e8);
        assertEq(agreed, 3);
    }

    // -----------------------------------------------------------------
    // Happy path via on-chain read
    // -----------------------------------------------------------------

    function test_settleFromChain_pays_when_all_agree_on_crash() public {
        uint256 id = _policy();
        uint256 before = usdc.balanceOf(buyer);

        _setAll(2500e8);   // crash: below 3000 strike

        vm.prank(keeper);
        t.settleFromChain(id);

        assertEq(usdc.balanceOf(buyer), before + 5_000e6);
    }

    function test_settleFromChain_reverts_when_no_crash() public {
        uint256 id = _policy();

        _setAll(3500e8);   // above strike

        vm.prank(keeper);
        vm.expectRevert(Tessera.StrikeNotBreached.selector);
        t.settleFromChain(id);
    }

    // -----------------------------------------------------------------
    // THE DEMO: single oracle manipulated
    // -----------------------------------------------------------------

    /// @notice Attacker compromises ONE feed and reports a fake crash.
    ///         The honest two hold the line. No payout.
    function test_DEMO_manipulated_oracle_cannot_force_payout() public {
        uint256 id = _policy();
        uint256 before = usdc.balanceOf(buyer);

        // Honest feeds: ETH is fine at 3500
        o2.set(3500e8);
        o3.set(3500e8);

        // Compromised feed screams crash
        o1.set(500e8);

        // Median = 3500 -> strike NOT breached -> no payout
        vm.prank(keeper);
        vm.expectRevert(Tessera.StrikeNotBreached.selector);
        t.settleFromChain(id);

        assertEq(usdc.balanceOf(buyer), before, "vault leaked funds to a fake crash");
    }

    /// @notice Attacker compromises one feed, and the market is genuinely near
    ///         the strike. Consensus still refuses because the feeds diverge.
    function test_DEMO_divergent_feeds_block_settlement() public {
        uint256 id = _policy();

        o1.set(1000e8);   // compromised
        o2.set(2900e8);   // honest, just below strike
        o3.set(4000e8);   // wild outlier

        // Median 2900 (below strike), but only 1 feed within 2% of it
        // -> quorum of 2 not met -> NoConsensus
        vm.prank(keeper);
        vm.expectRevert(Tessera.NoConsensus.selector);
        t.settleFromChain(id);
    }

    /// @notice Two honest feeds agree on a real crash. One is compromised
    ///         and says everything is fine. The crash still pays out.
    function test_DEMO_honest_majority_still_pays_real_crash() public {
        uint256 id = _policy();
        uint256 before = usdc.balanceOf(buyer);

        o1.set(2500e8);   // honest: crash
        o2.set(2500e8);   // honest: crash
        o3.set(9000e8);   // compromised: "all is well"

        // Median = 2500, two agree -> quorum met -> pays
        vm.prank(keeper);
        t.settleFromChain(id);

        assertEq(usdc.balanceOf(buyer), before + 5_000e6);
    }

    // -----------------------------------------------------------------
    // Staleness
    // -----------------------------------------------------------------

    function test_DEMO_stale_feed_is_ignored() public {
        uint256 id = _policy();

        o1.set(2500e8);                  // fresh, crash
        o2.set(2500e8);                  // fresh, crash
        o3.setStale(9000e8, 7200);       // 2h old, ignored entirely

        // Two fresh agreeing feeds -> pays
        vm.prank(keeper);
        t.settleFromChain(id);

        (,,,,bool settled) = _policyView(id);
        assertTrue(settled);
    }

    function test_DEMO_all_stale_blocks_payout() public {
        uint256 id = _policy();

        o1.setStale(2500e8, 7200);
        o2.setStale(2500e8, 7200);
        o3.setStale(2500e8, 7200);

        vm.prank(keeper);
        vm.expectRevert(Tessera.NoConsensus.selector);
        t.settleFromChain(id);
    }

    /// @notice A single live feed cannot move money, even if it is honest.
    function test_DEMO_lone_survivor_cannot_pay() public {
        uint256 id = _policy();

        o1.set(2500e8);                  // only fresh feed
        o2.setStale(2500e8, 7200);
        o3.setStale(2500e8, 7200);

        vm.prank(keeper);
        vm.expectRevert(Tessera.NoConsensus.selector);
        t.settleFromChain(id);
    }

    // -----------------------------------------------------------------
    // Dry run
    // -----------------------------------------------------------------

    function test_canSettleFromChain_matches_settlement_outcome() public {
        uint256 id = _policy();
        _setAll(2500e8);

        (bool ok, string memory reason,, uint256 agreed) = t.canSettleFromChain(id);
        assertTrue(ok);
        assertEq(reason, "ok");
        assertEq(agreed, 3);

        vm.prank(keeper);
        t.settleFromChain(id);   // must not revert
    }

    function test_canSettleFromChain_predicts_rejection() public {
        uint256 id = _policy();

        o1.set(500e8);
        o2.set(3500e8);
        o3.set(3500e8);

        (bool ok, string memory reason,,) = t.canSettleFromChain(id);
        assertFalse(ok);
        assertEq(reason, "strike not breached");
    }

    // -----------------------------------------------------------------
    // Regression: canSettleFromChain must see policies
    // -----------------------------------------------------------------

    /// @notice REGRESSION. canSettleFromChain used to do an external self-call
    ///         (this.canSettle), which returned "no policy" for a policy that
    ///         demonstrably existed. Caught on Base mainnet, not in tests.
    ///         It now calls the internal _check directly.
    function test_REGRESSION_canSettleFromChain_sees_existing_policy() public {
        uint256 id = _policy();
        _setAll(2500e8);

        (bool ok, string memory reason,,) = t.canSettleFromChain(id);

        assertTrue(ok, "canSettleFromChain cannot see the policy");
        assertTrue(
            keccak256(bytes(reason)) != keccak256(bytes("no policy")),
            "regressed: reports 'no policy' for a real policy"
        );
    }

    /// @notice Both dry-run paths must agree, given the same readings.
    function test_REGRESSION_both_dryrun_paths_agree() public {
        uint256 id = _policy();
        _setAll(2500e8);

        (bool okChain, string memory reasonChain,,) = t.canSettleFromChain(id);

        Tessera.Attestation[3] memory r = t.readOracles();
        (bool okManual, string memory reasonManual,,) = t.canSettle(id, r);

        assertEq(okChain, okManual, "paths disagree on ok");
        assertEq(reasonChain, reasonManual, "paths disagree on reason");
    }

    // -----------------------------------------------------------------
    // helper
    // -----------------------------------------------------------------

    function _policyView(uint256 id)
        internal
        view
        returns (address, uint256, uint256, uint256, bool)
    {
        (address holder, uint256 strike, uint256 payout, uint256 premium,,, bool settled) = t.policies(id);
        return (holder, strike, payout, premium, settled);
    }
}
