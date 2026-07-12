// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IOracleAdapter} from "./Oracles.sol";

interface IERC20 {
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function balanceOf(address account) external view returns (uint256);
}

/// @title Tessera
/// @notice Parametric crash cover. Three oracles must agree before value moves.
/// @dev Settlement is executed by KeeperHub. This contract enforces consensus + limits.
contract Tessera {
    // ---------------------------------------------------------------------
    // Types
    // ---------------------------------------------------------------------

    struct Policy {
        address holder;
        uint256 strike;        // 8 decimals, matches Chainlink ETH/USD
        uint256 payout;        // USDC, 6 decimals
        uint256 premium;       // USDC, 6 decimals
        uint64  expiry;
        uint64  lastTrigger;   // cooldown anchor
        bool    settled;
    }

    struct Attestation {
        uint256 price;         // 8 decimals
        uint64  updatedAt;
    }

    // ---------------------------------------------------------------------
    // Config
    // ---------------------------------------------------------------------

    IERC20 public immutable usdc;
    address public owner;
    address public keeper;             // KeeperHub-controlled EOA

    uint256 public constant PRICE_DECIMALS = 1e8;
    uint256 public constant BPS = 10_000;

    /// @notice Max deviation between oracles before consensus is refused (bps)
    uint256 public maxDeviationBps = 200;      // 2%

    /// @notice Oracle reading older than this is treated as stale
    uint64  public maxStaleness = 3600;        // 1 hour

    /// @notice Minimum oracles that must be fresh AND in agreement
    uint256 public quorum = 2;                 // 2-of-3

    // Vault limits
    uint256 public maxPayoutPerPolicy = 5_000e6;   // 5,000 USDC
    uint256 public dailyCap            = 20_000e6; // 20,000 USDC / 24h
    uint256 public reserveFloorBps     = 2_000;    // vault keeps >= 20% of TVL
    uint64  public cooldown            = 86_400;   // 24h per policy

    // Daily cap accounting
    uint256 public paidToday;
    uint64  public dayAnchor;

    // ---------------------------------------------------------------------
    // State
    // ---------------------------------------------------------------------

    address[3] public oracles;                 // Chainlink, Chronicle, Pyth adapters
    mapping(uint256 => Policy) public policies;
    uint256 public nextPolicyId;

    uint256 public totalDeposits;              // underwriter capital
    uint256 public totalLiabilities;           // sum of open policy payouts
    mapping(address => uint256) public shares; // underwriter -> USDC deposited

    // ---------------------------------------------------------------------
    // Events
    // ---------------------------------------------------------------------

    event Deposited(address indexed underwriter, uint256 amount);
    event Withdrawn(address indexed underwriter, uint256 amount);
    event PolicyOpened(uint256 indexed id, address indexed holder, uint256 strike, uint256 payout, uint256 premium);
    event Settled(uint256 indexed id, address indexed holder, uint256 payout, uint256 consensusPrice, uint256 oraclesAgreed);
    event ConsensusRejected(uint256 indexed id, string reason, uint256 freshCount);
    event LimitBlocked(uint256 indexed id, string limit);

    // ---------------------------------------------------------------------
    // Errors
    // ---------------------------------------------------------------------

    error NotOwner();
    error NotKeeper();
    error BadPolicy();
    error AlreadySettled();
    error Expired();
    error NoConsensus();
    error LimitExceeded();
    error InsufficientReserve();
    error CooldownActive();
    error StrikeNotBreached();

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    modifier onlyKeeper() {
        if (msg.sender != keeper) revert NotKeeper();
        _;
    }

    constructor(address _usdc, address _keeper, address[3] memory _oracles) {
        usdc = IERC20(_usdc);
        owner = msg.sender;
        keeper = _keeper;
        oracles = _oracles;
        dayAnchor = uint64(block.timestamp);
    }

    // ---------------------------------------------------------------------
    // Underwriting side
    // ---------------------------------------------------------------------

    /// @notice Deposit USDC to underwrite policies and earn premiums.
    function deposit(uint256 amount) external {
        if (amount == 0) revert BadPolicy();
        usdc.transferFrom(msg.sender, address(this), amount);
        shares[msg.sender] += amount;
        totalDeposits += amount;
        emit Deposited(msg.sender, amount);
    }

    /// @notice Withdraw underwriter capital, subject to the reserve floor.
    function withdraw(uint256 amount) external {
        if (amount > shares[msg.sender]) revert BadPolicy();

        uint256 balance = usdc.balanceOf(address(this));
        uint256 floor = (totalLiabilities * reserveFloorBps) / BPS;
        if (balance < amount || balance - amount < floor) revert InsufficientReserve();

        shares[msg.sender] -= amount;
        totalDeposits -= amount;
        usdc.transfer(msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
    }

    // ---------------------------------------------------------------------
    // Cover side
    // ---------------------------------------------------------------------

    /// @notice Buy crash cover. Pays out if ETH closes below `strike`.
    function openPolicy(uint256 strike, uint256 payout, uint64 duration) external returns (uint256 id) {
        if (strike == 0 || payout == 0 || duration == 0) revert BadPolicy();
        if (payout > maxPayoutPerPolicy) revert LimitExceeded();

        // Reserve check: can the vault actually cover this?
        uint256 balance = usdc.balanceOf(address(this));
        uint256 newLiabilities = totalLiabilities + payout;
        if (balance < (newLiabilities * reserveFloorBps) / BPS + newLiabilities) {
            revert InsufficientReserve();
        }

        uint256 premium = _quotePremium(payout, duration);
        usdc.transferFrom(msg.sender, address(this), premium);

        id = nextPolicyId++;
        policies[id] = Policy({
            holder: msg.sender,
            strike: strike,
            payout: payout,
            premium: premium,
            expiry: uint64(block.timestamp) + duration,
            lastTrigger: 0,
            settled: false
        });

        totalLiabilities = newLiabilities;
        totalDeposits += premium;

        emit PolicyOpened(id, msg.sender, strike, payout, premium);
    }

    /// @dev Flat 2% of notional per 30 days. Deliberately simple.
    function _quotePremium(uint256 payout, uint64 duration) internal pure returns (uint256) {
        return (payout * 200 * duration) / (BPS * 30 days);
    }

    // ---------------------------------------------------------------------
    // Settlement — the core
    // ---------------------------------------------------------------------

    /// @notice Settle a policy against three oracle attestations.
    /// @dev Called by KeeperHub. Reverts unless quorum agree AND all limits pass.
    function settlePolicy(uint256 id, Attestation[3] calldata readings) external onlyKeeper {
        _settle(id, readings);
    }

    function _settle(uint256 id, Attestation[3] memory readings) internal {
        Policy storage p = policies[id];

        if (p.holder == address(0)) revert BadPolicy();
        if (p.settled) revert AlreadySettled();
        if (block.timestamp > p.expiry) revert Expired();
        if (p.lastTrigger != 0 && block.timestamp < p.lastTrigger + cooldown) revert CooldownActive();

        // --- Consensus gate ---
        uint256 consensusPrice;
        uint256 agreed;
        (consensusPrice, agreed) = _consensus(readings);

        if (agreed < quorum) {
            emit ConsensusRejected(id, "quorum not met", agreed);
            revert NoConsensus();
        }

        // --- Trigger condition ---
        if (consensusPrice >= p.strike) revert StrikeNotBreached();

        // --- Limit gates ---
        _rollDay();
        if (paidToday + p.payout > dailyCap) {
            emit LimitBlocked(id, "dailyCap");
            revert LimitExceeded();
        }

        uint256 balance = usdc.balanceOf(address(this));
        uint256 floor = ((totalLiabilities - p.payout) * reserveFloorBps) / BPS;
        if (balance < p.payout || balance - p.payout < floor) {
            emit LimitBlocked(id, "reserveFloor");
            revert InsufficientReserve();
        }

        // --- Effects ---
        p.settled = true;
        p.lastTrigger = uint64(block.timestamp);
        paidToday += p.payout;
        totalLiabilities -= p.payout;
        totalDeposits -= p.payout;

        // --- Interaction ---
        usdc.transfer(p.holder, p.payout);

        emit Settled(id, p.holder, p.payout, consensusPrice, agreed);
    }

    /// @notice Median of fresh, mutually-agreeing oracles.
    /// @return price The consensus price (median of the agreeing set)
    /// @return agreed How many oracles were fresh and within deviation
    function _consensus(Attestation[3] memory r) internal view returns (uint256 price, uint256 agreed) {
        uint256[3] memory fresh;
        uint256 n;

        // 1. Drop stale readings
        for (uint256 i; i < 3; ++i) {
            if (r[i].price == 0) continue;
            if (block.timestamp - r[i].updatedAt > maxStaleness) continue;
            fresh[n++] = r[i].price;
        }

        if (n < quorum) return (0, n);

        // 2. Median of the fresh set
        uint256 med = _median(fresh, n);

        // 3. Count how many sit within maxDeviation of the median
        uint256 count;
        for (uint256 i; i < n; ++i) {
            uint256 diff = fresh[i] > med ? fresh[i] - med : med - fresh[i];
            if ((diff * BPS) / med <= maxDeviationBps) count++;
        }

        return (med, count);
    }

    function _median(uint256[3] memory a, uint256 n) internal pure returns (uint256) {
        // insertion sort, n <= 3
        for (uint256 i = 1; i < n; ++i) {
            uint256 key = a[i];
            uint256 j = i;
            while (j > 0 && a[j - 1] > key) {
                a[j] = a[j - 1];
                --j;
            }
            a[j] = key;
        }
        if (n == 1) return a[0];
        if (n == 2) return (a[0] + a[1]) / 2;
        return a[1];
    }

    function _rollDay() internal {
        if (block.timestamp >= dayAnchor + 1 days) {
            dayAnchor = uint64(block.timestamp);
            paidToday = 0;
        }
    }

    // ---------------------------------------------------------------------
    // Views — for the UI and for KeeperHub conditions
    // ---------------------------------------------------------------------

    /// @notice Dry-run a settlement. KeeperHub reads this before writing.
    function canSettle(uint256 id, Attestation[3] memory readings)
        public
        view
        returns (bool ok, string memory reason, uint256 consensusPrice, uint256 agreed)
    {
        return _check(id, readings);
    }

    function _check(uint256 id, Attestation[3] memory readings)
        internal
        view
        returns (bool ok, string memory reason, uint256 consensusPrice, uint256 agreed)
    {
        Policy memory p = policies[id];

        if (p.holder == address(0)) return (false, "no policy", 0, 0);
        if (p.settled) return (false, "settled", 0, 0);
        if (block.timestamp > p.expiry) return (false, "expired", 0, 0);
        if (p.lastTrigger != 0 && block.timestamp < p.lastTrigger + cooldown) {
            return (false, "cooldown", 0, 0);
        }

        (consensusPrice, agreed) = _consensus(readings);
        if (agreed < quorum) return (false, "no consensus", consensusPrice, agreed);
        if (consensusPrice >= p.strike) return (false, "strike not breached", consensusPrice, agreed);

        uint256 today = block.timestamp >= dayAnchor + 1 days ? 0 : paidToday;
        if (today + p.payout > dailyCap) return (false, "daily cap", consensusPrice, agreed);

        uint256 balance = usdc.balanceOf(address(this));
        uint256 floor = ((totalLiabilities - p.payout) * reserveFloorBps) / BPS;
        if (balance < p.payout || balance - p.payout < floor) {
            return (false, "reserve floor", consensusPrice, agreed);
        }

        return (true, "ok", consensusPrice, agreed);
    }

    function quotePremium(uint256 payout, uint64 duration) external pure returns (uint256) {
        return _quotePremium(payout, duration);
    }

    // ---------------------------------------------------------------------
    // On-chain oracle path — trustless variant
    // ---------------------------------------------------------------------

    /// @notice Read all three oracles directly from chain.
    /// @dev Anyone can call this to verify what the feeds actually said.
    function readOracles() public view returns (Attestation[3] memory readings) {
        for (uint256 i; i < 3; ++i) {
            if (oracles[i] == address(0)) {
                readings[i] = Attestation(0, 0);
                continue;
            }
            try IOracleAdapter(oracles[i]).read() returns (uint256 p, uint64 ts) {
                readings[i] = Attestation(p, ts);
            } catch {
                readings[i] = Attestation(0, 0);
            }
        }
    }

    /// @notice Settle using oracles read on-chain. No trust in the caller's data.
    /// @dev This is the production path. KeeperHub calls this.
    function settleFromChain(uint256 id) external onlyKeeper {
        _settle(id, readOracles());
    }

    /// @notice Dry-run against live on-chain oracle values.
    /// @dev Calls the internal check directly. An external self-call
    ///      (this.canSettle) is wrong here — it burns gas and breaks under
    ///      eth_call in some clients.
    function canSettleFromChain(uint256 id)
        public
        view
        returns (bool ok, string memory reason, uint256 consensusPrice, uint256 agreed)
    {
        return _check(id, readOracles());
    }

    /// @notice Current consensus across the three live feeds.
    function currentConsensus() external view returns (uint256 price, uint256 agreed) {
        return _consensus(readOracles());
    }

    function vaultStats()
        public
        view
        returns (uint256 balance, uint256 deposits, uint256 liabilities, uint256 utilizationBps, uint256 remainingToday)
    {
        balance = usdc.balanceOf(address(this));
        deposits = totalDeposits;
        liabilities = totalLiabilities;
        utilizationBps = deposits == 0 ? 0 : (liabilities * BPS) / deposits;
        uint256 today = block.timestamp >= dayAnchor + 1 days ? 0 : paidToday;
        remainingToday = dailyCap > today ? dailyCap - today : 0;
    }

    // ---------------------------------------------------------------------
    // Admin
    // ---------------------------------------------------------------------

    function setKeeper(address k) external onlyOwner { keeper = k; }
    function setOracles(address[3] calldata o) external onlyOwner { oracles = o; }

    function setLimits(
        uint256 _maxPayoutPerPolicy,
        uint256 _dailyCap,
        uint256 _reserveFloorBps,
        uint64 _cooldown
    ) external onlyOwner {
        if (_reserveFloorBps > BPS) revert BadPolicy();
        maxPayoutPerPolicy = _maxPayoutPerPolicy;
        dailyCap = _dailyCap;
        reserveFloorBps = _reserveFloorBps;
        cooldown = _cooldown;
    }

    function setConsensus(uint256 _quorum, uint256 _maxDeviationBps, uint64 _maxStaleness) external onlyOwner {
        if (_quorum == 0 || _quorum > 3) revert BadPolicy();
        quorum = _quorum;
        maxDeviationBps = _maxDeviationBps;
        maxStaleness = _maxStaleness;
    }
}
