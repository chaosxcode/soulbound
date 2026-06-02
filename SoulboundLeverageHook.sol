// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// v4-core
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "v4-core/interfaces/callback/IUnlockCallback.sol";
import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {Hooks} from "v4-core/libraries/Hooks.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {Currency, CurrencyLibrary} from "v4-core/types/Currency.sol";
import {BalanceDelta} from "v4-core/types/BalanceDelta.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary, toBeforeSwapDelta} from "v4-core/types/BeforeSwapDelta.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/types/PoolOperation.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";
import {FullMath} from "v4-core/libraries/FullMath.sol";
import {StateLibrary} from "v4-core/libraries/StateLibrary.sol";

// v4-periphery
import {LiquidityAmounts} from "v4-periphery/libraries/LiquidityAmounts.sol";

// uniswap-hooks
import {BaseHook} from "uniswap-hooks/base/BaseHook.sol";

// solmate
import {ERC6909} from "solmate/src/tokens/ERC6909.sol";

// local
import {SOUL} from "./SOUL.sol";
import {PositionMath} from "./libraries/PositionMath.sol";

/// @title  SoulboundLeverageHook — recursive-leverage soulbound LP, single Uniswap v4 hook
/// @notice See plan.md §6 for full design rationale. After `start()` + `renounceOwnership()`
///         the protocol is fully immutable: no admin, no pause, no upgrade.
contract SoulboundLeverageHook is BaseHook, ERC6909, IUnlockCallback {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    // ── Constants ────────────────────────────────────────────────────────
    bytes32 constant SEED_SALT          = bytes32(0);
    uint256 constant RECEIPT_ID         = 1;
    uint16  constant LOOP_LTV_BPS       = 7000;        // 70%
    uint16  constant LIQ_LTV_BPS        = 8000;        // liquidate when V × 0.8 < D
    uint16  constant LIQ_BONUS_BPS      = 500;         // 5% bonus
    uint16  constant ORIG_FEE_BPS       = 200;         // 2% on every open
    uint16  constant COMPOUND_TIP_BPS   = 50;          // 0.5% to compound caller
    uint128 constant COMPOUND_TIP_FLOOR_ETH = 0.001 ether;
    uint128 constant MAX_LIQ_BONUS_ETH  = 0.05 ether;
    uint8   constant MAX_LOOPS          = 3;
    uint256 constant MIN_DEPOSIT_ETH    = 0.05 ether;  // 5% liq bounty = 0.0025 ETH; thin vs gas — watch liq economics
    uint256 constant MIN_DEPOSIT_TOKEN  = 10 ether;    // 10 SOUL — anti-dust/spam floor
    uint64  constant MIN_HOLD_BLOCKS    = 5;
    // ── Launch price / range ────────────────────────────────────────────
    // Pool launches at ~899,000 TOKEN per ETH so 1 ETH pairs with ~900,000 TOKEN.
    // This makes the entire 90% launch tranche active LP while 100,000 TOKEN remains as
    // insurance on the hook.
    // FULL-RANGE seed: the LP spans the entire usable tick range (V2-style x*y=k), so there
    // is NO price ceiling — the token can appreciate without the position pinning at an edge.
    // At full range a 1 ETH + ~900,000 TOKEN deposit is still balanced at LAUNCH_TICK
    // (full-range deposit ratio == spot price), so the full seed TOKEN enters the pool.
    int24   constant LAUNCH_TICK        = 137100;      // sqrtPriceX96 = 75131042090423891473974045388050 (~899K SOUL/ETH → 900K SOUL pairs ~1 ETH)
    // Effectively-full range with NO price ceiling, kept symmetric and ALL-POSITIVE around
    // LAUNCH_TICK (137100). [0, 274200] = launch ± 137100 ticks ≈ ±899,000x room each way
    // (pump and dump) — unlimited for any real market. Positive literals matter: a negative
    // TICK_LOWER (e.g. minUsableTick) sign-extends to a 32-byte PUSH at every use site and
    // breaches the EIP-170 limit. A small positive lower bound also keeps the 1 ETH + 900k
    // seed balanced (consumes ~all of both), unlike a tight upper bound which would strand ETH.
    int24   constant TICK_LOWER         = 0;           // floor at price 1 — ~899,000x growth headroom
    int24   constant TICK_UPPER         = 274200;      // LAUNCH_TICK + 137100 — symmetric room, no ceiling
    int24   constant BOUNDARY_BUFFER_TICKS = 600;
    uint24  constant ORACLE_MAX_TICK_DELTA_PER_BLOCK = 240;
    uint24  constant MAX_SPOT_ORACLE_TICK_DEVIATION  = 200;
    uint256 constant DUST_GAS_LIMIT     = 30_000;
    uint16  constant LAUNCH_TAX_BPS      = 1000;        // 10% buy+sell during launch window
    uint256 constant LAUNCH_TAX_DURATION = 5 minutes;   // window length after start()

    // ── Immutables ───────────────────────────────────────────────────────
    SOUL immutable token;
    /// @notice Recipient of the launch-window buy/sell tax (set once at construction).
    address public immutable treasury;

    // Pool key + id set in _beforeInitialize (race-proof — see §6).
    PoolKey internal poolKey;
    PoolId  public poolId;

    // ── Per-user state ───────────────────────────────────────────────────
    struct Position {
        uint128 liquidity;
        uint128 debt0;
        uint128 debt1;
        uint64  openedAt;
        uint8   loops;
    }
    struct RepayResult {
        uint128 liquidityRepaid;
        uint128 freeEth;
        uint128 freeToken;
        uint128 insuranceSpentEth;
        uint128 insuranceSpentToken;
    }
    mapping(address => Position) public positions;

    // ── Escrow ───────────────────────────────────────────────────────────
    mapping(address => uint128) public claimableEth;
    mapping(address => uint128) public claimableToken;

    // ── Global ledger ────────────────────────────────────────────────────
    uint128 public seedLiquidity;
    uint128 internal totalUserLiquidity;
    uint128 public insuranceEth;
    uint128 public insuranceToken;

    // ── Same-block lockouts ──────────────────────────────────────────────
    uint64 public lastLiquidationBlock;
    int24  public oracleTick;
    uint64 internal oracleBlock;
    /// @notice Timestamp LP went live (set in start()); launch tax applies for LAUNCH_TAX_DURATION after.
    uint64 public lpAddedAt;

    // ── Bootstrap state ──────────────────────────────────────────────────
    bool    public poolInitialized;
    bool    public started;
    address public owner;

    // ── Action discriminator ─────────────────────────────────────────────
    enum Action { OPEN, CLOSE, LIQUIDATE, REPAY, COMPOUND }

    // ── Errors ───────────────────────────────────────────────────────────
    error OnlyPoolManager();
    error OnlyOwner();
    error AlreadyInit();
    error AlreadyOpen();
    error AlreadyStarted();
    error WrongFlagBits();
    error InvalidPoolKey();
    error InitPriceOutOfRange();
    error InsufficientSeed();
    error NotStarted();
    error TooManyLoops();
    error BelowMinDeposit();
    error BlockedByLiq();
    error TooCloseToEdge();
    error MinHold();
    error NoPosition();
    error Healthy();
    error OneLiqPerBlock();
    error Unhealthy();
    error Slippage();
    error Expired();
    error OneSidedRepay();
    error OverRepay();
    error EthMismatch();
    error NothingToClaim();
    error Reentrancy();
    error CannotRepay();
    error Soulbound();
    error UnauthorizedLP();
    error SpotTooFarFromOracle();
    error AlreadySeeded();
    error NeedOneEth();
    error NotSeeded();
    error ZeroLBase();
    error RoundingExceedsInput();
    error UnknownAction();

    // ── Events ───────────────────────────────────────────────────────────
    event PositionOpened(
        address indexed user, uint8 loops, uint128 L_base, uint128 L_total,
        uint128 debt0, uint128 debt1, uint256 ethIn, uint256 tokenIn
    );
    event PositionClosed(
        address indexed user, uint128 L_total, uint128 ethOut, uint128 tokenOut,
        uint128 userEth, uint128 userToken, uint128 L_repaid
    );
    event Liquidated(
        address indexed user, address indexed liquidator,
        uint128 bonusEth, uint128 userEth, uint128 userToken
    );
    event Repaid(
        address indexed user, uint128 L_repaid,
        uint128 debt0After, uint128 debt1After, uint256 ethIn, uint256 tokenIn
    );
    event FeesCompounded(
        address indexed caller, uint128 feeEth, uint128 feeToken,
        uint128 tipEth, uint128 tipToken, uint128 L_compound
    );
    event Escrowed(address indexed user, uint128 ethAmount, uint128 tokenAmount);
    event Claimed(address indexed user, uint128 ethAmount, uint128 tokenAmount);
    event InsuranceSpent(address indexed user, uint128 ethSpent, uint128 tokenSpent, uint128 L_repaid);

    // ── Reentrancy guard (transient storage, EIP-1153) ──────────────────
    /// @dev Pre-computed: uint256(keccak256("soulbound.hook.reentrancy.slot.v1"))
    ///      Inline-assembly forbids non-literal constant references, so we inline.
    modifier nonReentrant() {
        assembly {
            // slot derived via keccak — collision risk negligible
            if tload(0x9c1f72bb13ce8c70b0ee5478ec43f6e9a04a8a3a4e9a5e9eebb3dd5b3e3e7777) {
                revert(0, 0)
            }
            tstore(0x9c1f72bb13ce8c70b0ee5478ec43f6e9a04a8a3a4e9a5e9eebb3dd5b3e3e7777, 1)
        }
        _;
        assembly {
            tstore(0x9c1f72bb13ce8c70b0ee5478ec43f6e9a04a8a3a4e9a5e9eebb3dd5b3e3e7777, 0)
        }
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert OnlyOwner();
        _;
    }

    // ── Constructor ──────────────────────────────────────────────────────
    constructor(IPoolManager pm, SOUL t, address owner_, address treasury_) BaseHook(pm) {
        token    = t;
        owner    = owner_;
        treasury = treasury_;
        // EXACT match on permission bits (not subset). Catches HookMiner false-positives.
        if (uint160(address(this)) & Hooks.ALL_HOOK_MASK != _expectedFlagBits()) {
            revert WrongFlagBits();
        }
        // BaseHook constructor already calls Hooks.validateHookPermissions — no dup.
    }

    function _expectedFlagBits() internal pure returns (uint160) {
        return uint160(
            Hooks.BEFORE_INITIALIZE_FLAG
          | Hooks.BEFORE_ADD_LIQUIDITY_FLAG
          | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG
          | Hooks.BEFORE_SWAP_FLAG
          | Hooks.AFTER_SWAP_FLAG
          | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG
          | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG
        );
    }

    // ── Hook permissions ─────────────────────────────────────────────────
    function getHookPermissions() public pure override returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize:                     true,
            afterInitialize:                      false,
            beforeAddLiquidity:                   true,
            afterAddLiquidity:                    false,
            beforeRemoveLiquidity:                true,
            afterRemoveLiquidity:                 false,
            beforeSwap:                           true,
            afterSwap:                            true,
            beforeDonate:                         false,
            afterDonate:                          false,
            beforeSwapReturnDelta:                true,
            afterSwapReturnDelta:                 true,
            afterAddLiquidityReturnDelta:         false,
            afterRemoveLiquidityReturnDelta:      false
        });
    }

    // ── Bootstrap (one-shot, renounced after start) ─────────────────────
    function seedPool(uint160 sqrtPriceX96) external payable onlyOwner {
        if (msg.value != 1 ether) revert NeedOneEth();
        if (seedLiquidity != 0) revert AlreadySeeded();

        // Idempotent initialize.
        if (!poolInitialized) {
            PoolKey memory key = PoolKey({
                currency0:   CurrencyLibrary.ADDRESS_ZERO,
                currency1:   Currency.wrap(address(token)),
                fee:         3000,
                tickSpacing: 60,
                hooks:       IHooks(address(this))
            });
            poolManager.initialize(key, sqrtPriceX96);
            // _beforeInitialize sets poolKey, poolId, poolInitialized.
        }

        // 10% insurance reserve, 90% to seed LP.
        insuranceToken = 100_000 ether;

        // Add the seed LP via unlock. user == address(this) signals bootstrap branch.
        poolManager.unlock(abi.encode(Action.OPEN, address(this), msg.value, 900_000 ether, uint8(0)));

    }

    function start() external onlyOwner {
        if (!poolInitialized || seedLiquidity == 0) revert NotSeeded();
        if (started) revert AlreadyStarted();
        started   = true;
        lpAddedAt = uint64(block.timestamp);
    }

    function renounceOwnership() external onlyOwner {
        if (!started) revert NotStarted();
        owner = address(0);
    }

    // ── v4 callbacks ─────────────────────────────────────────────────────
    function _beforeInitialize(address, PoolKey calldata key, uint160 sqrtPriceX96)
        internal override returns (bytes4)
    {
        if (poolInitialized) revert AlreadyInit();

        if (Currency.unwrap(key.currency0) != address(0))     revert InvalidPoolKey();
        if (Currency.unwrap(key.currency1) != address(token)) revert InvalidPoolKey();
        if (key.fee != 3000 || key.tickSpacing != 60)         revert InvalidPoolKey();
        if (address(key.hooks) != address(this))              revert InvalidPoolKey();

        int24 currentTick = TickMath.getTickAtSqrtPrice(sqrtPriceX96);
        if (currentTick <= LAUNCH_TICK - BOUNDARY_BUFFER_TICKS || currentTick >= LAUNCH_TICK + BOUNDARY_BUFFER_TICKS) {
            revert InitPriceOutOfRange();
        }

        poolKey         = key;
        poolId          = key.toId();
        oracleTick      = currentTick;
        oracleBlock     = uint64(block.number);
        poolInitialized = true;
        return BaseHook.beforeInitialize.selector;
    }

    function _beforeAddLiquidity(
        address sender,
        PoolKey calldata,
        ModifyLiquidityParams calldata,
        bytes calldata
    ) internal view override returns (bytes4) {
        if (sender != address(this)) revert UnauthorizedLP();
        return BaseHook.beforeAddLiquidity.selector;
    }

    function _beforeRemoveLiquidity(
        address sender,
        PoolKey calldata,
        ModifyLiquidityParams calldata,
        bytes calldata
    ) internal view override returns (bytes4) {
        if (sender != address(this)) revert UnauthorizedLP();
        return BaseHook.beforeRemoveLiquidity.selector;
    }

    function _beforeSwap(
        address sender,
        PoolKey calldata key,
        SwapParams calldata params,
        bytes calldata
    ) internal override returns (bytes4, BeforeSwapDelta, uint24) {
        if (sender == address(this)) {
            return (BaseHook.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
        }
        if (!started) revert NotStarted();
        if (block.number == lastLiquidationBlock) revert BlockedByLiq();

        // Launch buy tax: 10% of the ETH input on exact-input buys (ETH→TOKEN), to treasury.
        if (params.zeroForOne && params.amountSpecified < 0 && _inLaunchWindow()) {
            uint256 fee = uint256(-params.amountSpecified) * LAUNCH_TAX_BPS / 10_000;
            if (fee > 0) {
                poolManager.take(key.currency0, treasury, fee);
                return (BaseHook.beforeSwap.selector, toBeforeSwapDelta(int128(uint128(fee)), 0), 0);
            }
        }
        return (BaseHook.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
    }

    /// @dev True while the post-launch tax window is open.
    function _inLaunchWindow() internal view returns (bool) {
        return block.timestamp < uint256(lpAddedAt) + LAUNCH_TAX_DURATION;
    }

    function _afterSwap(
        address sender,
        PoolKey calldata key,
        SwapParams calldata params,
        BalanceDelta delta,
        bytes calldata
    ) internal override returns (bytes4, int128) {
        // Hook-owned swaps must not perturb the external oracle state.
        if (sender == address(this)) return (BaseHook.afterSwap.selector, 0);
        (, int24 spotTick) = _spotState();
        _syncOracle(spotTick);

        // Launch sell tax: 10% of the ETH the trader receives on sells (TOKEN→ETH), to treasury.
        if (!params.zeroForOne && _inLaunchWindow()) {
            int128 ethOut = delta.amount0();
            if (ethOut > 0) {
                uint128 fee = uint128(uint128(ethOut) * LAUNCH_TAX_BPS / 10_000);
                if (fee > 0) {
                    poolManager.take(key.currency0, treasury, fee);
                    return (BaseHook.afterSwap.selector, int128(fee));
                }
            }
        }
        return (BaseHook.afterSwap.selector, 0);
    }

    function _spotState() internal view returns (uint160 sqrtP, int24 tick) {
        (sqrtP, tick,,) = poolManager.getSlot0(poolId);
    }

    function _projectOracleTick(int24 spotTick) internal view returns (int24 projected) {
        projected = oracleTick;
        if (oracleBlock == 0) return spotTick;
        if (block.number <= oracleBlock) return projected;

        uint256 maxMove = (block.number - oracleBlock) * uint256(ORACLE_MAX_TICK_DELTA_PER_BLOCK);
        int256 diff = int256(spotTick) - int256(projected);
        if (diff > 0 && uint256(diff) > maxMove) {
            diff = int256(maxMove);
        } else if (diff < 0 && uint256(-diff) > maxMove) {
            diff = -int256(maxMove);
        }

        projected = int24(int256(projected) + diff);
    }

    function _syncOracle(int24 spotTick) internal returns (int24 projected) {
        projected = _projectOracleTick(spotTick);
        if (oracleBlock != uint64(block.number) || oracleTick != projected) {
            oracleTick = projected;
            oracleBlock = uint64(block.number);
        }
    }

    function _requireSpotNearOracle(int24 spotTick, int24 oracleTickNow_) internal pure {
        int256 diff = int256(spotTick) - int256(oracleTickNow_);
        uint256 absDiff = diff >= 0 ? uint256(diff) : uint256(-diff);
        if (absDiff > uint256(MAX_SPOT_ORACLE_TICK_DEVIATION)) revert SpotTooFarFromOracle();
    }

    function _liquidationEthAccounting(uint128 freeEth, uint128 userEth)
        internal
        pure
        returns (uint128 residualEth, uint128 bonus, uint128 insuranceGain)
    {
        residualEth = freeEth > userEth ? uint128(uint256(freeEth) - uint256(userEth)) : 0;
        bonus = uint128((uint256(residualEth) * LIQ_BONUS_BPS) / 10_000);
        if (bonus > MAX_LIQ_BONUS_ETH) bonus = uint128(MAX_LIQ_BONUS_ETH);
        if (bonus > residualEth)       bonus = residualEth;
        insuranceGain = residualEth >= bonus ? residualEth - bonus : 0;
    }

    // ── User entrypoints ─────────────────────────────────────────────────
    function openLeveragedPosition(
        uint256 tokenAmount,
        uint8   loops,
        uint128 minLiquidityOut,
        uint256 deadline
    ) external payable nonReentrant {
        if (block.timestamp > deadline) revert Expired();
        if (!started) revert NotStarted();
        if (loops > MAX_LOOPS) revert TooManyLoops();
        if (positions[msg.sender].liquidity != 0) revert AlreadyOpen();
        if (msg.value < MIN_DEPOSIT_ETH) revert BelowMinDeposit();
        if (tokenAmount < MIN_DEPOSIT_TOKEN) revert BelowMinDeposit();
        if (block.number == lastLiquidationBlock) revert BlockedByLiq();
        (, int24 spotTick) = _spotState();
        _requireSpotNearOracle(spotTick, _syncOracle(spotTick));

        require(token.transferFrom(msg.sender, address(this), tokenAmount), "PullToken");

        // Two-sided 2% origination fee
        uint256 ethFee   = (msg.value * ORIG_FEE_BPS) / 10_000;
        uint256 tokenFee = (tokenAmount * ORIG_FEE_BPS) / 10_000;
        uint256 tokenBurn = tokenFee / 2;
        uint256 tokenIns  = tokenFee - tokenBurn;

        insuranceEth   += uint128(ethFee);
        insuranceToken += uint128(tokenIns);
        if (tokenBurn > 0) token.burn(tokenBurn);
        uint256 ethForLP   = msg.value   - ethFee;
        uint256 tokenForLP = tokenAmount - tokenFee;

        bytes memory ret = poolManager.unlock(abi.encode(
            Action.OPEN, msg.sender, ethForLP, tokenForLP, loops
        ));
        uint128 L_total = abi.decode(ret, (uint128));
        if (L_total < minLiquidityOut) revert Slippage();

        _mint(msg.sender, RECEIPT_ID, L_total);
    }

    function closePosition(uint128 minEthOut, uint128 minTokenOut, uint256 deadline)
        external nonReentrant
    {
        if (block.timestamp > deadline) revert Expired();
        Position memory p = positions[msg.sender];
        if (p.liquidity == 0) revert NoPosition();
        if (block.number < uint256(p.openedAt) + MIN_HOLD_BLOCKS) revert MinHold();
        (, int24 spotTick) = _spotState();
        _requireSpotNearOracle(spotTick, _syncOracle(spotTick));
        // NOT gated by lastLiquidationBlock — self-rescue allowed.

        delete positions[msg.sender];
        _burn(msg.sender, RECEIPT_ID, p.liquidity);

        poolManager.unlock(abi.encode(
            Action.CLOSE, msg.sender, p, address(0), minEthOut, minTokenOut
        ));
    }

    function repay(uint256 ethAmount, uint256 tokenAmount, uint128 minLiquidityRepaid, uint256 deadline)
        external payable nonReentrant
    {
        if (block.timestamp > deadline) revert Expired();
        Position storage p = positions[msg.sender];
        if (p.liquidity == 0) revert NoPosition();
        if (block.number < uint256(p.openedAt) + MIN_HOLD_BLOCKS) revert MinHold();
        (, int24 spotTick) = _spotState();
        _requireSpotNearOracle(spotTick, _syncOracle(spotTick));
        if (msg.value != ethAmount) revert EthMismatch();
        if (ethAmount > p.debt0 || tokenAmount > p.debt1) revert OverRepay();
        if (ethAmount == 0 || tokenAmount == 0) revert OneSidedRepay();

        require(token.transferFrom(msg.sender, address(this), tokenAmount), "PullToken");

        poolManager.unlock(abi.encode(
            Action.REPAY, msg.sender, ethAmount, tokenAmount, minLiquidityRepaid
        ));
    }

    // ── Permissionless ───────────────────────────────────────────────────
    function liquidate(address user) external nonReentrant {
        Position memory p = positions[user];
        if (p.liquidity == 0) revert NoPosition();
        if (block.number < uint256(p.openedAt) + MIN_HOLD_BLOCKS) revert MinHold();
        (, int24 spotTick) = _spotState();
        _requireSpotNearOracle(spotTick, _syncOracle(spotTick));
        if (block.number <= lastLiquidationBlock) revert OneLiqPerBlock();
        if (_health(user) >= 1e18) revert Healthy();

        lastLiquidationBlock = uint64(block.number);
        delete positions[user];
        _burn(user, RECEIPT_ID, p.liquidity);

        poolManager.unlock(abi.encode(
            Action.LIQUIDATE, user, p, msg.sender, uint128(0), uint128(0)
        ));
    }

    function compoundFees() external nonReentrant {
        if (!started) revert NotStarted();
        poolManager.unlock(abi.encode(Action.COMPOUND, msg.sender));
    }

    function claim() external nonReentrant {
        uint128 ethAmt = claimableEth[msg.sender];
        uint128 tokenAmt = claimableToken[msg.sender];
        if (ethAmt == 0 && tokenAmt == 0) revert NothingToClaim();
        claimableEth[msg.sender] = 0;
        claimableToken[msg.sender] = 0;
        if (ethAmt > 0) {
            (bool ok, ) = msg.sender.call{value: ethAmt, gas: DUST_GAS_LIMIT}("");
            if (!ok) {
                claimableEth[msg.sender] = ethAmt;
                emit Escrowed(msg.sender, ethAmt, 0);
            }
        }
        if (tokenAmt > 0) {
            require(token.transfer(msg.sender, tokenAmt), "TokenClaim");
        }
        emit Claimed(msg.sender, ethAmt, tokenAmt);
    }

    // ── Soulbound — all four ERC-6909 mutators revert ───────────────────
    function transfer(address, uint256, uint256) public pure override returns (bool) {
        revert Soulbound();
    }
    function transferFrom(address, address, uint256, uint256) public pure override returns (bool) {
        revert Soulbound();
    }
    function approve(address, uint256, uint256) public pure override returns (bool) {
        revert Soulbound();
    }
    function setOperator(address, bool) public pure override returns (bool) {
        revert Soulbound();
    }

    // ── Payout — malicious-receive defense ──────────────────────────────
    function _payOrEscrow(address to, uint128 ethAmt, uint128 tokenAmt) internal {
        if (ethAmt > 0) {
            (bool ok, ) = to.call{value: ethAmt, gas: DUST_GAS_LIMIT}("");
            if (!ok) {
                claimableEth[to] += ethAmt;
                emit Escrowed(to, ethAmt, 0);
            }
        }
        if (tokenAmt > 0) {
            try token.transfer(to, tokenAmt) returns (bool sent) {
                if (!sent) {
                    claimableToken[to] += tokenAmt;
                    emit Escrowed(to, 0, tokenAmt);
                }
            } catch {
                claimableToken[to] += tokenAmt;
                emit Escrowed(to, 0, tokenAmt);
            }
        }
    }

    // ── Health factor (1e18 fixed point) ────────────────────────────────
    function _health(address user) public view returns (uint256) {
        Position memory p = positions[user];
        if (p.debt0 == 0 && p.debt1 == 0) return type(uint256).max;

        (, int24 spotTick) = _spotState();
        uint160 sqrtP = TickMath.getSqrtPriceAtTick(_projectOracleTick(spotTick));
        uint160 sqrtL = TickMath.getSqrtPriceAtTick(TICK_LOWER);
        uint160 sqrtU = TickMath.getSqrtPriceAtTick(TICK_UPPER);

        // V_LP at current price (round down — protocol favor)
        (uint256 v0, uint256 v1) = PositionMath.amountsForLiquidityRoundDown(sqrtP, sqrtL, sqrtU, p.liquidity);

        // Convert TOKEN → ETH via price = sqrtP² / 2^96
        uint256 priceX96 = FullMath.mulDiv(uint256(sqrtP), uint256(sqrtP), 1 << 96);
        if (priceX96 == 0) {
            // Degenerate: treat as max debt-side weight (unhealthy)
            return 0;
        }
        uint256 vTokenAsEth = FullMath.mulDiv(v1, 1 << 96, priceX96);          // round down
        uint256 dTokenAsEth = FullMath.mulDivRoundingUp(uint256(p.debt1), 1 << 96, priceX96); // round up

        uint256 vEth = v0 + vTokenAsEth;
        uint256 dEth = uint256(p.debt0) + dTokenAsEth;
        if (dEth == 0) return type(uint256).max;

        return FullMath.mulDiv(vEth * LIQ_LTV_BPS, 1e18, dEth * 10_000);
    }

    function _checkPriceInSafeRange(uint160 sqrtP) internal pure {
        int24 currentTick = TickMath.getTickAtSqrtPrice(sqrtP);
        if (currentTick <= TICK_LOWER + BOUNDARY_BUFFER_TICKS) revert TooCloseToEdge();
        if (currentTick >= TICK_UPPER - BOUNDARY_BUFFER_TICKS) revert TooCloseToEdge();
    }

    // ── unlockCallback dispatch ──────────────────────────────────────────
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert OnlyPoolManager();
        Action action = abi.decode(data[:32], (Action));
        if (action == Action.OPEN)      return _handleOpen(data);
        if (action == Action.CLOSE)     return _handleClose(data);
        if (action == Action.LIQUIDATE) return _handleClose(data);
        if (action == Action.REPAY)     return _handleRepay(data);
        if (action == Action.COMPOUND)  return _handleCompound(data);
        revert UnknownAction();
    }

    // ── Internal handlers ────────────────────────────────────────────────

    /// @dev Harvest swap fees accrued to the shared seed LP position into the insurance buffer
    ///      BEFORE any principal mutation. The hook keeps the seed and every user position in
    ///      ONE v4 position (owner = hook, salt = 0). Uniswap folds accrued fees into the
    ///      `callerDelta` returned by the next `modifyLiquidity` (callerDelta = principalDelta +
    ///      feesAccrued); without first clearing them, that fee-inclusive delta would be
    ///      mis-attributed as the actor's principal — leaking protocol fees into user payouts
    ///      and entry discounts (audit Finding 1). This `liquidityDelta: 0` poke realizes the
    ///      fees to the protocol and zeroes the position's fee credit, so subsequent
    ///      `modifyLiquidity` calls in the same tx return pure principal deltas.
    ///      Must NOT be called while the seed position is empty (poke reverts on zero liquidity).
    function _harvestFees() internal {
        (, BalanceDelta fees) = poolManager.modifyLiquidity(
            poolKey,
            ModifyLiquidityParams({
                tickLower:      TICK_LOWER,
                tickUpper:      TICK_UPPER,
                liquidityDelta: 0,
                salt:           SEED_SALT
            }),
            ""
        );
        uint128 f0 = uint128(int128(fees.amount0()));
        uint128 f1 = uint128(int128(fees.amount1()));
        if (f0 > 0) {
            poolManager.take(CurrencyLibrary.ADDRESS_ZERO, address(this), f0);
            insuranceEth += f0;
        }
        if (f1 > 0) {
            poolManager.take(Currency.wrap(address(token)), address(this), f1);
            insuranceToken += f1;
        }
    }

    /// @dev Settle `ethAmt` native + `tokenAmt` TOKEN owed to the pool manager after a
    ///      liquidity add. Shared by every add path so the sync/settle dance lives in one place.
    function _settleToPool(uint256 ethAmt, uint256 tokenAmt) internal {
        poolManager.sync(CurrencyLibrary.ADDRESS_ZERO);
        poolManager.settle{value: ethAmt}();
        poolManager.sync(Currency.wrap(address(token)));
        require(token.transfer(address(poolManager), tokenAmt), "Settle");
        poolManager.settle();
    }

    function _handleOpen(bytes calldata data) internal returns (bytes memory) {
        (, address user, uint256 ethIn, uint256 tokenIn, uint8 loops) =
            abi.decode(data, (Action, address, uint256, uint256, uint8));

        (uint160 sqrtP, int24 spotTick) = _spotState();
        int24 oracleTickNow_ = _syncOracle(spotTick);
        uint160 oracleSqrtP = TickMath.getSqrtPriceAtTick(oracleTickNow_);
        uint160 sqrtL = TickMath.getSqrtPriceAtTick(TICK_LOWER);
        uint160 sqrtU = TickMath.getSqrtPriceAtTick(TICK_UPPER);

        if (user != address(this)) {
            _checkPriceInSafeRange(sqrtP);
            // Sweep accrued fees to the protocol before adding principal (audit Finding 1).
            // Skipped for the bootstrap seed open, where the position is still empty.
            _harvestFees();
        }

        // 1. Add base LP
        uint128 L_base = LiquidityAmounts.getLiquidityForAmounts(sqrtP, sqrtL, sqrtU, ethIn, tokenIn);
        if (L_base == 0) revert ZeroLBase();

        (BalanceDelta delta,) = poolManager.modifyLiquidity(
            poolKey,
            ModifyLiquidityParams({
                tickLower:      TICK_LOWER,
                tickUpper:      TICK_UPPER,
                liquidityDelta: int256(uint256(L_base)),
                salt:           SEED_SALT
            }),
            ""
        );

        uint256 amt0Owed = uint256(uint128(-delta.amount0()));
        uint256 amt1Owed = uint256(uint128(-delta.amount1()));
        if (amt0Owed > ethIn || amt1Owed > tokenIn) revert RoundingExceedsInput();

        _settleToPool(amt0Owed, amt1Owed);

        // 2. Refund residual user inputs
        uint128 ethRefund   = uint128(ethIn   - amt0Owed);
        uint128 tokenRefund = uint128(tokenIn - amt1Owed);
        if (user != address(this)) {
            _payOrEscrow(user, ethRefund, tokenRefund);
        }

        // 3. Bootstrap branch
        if (user == address(this)) {
            seedLiquidity = L_base;
            return abi.encode(L_base);
        }

        // 4. Geometric leverage
        uint128 L_total = PositionMath.totalLiquidityFromBase(L_base, loops);
        uint128 L_borrowed = L_total - L_base;

        if (seedLiquidity < L_borrowed) revert InsufficientSeed();

        // 5. Snapshot debt at current price (round up)
        (uint256 debt0, uint256 debt1) = PositionMath.amountsForLiquidityRoundUp(oracleSqrtP, sqrtL, sqrtU, L_borrowed);

        // 6. Ledgers
        seedLiquidity      -= L_borrowed;
        totalUserLiquidity += L_total;
        positions[user] = Position({
            liquidity: L_total,
            debt0:     uint128(debt0),
            debt1:     uint128(debt1),
            openedAt:  uint64(block.number),
            loops:     loops
        });

        // 7. Health check
        if (_health(user) < 1e18) revert Unhealthy();

        emit PositionOpened(
            user, loops, L_base, L_total, uint128(debt0), uint128(debt1), ethIn, tokenIn
        );

        return abi.encode(L_total);
    }

    function _handleClose(bytes calldata data) internal returns (bytes memory) {
        (, address user, Position memory p, address liquidator, uint128 minEth, uint128 minToken) =
            abi.decode(data, (Action, address, Position, address, uint128, uint128));

        (uint160 sqrtP,,,) = poolManager.getSlot0(poolId);
        uint160 sqrtL = TickMath.getSqrtPriceAtTick(TICK_LOWER);
        uint160 sqrtU = TickMath.getSqrtPriceAtTick(TICK_UPPER);
        uint128 L_borrowed = PositionMath.borrowedLiquidityFromTotal(p.liquidity, p.loops);

        // Sweep accrued fees to the protocol before touching principal (audit Finding 1),
        // so the removal delta below is pure principal and not inflated by shared-LP fees.
        _harvestFees();

        // 1. Remove L_total
        (BalanceDelta delta,) = poolManager.modifyLiquidity(
            poolKey,
            ModifyLiquidityParams({
                tickLower:      TICK_LOWER,
                tickUpper:      TICK_UPPER,
                liquidityDelta: -int256(uint256(p.liquidity)),
                salt:           SEED_SALT
            }),
            ""
        );
        uint128 ethOut   = uint128(int128(delta.amount0()));
        uint128 tokenOut = uint128(int128(delta.amount1()));
        poolManager.take(CurrencyLibrary.ADDRESS_ZERO, address(this), ethOut);
        poolManager.take(Currency.wrap(address(token)), address(this), tokenOut);

        RepayResult memory repayResult = _restoreSeedWithInsurance(
            p, sqrtP, sqrtL, sqrtU, L_borrowed, ethOut, tokenOut
        );
        totalUserLiquidity -= p.liquidity;

        uint128 freeEth = repayResult.freeEth;
        uint128 freeToken = repayResult.freeToken;

        uint128 userEth   = ethOut   > p.debt0 ? uint128(uint256(ethOut)   - uint256(p.debt0)) : 0;
        uint128 userToken = tokenOut > p.debt1 ? uint128(uint256(tokenOut) - uint256(p.debt1)) : 0;

        // Reserve the user's residual ETH first; liquidator bonus is paid only from the
        // remaining post-user residual, so reserves are never tapped implicitly.
        uint128 bonus = 0;
        uint128 insGainEth;
        if (liquidator != address(0)) {
            (, bonus, insGainEth) = _liquidationEthAccounting(freeEth, userEth);
            _payOrEscrow(liquidator, bonus, 0);
        } else {
            (, , insGainEth) = _liquidationEthAccounting(freeEth, userEth);
        }

        // Insurance absorbs the post-user, post-bonus remainder.
        uint128 insGainToken = freeToken >= userToken       ? freeToken - userToken        : 0;
        insuranceEth = uint128(uint256(insuranceEth) - uint256(repayResult.insuranceSpentEth) + uint256(insGainEth));
        insuranceToken =
            uint128(uint256(insuranceToken) - uint256(repayResult.insuranceSpentToken) + uint256(insGainToken));

        // 5. Slippage check (only for self-close)
        if (liquidator == address(0)) {
            if (userEth < minEth || userToken < minToken) revert Slippage();
        }

        // 6. Pay user
        _payOrEscrow(user, userEth, userToken);

        if (liquidator == address(0)) {
            emit PositionClosed(user, p.liquidity, ethOut, tokenOut, userEth, userToken, repayResult.liquidityRepaid);
        } else {
            emit Liquidated(user, liquidator, bonus, userEth, userToken);
        }
        if (repayResult.insuranceSpentEth > 0 || repayResult.insuranceSpentToken > 0) {
            emit InsuranceSpent(
                user, repayResult.insuranceSpentEth, repayResult.insuranceSpentToken, repayResult.liquidityRepaid
            );
        }

        return "";
    }

    function _restoreSeedWithInsurance(
        Position memory p,
        uint160 sqrtP,
        uint160 sqrtL,
        uint160 sqrtU,
        uint128 L_borrowed,
        uint128 ethOut,
        uint128 tokenOut
    ) internal returns (RepayResult memory result) {
        // The position itself only owes back its debt snapshot amounts. Any output above debt
        // remains user residual; insurance can top up the debt-capped repayment capacity to
        // reduce seed shrink before losses are socialized.
        uint256 cappedEthOut = uint256(ethOut) < uint256(p.debt0) ? uint256(ethOut) : uint256(p.debt0);
        uint256 cappedTokenOut = uint256(tokenOut) < uint256(p.debt1) ? uint256(tokenOut) : uint256(p.debt1);
        uint256 ethWithInsurance = cappedEthOut + uint256(insuranceEth);
        uint256 tokenWithInsurance = cappedTokenOut + uint256(insuranceToken);

        (uint256 target0, uint256 target1) =
            PositionMath.amountsForLiquidityRoundUp(sqrtP, sqrtL, sqrtU, L_borrowed);
        uint128 L_repaid;
        if (ethWithInsurance >= target0 && tokenWithInsurance >= target1) {
            L_repaid = L_borrowed;
        } else {
            L_repaid = LiquidityAmounts.getLiquidityForAmounts(sqrtP, sqrtL, sqrtU, ethWithInsurance, tokenWithInsurance);
        }
        if (L_repaid == 0) {
            result.freeEth = ethOut;
            result.freeToken = tokenOut;
            return result;
        }

        (BalanceDelta rd,) = poolManager.modifyLiquidity(
            poolKey,
            ModifyLiquidityParams({
                tickLower:      TICK_LOWER,
                tickUpper:      TICK_UPPER,
                liquidityDelta: int256(uint256(L_repaid)),
                salt:           SEED_SALT
            }),
            ""
        );
        uint256 paid0 = uint256(uint128(-rd.amount0()));
        uint256 paid1 = uint256(uint128(-rd.amount1()));
        if (paid0 > ethWithInsurance || paid1 > tokenWithInsurance) revert CannotRepay();

        uint128 insuranceSpentEth = paid0 > cappedEthOut ? uint128(paid0 - cappedEthOut) : 0;
        uint128 insuranceSpentToken = paid1 > cappedTokenOut ? uint128(paid1 - cappedTokenOut) : 0;
        uint256 positionPaid0 = paid0 > cappedEthOut ? cappedEthOut : paid0;
        uint256 positionPaid1 = paid1 > cappedTokenOut ? cappedTokenOut : paid1;

        _settleToPool(paid0, paid1);

        seedLiquidity += L_repaid;

        result.liquidityRepaid = L_repaid;
        result.freeEth = uint128(uint256(ethOut) - positionPaid0);
        result.freeToken = uint128(uint256(tokenOut) - positionPaid1);
        result.insuranceSpentEth = insuranceSpentEth;
        result.insuranceSpentToken = insuranceSpentToken;
    }

    function _handleRepay(bytes calldata data) internal returns (bytes memory) {
        (, address user, uint256 ethIn, uint256 tokenIn, uint128 minLR) =
            abi.decode(data, (Action, address, uint256, uint256, uint128));

        (uint160 sqrtP,,,) = poolManager.getSlot0(poolId);
        uint160 sqrtL = TickMath.getSqrtPriceAtTick(TICK_LOWER);
        uint160 sqrtU = TickMath.getSqrtPriceAtTick(TICK_UPPER);

        uint128 L_repaid = LiquidityAmounts.getLiquidityForAmounts(sqrtP, sqrtL, sqrtU, ethIn, tokenIn);
        if (L_repaid == 0) revert OneSidedRepay();
        if (L_repaid < minLR) revert Slippage();

        // Sweep accrued fees to the protocol before adding principal (audit Finding 1), so the
        // settle amounts below reflect pure principal and debt is reduced by the real amount paid.
        _harvestFees();

        (BalanceDelta rd,) = poolManager.modifyLiquidity(
            poolKey,
            ModifyLiquidityParams({
                tickLower:      TICK_LOWER,
                tickUpper:      TICK_UPPER,
                liquidityDelta: int256(uint256(L_repaid)),
                salt:           SEED_SALT
            }),
            ""
        );
        uint256 paid0 = uint256(uint128(-rd.amount0()));
        uint256 paid1 = uint256(uint128(-rd.amount1()));

        _settleToPool(paid0, paid1);

        seedLiquidity += L_repaid;

        Position storage p = positions[user];
        // paid0/paid1 ≤ debt by construction (L_repaid derived from ethIn/tokenIn ≤ debt)
        p.debt0 -= uint128(paid0);
        p.debt1 -= uint128(paid1);

        // Refund residual
        uint128 ethRefund   = uint128(ethIn   - paid0);
        uint128 tokenRefund = uint128(tokenIn - paid1);
        _payOrEscrow(user, ethRefund, tokenRefund);

        emit Repaid(user, L_repaid, p.debt0, p.debt1, ethIn, tokenIn);

        return "";
    }

    function _handleCompound(bytes calldata data) internal returns (bytes memory) {
        (, address caller) = abi.decode(data, (Action, address));

        // 1. Poke seed position to harvest fees
        (BalanceDelta fees,) = poolManager.modifyLiquidity(
            poolKey,
            ModifyLiquidityParams({
                tickLower:      TICK_LOWER,
                tickUpper:      TICK_UPPER,
                liquidityDelta: 0,
                salt:           SEED_SALT
            }),
            ""
        );
        uint128 feeEth   = uint128(int128(fees.amount0()));
        uint128 feeToken = uint128(int128(fees.amount1()));
        if (feeEth == 0 && feeToken == 0) return "";

        poolManager.take(CurrencyLibrary.ADDRESS_ZERO, address(this), feeEth);
        poolManager.take(Currency.wrap(address(token)), address(this), feeToken);

        // 2. Caller tip
        uint128 tipEth   = uint128((uint256(feeEth)   * COMPOUND_TIP_BPS) / 10_000);
        uint128 tipToken = uint128((uint256(feeToken) * COMPOUND_TIP_BPS) / 10_000);
        if (tipEth < COMPOUND_TIP_FLOOR_ETH && feeEth > COMPOUND_TIP_FLOOR_ETH) {
            tipEth = COMPOUND_TIP_FLOOR_ETH;
        }
        if (tipEth > feeEth)     tipEth   = feeEth;
        if (tipToken > feeToken) tipToken = feeToken;
        feeEth   -= tipEth;
        feeToken -= tipToken;
        _payOrEscrow(caller, tipEth, tipToken);
        if (feeEth == 0 && feeToken == 0) {
            emit FeesCompounded(caller, 0, 0, tipEth, tipToken, 0);
            return "";
        }

        // 3. Re-add as seed LP
        (uint160 sqrtP,,,) = poolManager.getSlot0(poolId);
        uint160 sqrtL = TickMath.getSqrtPriceAtTick(TICK_LOWER);
        uint160 sqrtU = TickMath.getSqrtPriceAtTick(TICK_UPPER);

        uint128 L_compound = LiquidityAmounts.getLiquidityForAmounts(sqrtP, sqrtL, sqrtU, feeEth, feeToken);
        if (L_compound == 0) {
            insuranceEth   += feeEth;
            insuranceToken += feeToken;
            emit FeesCompounded(caller, feeEth, feeToken, tipEth, tipToken, 0);
            return "";
        }

        (BalanceDelta rd,) = poolManager.modifyLiquidity(
            poolKey,
            ModifyLiquidityParams({
                tickLower:      TICK_LOWER,
                tickUpper:      TICK_UPPER,
                liquidityDelta: int256(uint256(L_compound)),
                salt:           SEED_SALT
            }),
            ""
        );
        uint256 paid0 = uint256(uint128(-rd.amount0()));
        uint256 paid1 = uint256(uint128(-rd.amount1()));

        _settleToPool(paid0, paid1);

        seedLiquidity += L_compound;

        // Residual to insurance
        insuranceEth   += uint128(uint256(feeEth)   - paid0);
        insuranceToken += uint128(uint256(feeToken) - paid1);

        emit FeesCompounded(caller, feeEth, feeToken, tipEth, tipToken, L_compound);

        return "";
    }

    // ── Native ETH inbound ──────────────────────────────────────────────
    receive() external payable {}
}
