// File: PepeLayer_PresaleEngine.sol
// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/*──────────────────────────────────────────────
    Core control mixins for the sale engine
──────────────────────────────────────────────*/
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {
    ReentrancyGuard
} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {
    IERC20,
    IERC20Metadata
} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {
    SafeERC20
} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/*──────────────────────────────────────────────
    External signal providers
    (pricing oracle / staking uplink)
──────────────────────────────────────────────*/
interface IAggregatorV3 {
    function latestRoundData()
        external
        view
        returns (uint80, int256, uint256, uint256, uint80);
    function decimals() external view returns (uint8);
}

interface IStakingManager {
    function depositByPresale(address user, uint256 amount) external;
}

/*──────────────────────────────────────────────
    PepeLayer Presale Engine

    Multi window distributor for the network token,
    accepting heterogeneous payment assets and using
    oracle based unit quoting across staged price bands.
──────────────────────────────────────────────*/
contract PepeLayerPresale is Ownable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    /*──────────────────────────────────────────────
        Stage schema (pricing window descriptor)

        usdPerToken uses a synthetic USD grid (1e18).
        capTokens is expressed in token native units.
    ──────────────────────────────────────────────*/
    struct Stage {
        uint256 usdPerToken; // unit quote for this window (USD x 1e18)
        uint256 capTokens; // total token bandwidth assigned to the window
        uint256 soldTokens; // egress counter within this window
        uint256 usdRaised; // revenue counter, USD domain (1e18 scaled)
        uint256 maxUsdRaise; // optional revenue ceiling, 0 means disabled
        uint64 startTime; // optional activation hint (not enforced)
        uint64 endTime; // optional sunset hint (not enforced)
        bool paused; // per window halt switch
    }

    /*──────────────────────────────────────────────
        Core asset and system bindings
    ──────────────────────────────────────────────*/
    IERC20 public token;
    IERC20 public usdt;
    IAggregatorV3 public oracle;
    address public treasury;
    IStakingManager public stakingManager;

    uint8 public tokenDecimals;
    uint8 public usdtDecimals;
    uint256 public scale; // 10^tokenDecimals, used as pricing resolution

    /* Stage schedule */
    Stage[] private _stages;
    uint256 public currentStage;

    /*──────────────────────────────────────────────
        Aggregate telemetry
        (high level presale counters)
    ──────────────────────────────────────────────*/
    uint256 private totalTokenSold;
    uint256 private totalUsdRaised;
    uint256 private uniqueBuyers;

    // minimum notional allocation in USD-grid (1e18 space)
    uint256 public minUsdPurchase = 50 * 1e18;

    /* User specific accounting */
    mapping(address => uint256) private purchased;
    mapping(address => bool) private isBuyer;

    bool public claimEnabled;
    bool public globalPause;

    /*──────────────────────────────────────────────
        Event verbosity control
        (operator view shaping)
    ──────────────────────────────────────────────*/
    enum EventsMode {
        Detailed,
        Compact,
        Minimal
    }
    EventsMode public eventsMode;

    event EventsModeChanged(EventsMode mode);

    function setEventsMode(EventsMode mode) external onlyOwner {
        eventsMode = mode;
        emit EventsModeChanged(mode);
    }

    /*──────────────────────────────────────────────
        Event streams
        (high and low resolution channels)
    ──────────────────────────────────────────────*/
    // Split aware events, exposing per window allocations
    event TokensBoughtSplit(
        address indexed buyer,
        address paymentToken, // address(0) when using native gas asset
        uint256 payAmount,
        uint256 totalUsdSpent,
        uint256 totalTokens,
        uint256[] stageIndexes,
        uint256[] stageUsd,
        uint256[] stageTokens
    );

    event TokensBoughtAndStakedSplit(
        address indexed buyer,
        address paymentToken,
        uint256 payAmount,
        uint256 totalUsdSpent,
        uint256 totalTokens,
        uint256[] stageIndexes,
        uint256[] stageUsd,
        uint256[] stageTokens
    );

    // Compact events, omitting per window breakdown
    event TokensBought(
        address indexed buyer,
        address paymentToken,
        uint256 payAmount,
        uint256 totalUsdSpent,
        uint256 totalTokens
    );

    event TokensBoughtAndStaked(
        address indexed buyer,
        address paymentToken,
        uint256 payAmount,
        uint256 totalUsdSpent,
        uint256 totalTokens
    );

    // Claim and configuration signals
    event TokensClaimed(address indexed buyer, uint256 amount);
    event TokensClaimedAndStaked(address indexed buyer, uint256 amount);
    event StageAdded(uint256 indexed id, uint256 price, uint256 cap);
    event StageUpdated(uint256 indexed id, uint256 price, uint256 cap);
    event StagePaused(uint256 indexed id, bool paused);
    event StageAdvanced(uint256 newStage);
    event StageManuallyAdvanced(uint256 fromStage, uint256 toStage);
    event ClaimEnabled(bool status);
    event TreasuryChanged(address indexed newTreasury);
    event OracleChanged(address indexed newOracle);
    event TokenChanged(address indexed newToken);
    event UsdtChanged(address indexed newUsdt);
    event StakingManagerSet(address indexed mgr);
    event MinimumPurchaseSet(uint256 newMinUsd);

    // Extended control surface for stage schedule shaping
    event StageEarlyEnded(
        uint256 indexed stageId,
        uint256 rolloverTokens,
        uint256 newCurrentStage
    );
    event StageCanceled(
        uint256 indexed stageId,
        uint256 rolloverTokens,
        uint256 newCurrentStage
    );
    event StageAddedSimple(
        uint256 indexed id,
        uint256 price,
        uint256 cap,
        uint256 maxUsdRaise,
        bool paused
    );
    event UnsoldTokensRescued(uint256 amount);

    /*──────────────────────────────────────────────
        Internal sentinels (error codes)
    ──────────────────────────────────────────────*/
    error ZeroAddress();
    error Range(uint256 i);
    error SoldOut();
    error Same();
    error Paused();
    error BelowMin();
    error NoStakeManager();
    error ClaimOff();
    error BadStage(); // malformed window configuration
    error NoStage();
    error NothingToEnd();
    error Corrupt();
    error NoUSDT();
    error None();
    error Zero();
    error InsufficientFutureStages();
    error Oracle();
    error DebugDisabled();
    error DebugLocked();
    error TokenConfigAlreadyLocked();

    /*──────────────────────────────────────────────
        User facing soft views
        (UX helpers, no control impact)
    ──────────────────────────────────────────────*/
    function getMyClaimable() external view returns (uint256) {
        return purchased[msg.sender];
    }

    function getMySummary()
        external
        view
        returns (
            uint256 claimable,
            bool hasPurchased,
            uint256 totalSold,
            uint256 totalUsd
        )
    {
        claimable = purchased[msg.sender];
        hasPurchased = isBuyer[msg.sender];
        totalSold = totalTokenSold;
        totalUsd = totalUsdRaised;
    }

    // Operator oriented single user probe
    function getUserSummary(
        address user
    ) external view returns (uint256 claimable, bool hasPurchased) {
        claimable = purchased[user];
        hasPurchased = isBuyer[user];
    }

    /*──────────────────────────────────────────────
        Debug view fuse
        (one way downgrade for extra internals)
    ──────────────────────────────────────────────*/
    bool public debugViewsEnabled; // gated extra introspection
    bool public debugViewsLocked; // once locked, cannot be reenabled

    event DebugViewsToggled(bool enabled);
    event DebugViewsLocked();

    function setDebugViews(bool v) external onlyOwner {
        if (debugViewsLocked) revert DebugLocked();
        if (debugViewsEnabled == v) return;
        debugViewsEnabled = v;
        emit DebugViewsToggled(v);
    }

    // irreversible: turns off and locks any extra views
    function lockDebugViews() external onlyOwner {
        if (debugViewsLocked) return;
        debugViewsEnabled = false;
        debugViewsLocked = true;
        emit DebugViewsLocked();
    }

    /*──────────────────────────────────────────────
        Initialization
        (bind core assets, oracle and stage schedule)
    ──────────────────────────────────────────────*/
    constructor(
        address token_,
        address usdt_,
        address treasury_,
        address oracle_,
        Stage[] memory stages_
    ) Ownable(msg.sender) {
        // basic reference integrity guard
        if (
            token_ == address(0) ||
            usdt_ == address(0) ||
            treasury_ == address(0)
        ) {
            revert ZeroAddress();
        }

        token = IERC20(token_);
        usdt = IERC20(usdt_);
        treasury = treasury_;
        oracle = IAggregatorV3(oracle_);
        tokenDecimals = IERC20Metadata(token_).decimals();
        usdtDecimals = IERC20Metadata(usdt_).decimals();
        scale = 10 ** tokenDecimals;

        // attach initial window schedule
        for (uint256 i; i < stages_.length; ++i) {
            require(
                stages_[i].usdPerToken > 0 && stages_[i].capTokens > 0,
                "stage"
            );
            _stages.push(stages_[i]);
            emit StageAdded(i, stages_[i].usdPerToken, stages_[i].capTokens);
        }
    }

    /*──────────────────────────────────────────────
        ADMIN CONFIG
        (low frequency configuration layer)
    ──────────────────────────────────────────────*/

    bool public tokenConfigLocked;

    event TokenConfigLocked();

    // optional: freeze token/usdt references once stable
    function lockTokenConfig() external onlyOwner {
        if (tokenConfigLocked) return;
        tokenConfigLocked = true;
        emit TokenConfigLocked();
    }

    function setTreasury(address t) external onlyOwner {
        if (t == address(0)) revert ZeroAddress();
        treasury = t;
        emit TreasuryChanged(t);
    }

    function setOracle(address o) external onlyOwner {
        if (o == address(0)) revert ZeroAddress();
        if (o == address(oracle)) return;
        oracle = IAggregatorV3(o);
        emit OracleChanged(o);
    }

    function setToken(address t) external onlyOwner {
        if (tokenConfigLocked) revert TokenConfigAlreadyLocked();
        if (t == address(0)) revert ZeroAddress();
        if (t == address(token)) return;
        token = IERC20(t);
        tokenDecimals = IERC20Metadata(t).decimals();
        scale = 10 ** tokenDecimals;
        emit TokenChanged(t);

        // maintain staking approval path if already wired
        if (address(stakingManager) != address(0)) {
            IERC20(t).approve(address(stakingManager), type(uint256).max);
        }
    }

    function setUsdt(address u) external onlyOwner {
        if (tokenConfigLocked) revert TokenConfigAlreadyLocked();
        if (u == address(0)) revert ZeroAddress();
        if (u == address(usdt)) return;
        usdt = IERC20(u);
        usdtDecimals = IERC20Metadata(u).decimals();
        emit UsdtChanged(u);
    }

    function setStakingManager(address mgr) external onlyOwner {
        if (mgr == address(0)) revert ZeroAddress();
        if (mgr == address(stakingManager)) return;
        stakingManager = IStakingManager(mgr);
        IERC20(token).approve(mgr, type(uint256).max);
        emit StakingManagerSet(mgr);
    }

    function toggleClaim(bool v) external onlyOwner {
        claimEnabled = v;
        emit ClaimEnabled(v);
    }

    function setGlobalPause(bool v) external onlyOwner {
        globalPause = v;
    }

    function setMinPurchaseUsd(uint256 newMinUsd) external onlyOwner {
        require(newMinUsd > 0, "zero");
        minUsdPurchase = newMinUsd;
        emit MinimumPurchaseSet(newMinUsd);
    }

    /*──────────────────────────────────────────────
        STAGE MANAGEMENT
        (window schedule operations)
    ──────────────────────────────────────────────*/
    function addStage(Stage calldata s) external onlyOwner {
        if (s.usdPerToken == 0 || s.capTokens == 0) revert BadStage();
        _stages.push(s);
        emit StageAdded(_stages.length - 1, s.usdPerToken, s.capTokens);
    }

    // convenience constructor for a basic window row
    function addStageSimple(
        uint256 usdPerToken,
        uint256 capTokens,
        uint256 maxUsdRaise,
        bool paused
    ) external onlyOwner {
        if (usdPerToken == 0 || capTokens == 0) revert BadStage();
        Stage memory s = Stage({
            usdPerToken: usdPerToken,
            capTokens: capTokens,
            soldTokens: 0,
            usdRaised: 0,
            maxUsdRaise: maxUsdRaise,
            startTime: 0,
            endTime: 0,
            paused: paused
        });
        _stages.push(s);
        emit StageAddedSimple(
            _stages.length - 1,
            usdPerToken,
            capTokens,
            maxUsdRaise,
            paused
        );
    }

    // update window parameters while preserving historical counters
    function updateStage(uint256 i, Stage calldata s) external onlyOwner {
        if (i >= _stages.length) revert Range(i);
        if (s.usdPerToken == 0 || s.capTokens == 0) revert BadStage();

        Stage storage cur = _stages[i];

        // prevent shrinking capacity below already allocated volume
        if (cur.soldTokens > s.capTokens) revert Corrupt();

        // only mutable parameters are updated
        cur.usdPerToken = s.usdPerToken;
        cur.capTokens = s.capTokens;
        cur.maxUsdRaise = s.maxUsdRaise;
        cur.startTime = s.startTime;
        cur.endTime = s.endTime;
        cur.paused = s.paused;

        emit StageUpdated(i, s.usdPerToken, s.capTokens);

        // optional auto advancing if we end up fully saturated
        if (i == currentStage) {
            bool reachedCap = cur.soldTokens >= cur.capTokens;
            bool reachedUsd = (cur.maxUsdRaise > 0 &&
                cur.usdRaised >= cur.maxUsdRaise);
            if ((reachedCap || reachedUsd) && i + 1 < _stages.length) {
                currentStage = i + 1;
                emit StageAdvanced(currentStage);
            }
        }
    }

    function pauseStage(uint256 i, bool v) external onlyOwner {
        if (i >= _stages.length) revert Range(i);
        _stages[i].paused = v;
        emit StagePaused(i, v);
    }

    /// @notice Manual pointer move within the schedule when required.
    function manualAdvance(uint256 newStage) external onlyOwner {
        uint256 cur = currentStage;
        if (newStage >= _stages.length) revert Range(newStage);
        if (newStage == cur) revert Same();
        if (newStage > currentStage) {
            Stage storage s = _stages[cur];
            bool reachedCap = s.soldTokens >= s.capTokens;
            bool reachedUsd = (s.maxUsdRaise > 0 &&
                s.usdRaised >= s.maxUsdRaise);
            // prevent bypassing an active window
            if (!reachedCap && !reachedUsd) revert BadStage();
        }
        emit StageManuallyAdvanced(currentStage, newStage);
        currentStage = newStage;
    }

    function stagesCount() external view returns (uint256) {
        if (!debugViewsEnabled) revert DebugDisabled();
        return _stages.length;
    }

    function getStage(uint256 i) external view returns (Stage memory) {
        if (!debugViewsEnabled) revert DebugDisabled();
        if (i >= _stages.length) revert Range(i);
        return _stages[i];
    }

    /*──────────────────────────────────────────────
        Stage schedule extensions
        (early close / cancellation and rollover)
    ──────────────────────────────────────────────*/
    function earlyEndAndRollover() external onlyOwner {
        uint256 i = currentStage;
        if (i >= _stages.length) revert NoStage();
        Stage storage cur = _stages[i];
        if (cur.paused) revert Paused();

        uint256 sold = cur.soldTokens;
        uint256 cap = cur.capTokens;
        if (sold >= cap) revert NothingToEnd();

        uint256 rollover = cap - sold;

        // lock this window at its observed sold volume
        cur.capTokens = sold;

        if (i + 1 < _stages.length) {
            _stages[i + 1].capTokens += rollover;
            currentStage = i + 1;
            emit StageEarlyEnded(i, rollover, currentStage);
            emit StageAdvanced(currentStage);
        } else {
            emit StageEarlyEnded(i, 0, currentStage);
        }
    }

    function cancelCurrentStageAndContinue() external onlyOwner {
        uint256 i = currentStage;
        if (i >= _stages.length) revert NoStage();

        Stage storage cur = _stages[i];

        uint256 sold = cur.soldTokens;
        uint256 cap = cur.capTokens;
        if (sold > cap) revert Corrupt();

        uint256 rollover = cap > sold ? (cap - sold) : 0;

        cur.capTokens = sold;
        cur.paused = true;

        if (i + 1 < _stages.length) {
            _stages[i + 1].capTokens += rollover;
            currentStage = i + 1;
            emit StageCanceled(i, rollover, currentStage);
            emit StageAdvanced(currentStage);
        } else {
            emit StageCanceled(i, 0, currentStage);
        }
    }

    /*──────────────────────────────────────────────
        BUY LOGIC
        (USDT and native gas asset entrypoints)
    ──────────────────────────────────────────────*/
    function buyWithUsdt(uint256 usdtAmount, bool stake) external nonReentrant {
        if (globalPause) revert Paused();
        if (usdtAmount == 0) revert NoUSDT();

        IERC20 _usdt = usdt;
        address _treasury = treasury;

        uint256 usdAmount = _toUsd(usdtAmount);
        if (usdAmount < minUsdPurchase) revert BelowMin();
        (
            uint256 totalTokens,
            uint256 usdUsed,
            uint256[] memory idx,
            uint256[] memory usdParts,
            uint256[] memory tokenParts
        ) = _simulateAllocationUsd(usdAmount);

        _applyAllocation(idx, usdParts, tokenParts);

        _usdt.safeTransferFrom(msg.sender, _treasury, usdtAmount);

        _finalizePurchase(
            msg.sender,
            totalTokens,
            usdUsed,
            address(_usdt),
            usdtAmount,
            stake,
            idx,
            usdParts,
            tokenParts
        );
    }

    function buyWithEth(bool stake) external payable nonReentrant {
        if (globalPause) revert Paused();
        if (msg.value == 0) revert BelowMin();

        uint256 usdAmount = _ethToUsd(msg.value);
        if (usdAmount < minUsdPurchase) revert BelowMin();
        (
            uint256 totalTokens,
            uint256 usdUsed,
            uint256[] memory idx,
            uint256[] memory usdParts,
            uint256[] memory tokenParts
        ) = _simulateAllocationUsd(usdAmount);

        _applyAllocation(idx, usdParts, tokenParts);

        address _treasury = treasury;

        (bool ok, ) = payable(_treasury).call{value: msg.value}("");
        if (!ok) revert();

        _finalizePurchase(
            msg.sender,
            totalTokens,
            usdUsed,
            address(0),
            msg.value,
            stake,
            idx,
            usdParts,
            tokenParts
        );
    }

    /*──────────────────────────────────────────────
        CLAIM
        (deferred delivery or direct staking)
    ──────────────────────────────────────────────*/
    function claim(bool stake) external nonReentrant {
        if (!claimEnabled) revert ClaimOff();
        uint256 amount = purchased[msg.sender];
        if (amount == 0) revert None();

        purchased[msg.sender] = 0;

        if (stake) {
            if (address(stakingManager) == address(0)) revert NoStakeManager();
            stakingManager.depositByPresale(msg.sender, amount);
            emit TokensClaimedAndStaked(msg.sender, amount);
        } else {
            IERC20(token).safeTransfer(msg.sender, amount);
            emit TokensClaimed(msg.sender, amount);
        }
    }

    /*──────────────────────────────────────────────
        Public views
        (quoting helpers and high level stats)
    ──────────────────────────────────────────────*/
    function quoteEthForTokens(
        uint256 tokens
    ) external view returns (uint256 ethRequired) {
        uint256 usd = _quoteUsdForTokensAcrossStages(tokens);
        ethRequired = _usdToEth(usd);
    }

    function quoteUsdtForTokens(
        uint256 tokens
    ) external view returns (uint256 usdtRequired) {
        uint256 usd = _quoteUsdForTokensAcrossStages(tokens);
        usdtRequired = _usdToUsdt(usd);
    }

    function quoteTokensForUsd(
        uint256 usdBudget
    )
        external
        view
        returns (
            uint256 tokensOut,
            uint256[] memory stageIndexes,
            uint256[] memory stageUsd,
            uint256[] memory stageTokens
        )
    {
        (
            tokensOut,
            ,
            stageIndexes,
            stageUsd,
            stageTokens
        ) = _simulateAllocationUsd(usdBudget);
    }

    function getOverallStatsOwner()
        external
        view
        onlyOwner
        returns (uint256 tokensSold, uint256 usdRaised, uint256 buyers)
    {
        return (totalTokenSold, totalUsdRaised, uniqueBuyers);
    }

    // returns current window plus a forward peek, if present
    function getActiveWindow()
        external
        view
        returns (
            uint256 _current,
            Stage memory _curStage,
            uint256 _nextIndex,
            Stage memory _nextStage
        )
    {
        uint256 cur = currentStage;
        _current = cur;
        _curStage = _stages[cur];
        uint256 nxt = cur + 1;
        if (nxt < _stages.length) {
            _nextIndex = nxt;
            _nextStage = _stages[nxt];
        }
    }

    /*──────────────────────────────────────────────
        ALLOCATION (SIMULATE/APPLY)
        (compute split across windows and commit)
    ──────────────────────────────────────────────*/
    function _simulateAllocationUsd(
        uint256 usdBudget
    )
        internal
        view
        returns (
            uint256 totalTokens,
            uint256 usdUsedTotal,
            uint256[] memory stageIdx,
            uint256[] memory usdParts,
            uint256[] memory tokenParts
        )
    {
        uint256 i = currentStage;
        Stage[] storage stages = _stages;
        uint256 n = _stages.length;
        uint256 remaining = usdBudget;
        uint256 _scale = scale;

        stageIdx = new uint256[](n);
        usdParts = new uint256[](n);
        tokenParts = new uint256[](n);
        uint256 touches;

        while (i < n && remaining > 0) {
            Stage storage s = stages[i];

            bool paused = s.paused;
            uint256 sold = s.soldTokens;
            uint256 cap = s.capTokens;

            if (paused) {
                unchecked {
                    ++i;
                }
                continue;
            }

            uint256 leftTokens = cap - sold;

            uint256 maxUsd = s.maxUsdRaise;
            uint256 raised = s.usdRaised;

            uint256 stageLeftUsd = (maxUsd > 0 && raised < maxUsd)
                ? (maxUsd - raised)
                : type(uint256).max;

            if (stageLeftUsd == 0) {
                unchecked {
                    ++i;
                }
                continue;
            }

            uint256 price = s.usdPerToken;
            uint256 usdThisStage = remaining < stageLeftUsd
                ? remaining
                : stageLeftUsd;

            uint256 tokensThisStage = _tokensFromUsd(
                usdThisStage,
                price,
                _scale
            );

            if (tokensThisStage > leftTokens) {
                tokensThisStage = leftTokens;
                usdThisStage = (tokensThisStage * price) / _scale;
            }
            if (tokensThisStage == 0) break;

            stageIdx[touches] = i;
            usdParts[touches] = usdThisStage;
            tokenParts[touches] = tokensThisStage;

            totalTokens += tokensThisStage;
            usdUsedTotal += usdThisStage;

            remaining -= usdThisStage;
            unchecked {
                ++touches;
                ++i;
            }
        }
        if (touches == 0) revert SoldOut();

        // shrink arrays to actual touch count to keep gas acceptable
        assembly {
            mstore(stageIdx, touches)
            mstore(usdParts, touches)
            mstore(tokenParts, touches)
        }
    }

    function _applyAllocation(
        uint256[] memory stageIdx,
        uint256[] memory usdParts,
        uint256[] memory tokenParts
    ) internal {
        uint256 len = stageIdx.length;
        for (uint256 k = 0; k < len; ) {
            uint256 i = stageIdx[k];
            Stage storage s = _stages[i];

            s.soldTokens += tokenParts[k];
            s.usdRaised += usdParts[k];

            bool reachedCap = s.soldTokens >= s.capTokens;
            bool reachedUsd = s.maxUsdRaise > 0 && s.usdRaised >= s.maxUsdRaise;
            if ((reachedCap || reachedUsd) && i == currentStage) {
                uint256 next = i + 1;
                if (next < _stages.length) {
                    currentStage = next;
                    emit StageAdvanced(next);
                }
            }
            unchecked {
                ++k;
            }
        }
    }

    function _finalizePurchase(
        address buyer,
        uint256 totalTokens,
        uint256 usdUsed,
        address payToken,
        uint256 payAmount,
        bool stake,
        uint256[] memory idx,
        uint256[] memory usdParts,
        uint256[] memory tokenParts
    ) internal {
        if (!isBuyer[buyer]) {
            isBuyer[buyer] = true;
            ++uniqueBuyers;
        }

        totalTokenSold += totalTokens;
        totalUsdRaised += usdUsed;

        if (stake) {
            if (address(stakingManager) == address(0)) revert NoStakeManager();
            stakingManager.depositByPresale(buyer, totalTokens);

            EventsMode mStake = eventsMode;
            if (mStake == EventsMode.Detailed) {
                emit TokensBoughtAndStakedSplit(
                    buyer,
                    payToken,
                    payAmount,
                    usdUsed,
                    totalTokens,
                    idx,
                    usdParts,
                    tokenParts
                );
            } else if (mStake == EventsMode.Compact) {
                emit TokensBoughtAndStaked(
                    buyer,
                    payToken,
                    payAmount,
                    usdUsed,
                    totalTokens
                );
            } else {
                // Minimal mode: no per purchase event
            }
        } else {
            purchased[buyer] += totalTokens;

            EventsMode m = eventsMode;
            if (m == EventsMode.Detailed) {
                emit TokensBoughtSplit(
                    buyer,
                    payToken,
                    payAmount,
                    usdUsed,
                    totalTokens,
                    idx,
                    usdParts,
                    tokenParts
                );
            } else if (m == EventsMode.Compact) {
                emit TokensBought(
                    buyer,
                    payToken,
                    payAmount,
                    usdUsed,
                    totalTokens
                );
            } else {
                // Minimal mode: no per purchase event
            }
        }
    }

    /*──────────────────────────────────────────────
        CROSS STAGE QUOTING
        (walk schedule to compute blended price)
    ──────────────────────────────────────────────*/
    function _quoteUsdForTokensAcrossStages(
        uint256 tokensWanted
    ) internal view returns (uint256 usdTotal) {
        if (tokensWanted == 0) revert Zero();

        uint256 i = currentStage;
        uint256 n = _stages.length;
        uint256 remaining = tokensWanted;
        uint256 _scale = scale;

        while (i < n && remaining > 0) {
            Stage memory s = _stages[i];
            if (s.paused) {
                ++i;
                continue;
            }

            uint256 leftTokens = s.capTokens - s.soldTokens;
            if (leftTokens == 0) {
                ++i;
                continue;
            }

            uint256 stageUsdHeadroom = (s.maxUsdRaise > 0 &&
                s.usdRaised < s.maxUsdRaise)
                ? (s.maxUsdRaise - s.usdRaised)
                : type(uint256).max;

            uint256 tokensByUsdHeadroom = (stageUsdHeadroom ==
                type(uint256).max)
                ? leftTokens
                : (stageUsdHeadroom * _scale) / s.usdPerToken;

            uint256 takeTokens = remaining;
            if (takeTokens > leftTokens) takeTokens = leftTokens;
            if (takeTokens > tokensByUsdHeadroom)
                takeTokens = tokensByUsdHeadroom;
            if (takeTokens == 0) break;

            uint256 usdThis = (takeTokens * s.usdPerToken) / _scale;
            usdTotal += usdThis;
            remaining -= takeTokens;
            unchecked {
                ++i;
            }
        }

        if (remaining != 0) revert InsufficientFutureStages();
    }

    /*──────────────────────────────────────────────
        CONVERSIONS
        (oracle backed ETH/USD and stable conversions)
    ──────────────────────────────────────────────*/
    function _ethToUsd(uint256 weiAmt) internal view returns (uint256) {
        (, int256 answer, , , ) = oracle.latestRoundData();
        // Oracle must emit a strictly positive price to be considered valid
        if (answer <= 0) revert Oracle();
        uint8 d = oracle.decimals();
        uint256 price = uint256(answer);
        if (d >= 18) return (weiAmt * price) / (10 ** d);
        uint256 scaled = price * (10 ** (18 - d));
        return (weiAmt * scaled) / 1e18;
    }

    function _usdToEth(uint256 usdAmount) internal view returns (uint256) {
        (, int256 answer, , , ) = oracle.latestRoundData();
        if (answer <= 0) revert Oracle();
        uint8 d = oracle.decimals();
        uint256 price = uint256(answer);
        if (d >= 18) return (usdAmount * (10 ** d)) / price;
        uint256 scaled = price * (10 ** (18 - d));
        return (usdAmount * 1e18) / scaled;
    }

    function _toUsd(uint256 usdtAmt) internal view returns (uint256) {
        uint8 d = usdtDecimals;
        if (d < 18) return usdtAmt * (10 ** (18 - d));
        return usdtAmt;
    }

    function _usdToUsdt(uint256 usdAmount) internal view returns (uint256) {
        uint8 d = usdtDecimals;
        if (d < 18) return usdAmount / (10 ** (18 - d));
        return usdAmount;
    }

    function _usdOfTokens(
        uint256 tokens,
        uint256 usdPerToken
    ) internal view returns (uint256) {
        return (tokens * usdPerToken) / scale;
    }

    /*──────────────────────────────────────────────
        RESCUE / SAFETY
        (asset recovery and value hygiene)
    ──────────────────────────────────────────────*/
    function rescueERC20(address erc20, uint256 amount) external onlyOwner {
        IERC20(erc20).safeTransfer(treasury, amount);
    }

    // Defensive stance: reject stray native value paths
    receive() external payable {
        revert("Direct ETH not accepted");
    }

    function rescueUnsoldToTreasury(uint256 amount) external onlyOwner {
        IERC20(token).safeTransfer(treasury, amount);
        emit UnsoldTokensRescued(amount);
    }

    /*──────────────────────────────────────────────
        Internal arithmetic helpers
    ──────────────────────────────────────────────*/
    function _min(uint256 a, uint256 b) internal pure returns (uint256) {
        return a < b ? a : b;
    }

    function _usdFromTokens(
        uint256 tokens,
        uint256 usdPerToken,
        uint256 _scale
    ) internal pure returns (uint256) {
        return (tokens * usdPerToken) / _scale;
    }

    function _tokensFromUsd(
        uint256 usd,
        uint256 usdPerToken,
        uint256 _scale
    ) internal pure returns (uint256) {
        return (usd * _scale) / usdPerToken;
    }

    /*──────────────────────────────
          PREVIEW HELPERS
    ──────────────────────────────*/

    function previewTokensForEth(
        uint256 ethAmount
    )
        external
        view
        returns (
            uint256 tokensOut,
            uint256 usdUsed,
            uint256[] memory stageIndexes,
            uint256[] memory stageUsd,
            uint256[] memory stageTokens
        )
    {
        uint256 usdBudget = _ethToUsd(ethAmount);
        (
            tokensOut,
            usdUsed,
            stageIndexes,
            stageUsd,
            stageTokens
        ) = _simulateAllocationUsd(usdBudget);
    }

    function previewUsdFromEth(
        uint256 ethAmount
    ) external view returns (uint256 usdOut) {
        usdOut = _ethToUsd(ethAmount);
    }
}
