// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "../src/Tessera.sol";

contract MockUSDC {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address to, uint256 amt) external {
        balanceOf[to] += amt;
    }

    function approve(address spender, uint256 amt) external returns (bool) {
        allowance[msg.sender][spender] = amt;
        return true;
    }

    function transfer(address to, uint256 amt) external returns (bool) {
        require(balanceOf[msg.sender] >= amt, "bal");
        balanceOf[msg.sender] -= amt;
        balanceOf[to] += amt;
        return true;
    }

    function transferFrom(address from, address to, uint256 amt) external returns (bool) {
        require(balanceOf[from] >= amt, "bal");
        require(allowance[from][msg.sender] >= amt, "allow");
        allowance[from][msg.sender] -= amt;
        balanceOf[from] -= amt;
        balanceOf[to] += amt;
        return true;
    }
}

contract TesseraTest is Test {
    Tessera t;
    MockUSDC usdc;

    address owner  = address(0xA1);
    address keeper = address(0xA2);
    address lp     = address(0xB1);
    address buyer  = address(0xB2);

    uint256 constant ETH_3000 = 3000e8;
    uint256 constant ETH_2500 = 2500e8;

    function setUp() public {
        usdc = new MockUSDC();

        address[3] memory oracles = [address(0xC1), address(0xC2), address(0xC3)];

        vm.prank(owner);
        t = new Tessera(address(usdc), keeper, oracles);

        // Fund the vault: LP deposits 100k USDC
        usdc.mint(lp, 100_000e6);
        vm.startPrank(lp);
        usdc.approve(address(t), type(uint256).max);
        t.deposit(100_000e6);
        vm.stopPrank();

        // Buyer has USDC for premiums
        usdc.mint(buyer, 10_000e6);
        vm.prank(buyer);
        usdc.approve(address(t), type(uint256).max);

        vm.warp(1_000_000);
    }

    // -----------------------------------------------------------------
    // helpers
    // -----------------------------------------------------------------

    function _readings(uint256 p1, uint256 p2, uint256 p3)
        internal
        view
        returns (Tessera.Attestation[3] memory r)
    {
        uint64 now_ = uint64(block.timestamp);
        r[0] = Tessera.Attestation(p1, now_);
        r[1] = Tessera.Attestation(p2, now_);
        r[2] = Tessera.Attestation(p3, now_);
    }

    function _openPolicy() internal returns (uint256 id) {
        vm.prank(buyer);
        id = t.openPolicy(ETH_3000, 5_000e6, 30 days);
    }

    // -----------------------------------------------------------------
    // Happy path
    // -----------------------------------------------------------------

    function test_settles_when_all_three_agree_and_strike_breached() public {
        uint256 id = _openPolicy();
        uint256 before = usdc.balanceOf(buyer);

        // All 3 oracles say ETH = 2500, strike is 3000 -> breached
        Tessera.Attestation[3] memory r = _readings(ETH_2500, ETH_2500, ETH_2500);

        vm.prank(keeper);
        t.settlePolicy(id, r);

        assertEq(usdc.balanceOf(buyer), before + 5_000e6, "payout not received");
    }

    function test_settles_when_two_of_three_agree() public {
        uint256 id = _openPolicy();
        uint256 before = usdc.balanceOf(buyer);

        // Two agree at 2500, one is way off at 2000 (outlier, dropped from count)
        Tessera.Attestation[3] memory r = _readings(ETH_2500, ETH_2500, 2000e8);

        vm.prank(keeper);
        t.settlePolicy(id, r);

        assertEq(usdc.balanceOf(buyer), before + 5_000e6);
    }

    // -----------------------------------------------------------------
    // THE CORE: consensus gate rejections
    // -----------------------------------------------------------------

    function test_rejects_when_oracles_disagree() public {
        uint256 id = _openPolicy();

        // Three wildly different prices -> median 2500, but 3000 and 2000
        // are both >2% away -> only 1 agrees -> below quorum of 2
        Tessera.Attestation[3] memory r = _readings(2000e8, ETH_2500, 3000e8);

        vm.prank(keeper);
        vm.expectRevert(Tessera.NoConsensus.selector);
        t.settlePolicy(id, r);
    }

    function test_rejects_when_two_oracles_stale() public {
        uint256 id = _openPolicy();

        uint64 now_ = uint64(block.timestamp);
        Tessera.Attestation[3] memory r;
        r[0] = Tessera.Attestation(ETH_2500, now_);              // fresh
        r[1] = Tessera.Attestation(ETH_2500, now_ - 7200);       // 2h stale
        r[2] = Tessera.Attestation(ETH_2500, now_ - 7200);       // 2h stale

        // Only 1 fresh -> below quorum
        vm.prank(keeper);
        vm.expectRevert(Tessera.NoConsensus.selector);
        t.settlePolicy(id, r);
    }

    /// @notice The manipulation case. One oracle is compromised and reports a crash.
    ///         The other two are honest. No payout.
    function test_rejects_single_manipulated_oracle() public {
        uint256 id = _openPolicy();

        // Attacker pushes one feed to 1000. Honest feeds say 3500 (no crash).
        Tessera.Attestation[3] memory r = _readings(1000e8, 3500e8, 3500e8);

        // Median = 3500, which is ABOVE strike -> strike not breached
        vm.prank(keeper);
        vm.expectRevert(Tessera.StrikeNotBreached.selector);
        t.settlePolicy(id, r);
    }

    function test_rejects_when_only_one_oracle_reports() public {
        uint256 id = _openPolicy();

        Tessera.Attestation[3] memory r;
        r[0] = Tessera.Attestation(ETH_2500, uint64(block.timestamp));
        r[1] = Tessera.Attestation(0, 0);   // no data
        r[2] = Tessera.Attestation(0, 0);   // no data

        vm.prank(keeper);
        vm.expectRevert(Tessera.NoConsensus.selector);
        t.settlePolicy(id, r);
    }

    function test_rejects_when_strike_not_breached() public {
        uint256 id = _openPolicy();

        // ETH at 3500, strike 3000 -> no crash, no payout
        Tessera.Attestation[3] memory r = _readings(3500e8, 3500e8, 3500e8);

        vm.prank(keeper);
        vm.expectRevert(Tessera.StrikeNotBreached.selector);
        t.settlePolicy(id, r);
    }

    // -----------------------------------------------------------------
    // Vault limits
    // -----------------------------------------------------------------

    function test_rejects_payout_above_per_policy_max() public {
        // maxPayoutPerPolicy = 5000 USDC
        vm.prank(buyer);
        vm.expectRevert(Tessera.LimitExceeded.selector);
        t.openPolicy(ETH_3000, 6_000e6, 30 days);
    }

    function test_daily_cap_blocks_fourth_large_payout() public {
        // dailyCap = 20k, each policy = 5k -> 4 should fit, 5th blocked
        uint256[5] memory ids;
        for (uint256 i; i < 5; ++i) {
            vm.prank(buyer);
            ids[i] = t.openPolicy(ETH_3000, 5_000e6, 30 days);
        }

        Tessera.Attestation[3] memory r = _readings(ETH_2500, ETH_2500, ETH_2500);

        for (uint256 i; i < 4; ++i) {
            vm.prank(keeper);
            t.settlePolicy(ids[i], r);
        }

        // 20k paid. 5th must be blocked by daily cap.
        vm.prank(keeper);
        vm.expectRevert(Tessera.LimitExceeded.selector);
        t.settlePolicy(ids[4], r);
    }

    function test_daily_cap_resets_after_24h() public {
        uint256[5] memory ids;
        for (uint256 i; i < 5; ++i) {
            vm.prank(buyer);
            ids[i] = t.openPolicy(ETH_3000, 5_000e6, 30 days);
        }

        Tessera.Attestation[3] memory r = _readings(ETH_2500, ETH_2500, ETH_2500);

        for (uint256 i; i < 4; ++i) {
            vm.prank(keeper);
            t.settlePolicy(ids[i], r);
        }

        // Roll past the day boundary
        vm.warp(block.timestamp + 1 days + 1);
        Tessera.Attestation[3] memory r2 = _readings(ETH_2500, ETH_2500, ETH_2500);

        vm.prank(keeper);
        t.settlePolicy(ids[4], r2);   // should now succeed
    }

    function test_double_settle_reverts() public {
        uint256 id = _openPolicy();
        Tessera.Attestation[3] memory r = _readings(ETH_2500, ETH_2500, ETH_2500);

        vm.prank(keeper);
        t.settlePolicy(id, r);

        vm.prank(keeper);
        vm.expectRevert(Tessera.AlreadySettled.selector);
        t.settlePolicy(id, r);
    }

    function test_expired_policy_reverts() public {
        uint256 id = _openPolicy();
        vm.warp(block.timestamp + 31 days);

        Tessera.Attestation[3] memory r = _readings(ETH_2500, ETH_2500, ETH_2500);

        vm.prank(keeper);
        vm.expectRevert(Tessera.Expired.selector);
        t.settlePolicy(id, r);
    }

    // -----------------------------------------------------------------
    // Access control
    // -----------------------------------------------------------------

    function test_only_keeper_can_settle() public {
        uint256 id = _openPolicy();
        Tessera.Attestation[3] memory r = _readings(ETH_2500, ETH_2500, ETH_2500);

        vm.prank(buyer);
        vm.expectRevert(Tessera.NotKeeper.selector);
        t.settlePolicy(id, r);
    }

    // -----------------------------------------------------------------
    // canSettle dry-run — what KeeperHub reads before writing
    // -----------------------------------------------------------------

    function test_canSettle_reports_ok() public {
        uint256 id = _openPolicy();
        Tessera.Attestation[3] memory r = _readings(ETH_2500, ETH_2500, ETH_2500);

        (bool ok, string memory reason, uint256 price, uint256 agreed) = t.canSettle(id, r);

        assertTrue(ok);
        assertEq(reason, "ok");
        assertEq(price, ETH_2500);
        assertEq(agreed, 3);
    }

    function test_canSettle_reports_no_consensus() public {
        uint256 id = _openPolicy();
        Tessera.Attestation[3] memory r = _readings(2000e8, ETH_2500, 3000e8);

        (bool ok, string memory reason,, uint256 agreed) = t.canSettle(id, r);

        assertFalse(ok);
        assertEq(reason, "no consensus");
        assertEq(agreed, 1);
    }

    function test_canSettle_reports_strike_not_breached() public {
        uint256 id = _openPolicy();
        Tessera.Attestation[3] memory r = _readings(3500e8, 3500e8, 3500e8);

        (bool ok, string memory reason,,) = t.canSettle(id, r);

        assertFalse(ok);
        assertEq(reason, "strike not breached");
    }

    // -----------------------------------------------------------------
    // Underwriting
    // -----------------------------------------------------------------

    function test_lp_cannot_withdraw_below_reserve_floor() public {
        _openPolicy();   // creates 5k of liabilities

        // Vault holds 100k + premium. Floor is 20% of 5k = 1k.
        // Withdrawing everything would breach it.
        vm.prank(lp);
        vm.expectRevert(Tessera.InsufficientReserve.selector);
        t.withdraw(100_000e6);
    }

    function test_lp_can_withdraw_within_floor() public {
        _openPolicy();

        vm.prank(lp);
        t.withdraw(50_000e6);

        assertEq(usdc.balanceOf(lp), 50_000e6);
    }

    function test_premium_flows_to_vault() public {
        uint256 vaultBefore = usdc.balanceOf(address(t));
        _openPolicy();
        assertGt(usdc.balanceOf(address(t)), vaultBefore, "premium not collected");
    }
}
