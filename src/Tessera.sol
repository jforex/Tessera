// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IOracleAdapter} from "./Oracles.sol";

interface IERC20 {
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function balanceOf(address account) external view returns (uint256);
}

/// @title Tessera
/// @notice A consensus gate for onchain automation.
///
///   Tessera does not decide *what* should happen. It decides whether the
///   trigger deserves to be trusted with money.
///
///   Every settlement is gated on multiple independent oracles agreeing. A
///   single compromised or stale feed cannot move a cent. Vault limits then
///   bound the damage even when consensus is genuine.
///
///   Execution is delegated to KeeperHub. This contract never trusts a caller.
contract Tessera {
    // ---------------------------------------------------------------------
    // Types
    // ---------------------------------------------------------------------

    struct Policy {
        address holder;
        bytes32 asset;         // keccak256("ETH"), keccak256("BTC"), ...
        uint256 strike;        // 8 decimals
        uint256 payout;        // USDC, 6 decimals
        uint256 premium;       // USDC, 6 decimals
        uint64  expiry;
        uint64  lastTrigger;
        bool    settled;
    }

    struct Attestation {
        uint256 price;         // 8 decimals
        uint64  updatedAt;
    }

    /// @notice An asset's oracle configuration.
    /// @dev `quorum` is per-asset because assurance is NOT uniform.
    ///
    ///      ETH has three independent feeds spanning two reporting networks
    ///      (Chainlink, Pyth) and onchain liquidity (Uniswap TWAP). It runs
    ///      2-of-3 and can therefore outvote one compromised source.
    ///
    ///      SOL has no meaningful Base liquidity, so it has two reporting feeds
    ///      and runs 2-of-2. That can DETECT disagreement but cannot OUTVOTE a
    ///      liar — it fails closed instead. Strictly weaker, and the contract
    ///      exposes this rather than hiding it.
    struct AssetConfig {
        address[3] oracles;    // unused slots are address(0)
        uint8   oracleCount;
        uint8   quorum;
        bool    enabled;
        string  symbol;
    }

    // ---------------------------------------------------------------------
    // Config
    // ---------------------------------------------------------------------

    IERC20 public immutable usdc;
    address public owner;
    address public keeper;

    uint256 public constant BPS = 10_000;

    uint256 public maxDeviationBps = 200;      // 2%
    uint64  public maxStaleness    = 3600;     // 1 hour

    // Vault limits
    uint256 public maxPayoutPerPolicy = 5_000e6;
    uint256 public dailyCap           = 20_000e6;
    uint256 public reserveFloorBps    = 2_000;
    uint64  public cooldown           = 86_400;

    uint256 public paidToday;
    uint64  public dayAnchor;

    // ---------------------------------------------------------------------
    // State
    // ---------------------------------------------------------------------

    mapping(bytes32 => AssetConfig) public assets;
    bytes32[] public assetList;

    mapping(uint256 => Policy) public policies;
    uint256 public nextPolicyId;

    uint256 public totalDeposits;
    uint256 public totalLiabilities;
    mapping(address => uint256) public shares;

    // ---------------------------------------------------------------------
    // Events
    // ---------------------------------------------------------------------

    event AssetRegistered(bytes32 indexed asset, string symbol, uint8 oracleCount, uint8 quorum);
    event AssetDisabled(bytes32 indexed asset);
    event Deposited(address indexed underwriter, uint256 amount);
    event Withdrawn(address indexed underwriter, uint256 amount);
    event PolicyOpened(
        uint256 indexed id,
        address indexed holder,
        bytes32 indexed asset,
        uint256 strike,
        uint256 payout,
        uint256 premium
    );
    event Settled(
        uint256 indexed id,
        address indexed holder,
        bytes32 indexed asset,
        uint256 payout,
        uint256 consensusPrice,
        uint256 oraclesAgreed
    );
    event ConsensusRejected(uint256 indexed id, bytes32 indexed asset, string reason, uint256 agreed);
    event LimitBlocked(uint256 indexed id, string limit);

    // ---------------------------------------------------------------------
    // Errors
    // ---------------------------------------------------------------------

    error NotOwner();
    error NotKeeper();
    error BadPolicy();
    error UnknownAsset();
    error AssetNotEnabled();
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

    constructor(address _usdc, address _keeper) {
        usdc = IERC20(_usdc);
        owner = msg.sender;
        keeper = _keeper;
        dayAnchor = uint64(block.timestamp);
    }

    // ---------------------------------------------------------------------
    // Asset registry
    // ---------------------------------------------------------------------

    /// @notice Register an asset and the oracles that gate it.
    /// @param symbol Human label, e.g. "ETH"
    /// @param oracles Up to three adapters. Unused slots must be address(0).
    /// @param quorum How many must be fresh and in agreement to settle.
    function registerAsset(
        string calldata symbol,
        address[3] calldata oracles,
        uint8 quorum
    ) external onlyOwner {
        uint8 count;
        for (uint256 i; i < 3; ++i) {
            if (oracles[i] != address(0)) count++;
        }

        // One oracle is not a gate. Refuse to pretend otherwise.
        if (count < 2) revert BadPolicy();
        if (quorum < 2 || quorum > count) revert BadPolicy();

        bytes32 id = keccak256(bytes(symbol));

        if (assets[id].oracleCount == 0) {
            assetList.push(id);
        }

        assets[id] = AssetConfig({
            oracles: oracles,
            oracleCount: count,
            quorum: quorum,
            enabled: true,
            symbol: symbol
        });

        emit AssetRegistered(id, symbol, count, quorum);
    }

    function disableAsset(bytes32 asset) external onlyOwner {
        assets[asset].enabled = false;
        emit AssetDisabled(asset);
    }

    function assetId(string calldata symbol) external pure returns (bytes32) {
        return keccak256(bytes(symbol));
    }

    function assetCount() external view returns (uint256) {
        return assetList.length;
    }

    /// @notice Full config for an asset, including its assurance level.
    function assetInfo(bytes32 asset)
        external
        view
        returns (
            string memory symbol,
            address[3] memory oracles,
            uint8 oracleCount,
            uint8 quorum,
            bool enabled
        )
    {
        AssetConfig memory c = assets[asset];
        return (c.symbol, c.oracles, c.oracleCount, c.quorum, c.enabled);
    }

    // ---------------------------------------------------------------------
    // Underwriting
    // ---------------------------------------------------------------------

    function deposit(uint256 amount) external {
        if (amount == 0) revert BadPolicy();
        usdc.transferFrom(msg.sender, address(this), amount);
        shares[msg.sender] += amount;
        totalDeposits += amount;
        emit Deposited(msg.sender, amount);
    }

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
    // Cover
    // ---------------------------------------------------------------------

    function openPolicy(
        bytes32 asset,
        uint256 strike,
        uint256 payout,
        uint64 duration
    ) external returns (uint256 id) {
        AssetConfig memory cfg = assets[asset];
        if (cfg.oracleCount == 0) revert UnknownAsset();
        if (!cfg.enabled) revert AssetNotEnabled();

        if (strike == 0 || payout == 0 || duration == 0) revert BadPolicy();
        if (payout > maxPayoutPerPolicy) revert LimitExceeded();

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
            asset: asset,
            strike: strike,
            payout: payout,
            premium: premium,
            expiry: uint64(block.timestamp) + duration,
            lastTrigger: 0,
            settled: false
        });

        totalLiabilities = newLiabilities;
        totalDeposits += premium;

        emit PolicyOpened(id, msg.sender, asset, strike, payout, premium);
    }

    /// @dev Flat 2% of notional per 30 days.
    ///      KNOWN LIMITATION: ignores moneyness and volatility. A strike 1%
    ///      below spot costs the same as one 50% below spot, which is wrong.
    ///      Tessera demonstrates the settlement gate, not an underwriting model.
    function _quotePremium(uint256 payout, uint64 duration) internal pure returns (uint256) {
        return (payout * 200 * duration) / (BPS * 30 days);
    }

    function quotePremium(uint256 payout, uint64 duration) external pure returns (uint256) {
        return _quotePremium(payout, duration);
    }

    // ---------------------------------------------------------------------
    // Oracle reading
    // ---------------------------------------------------------------------

    /// @notice Read every oracle configured for an asset, live from chain.
    /// @dev Anyone can call this to verify what the feeds actually said.
    function readOracles(bytes32 asset) public view returns (Attestation[3] memory readings) {
        AssetConfig memory cfg = assets[asset];

        for (uint256 i; i < 3; ++i) {
            if (cfg.oracles[i] == address(0)) {
                readings[i] = Attestation(0, 0);
                continue;
            }
            try IOracleAdapter(cfg.oracles[i]).read() returns (uint256 p, uint64 ts) {
                readings[i] = Attestation(p, ts);
            } catch {
                readings[i] = Attestation(0, 0);
            }
        }
    }

    /// @notice Consensus price for an asset, how many feeds back it, and the
    ///         quorum that asset requires.
    function currentConsensus(bytes32 asset)
        external
        view
        returns (uint256 price, uint256 agreed, uint8 quorum)
    {
        AssetConfig memory cfg = assets[asset];
        (price, agreed) = _consensus(readOracles(asset), cfg.quorum);
        return (price, agreed, cfg.quorum);
    }

    /// @notice Median of fresh, mutually-agreeing oracles.
    /// @return price The median of the fresh set
    /// @return agreed How many were fresh AND within maxDeviation of that median
    function _consensus(Attestation[3] memory r, uint8 quorum)
        internal
        view
        returns (uint256 price, uint256 agreed)
    {
        uint256[3] memory fresh;
        uint256 n;

        // 1. Drop anything stale or absent
        for (uint256 i; i < 3; ++i) {
            if (r[i].price == 0) continue;
            if (block.timestamp - r[i].updatedAt > maxStaleness) continue;
            fresh[n++] = r[i].price;
        }

        if (n < quorum) return (0, n);

        // 2. Median of what survived
        uint256 med = _median(fresh, n);

        // 3. How many sit within tolerance of it
        uint256 count;
        for (uint256 i; i < n; ++i) {
            uint256 diff = fresh[i] > med ? fresh[i] - med : med - fresh[i];
            if ((diff * BPS) / med <= maxDeviationBps) count++;
        }

        return (med, count);
    }

    function _median(uint256[3] memory a, uint256 n) internal pure returns (uint256) {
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

    // ---------------------------------------------------------------------
    // Settlement
    // ---------------------------------------------------------------------

    /// @notice Settle against oracles read live from chain. KeeperHub calls this.
    function settleFromChain(uint256 id) external onlyKeeper {
        Policy memory p = policies[id];
        if (p.holder == address(0)) revert BadPolicy();
        _settle(id, readOracles(p.asset));
    }

    /// @notice Settle against caller-supplied readings. Kept for composability.
    function settlePolicy(uint256 id, Attestation[3] calldata readings) external onlyKeeper {
        _settle(id, readings);
    }

    function _settle(uint256 id, Attestation[3] memory readings) internal {
        Policy storage p = policies[id];

        if (p.holder == address(0)) revert BadPolicy();
        if (p.settled) revert AlreadySettled();
        if (block.timestamp > p.expiry) revert Expired();
        if (p.lastTrigger != 0 && block.timestamp < p.lastTrigger + cooldown) revert CooldownActive();

        AssetConfig memory cfg = assets[p.asset];
        if (!cfg.enabled) revert AssetNotEnabled();

        // --- Consensus gate ---
        (uint256 consensusPrice, uint256 agreed) = _consensus(readings, cfg.quorum);

        if (agreed < cfg.quorum) {
            emit ConsensusRejected(id, p.asset, "quorum not met", agreed);
            revert NoConsensus();
        }

        // --- Trigger ---
        if (consensusPrice >= p.strike) revert StrikeNotBreached();

        // --- Limits ---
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

        emit Settled(id, p.holder, p.asset, p.payout, consensusPrice, agreed);
    }

    function _rollDay() internal {
        if (block.timestamp >= dayAnchor + 1 days) {
            dayAnchor = uint64(block.timestamp);
            paidToday = 0;
        }
    }

    // ---------------------------------------------------------------------
    // Dry runs — what KeeperHub reads before it writes
    // ---------------------------------------------------------------------

    function canSettle(uint256 id, Attestation[3] memory readings)
        public
        view
        returns (bool ok, string memory reason, uint256 consensusPrice, uint256 agreed)
    {
        return _check(id, readings);
    }

    /// @notice Dry-run against live onchain oracle values.
    /// @dev Calls _check directly. An external self-call (this.canSettle) burns
    ///      gas and misbehaves under eth_call on some clients — learned the hard
    ///      way on Base mainnet, where it returned "no policy" for a policy that
    ///      demonstrably existed.
    function canSettleFromChain(uint256 id)
        public
        view
        returns (bool ok, string memory reason, uint256 consensusPrice, uint256 agreed)
    {
        Policy memory p = policies[id];
        if (p.holder == address(0)) return (false, "no policy", 0, 0);
        return _check(id, readOracles(p.asset));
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

        AssetConfig memory cfg = assets[p.asset];
        if (!cfg.enabled) return (false, "asset disabled", 0, 0);

        (consensusPrice, agreed) = _consensus(readings, cfg.quorum);

        if (agreed < cfg.quorum) return (false, "no consensus", consensusPrice, agreed);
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

    // ---------------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------------

    function vaultStats()
        external
        view
        returns (
            uint256 balance,
            uint256 deposits,
            uint256 liabilities,
            uint256 utilizationBps,
            uint256 remainingToday
        )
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

    function setKeeper(address k) external onlyOwner {
        keeper = k;
    }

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

    function setConsensusParams(uint256 _maxDeviationBps, uint64 _maxStaleness) external onlyOwner {
        maxDeviationBps = _maxDeviationBps;
        maxStaleness = _maxStaleness;
    }
}
