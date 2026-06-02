![SOULBOUND](./images/banner.png)

# SOULBOUND

> recursive-leverage soulbound LP, one immutable Uniswap v4 hook,
> one fixed-supply ERC-20 minted at deploy and never again.
>
> the contract is the agreement. ownership is the zero address.
> the rules you read here are the rules forever.

---

**verified deployments — Ethereum mainnet, chain id 1**

| component | address |
|---|---|
| SOUL token (ERC-20) | [`0xa537c034cD16F8eeBEfD0d2b16D523Bb4feBE4b7`](https://etherscan.io/address/0xa537c034cD16F8eeBEfD0d2b16D523Bb4feBE4b7) |
| Soulbound leverage hook (Uniswap v4) | [`0x5B845eD470F82a38E63F73e5dDf251C09b406aCc`](https://etherscan.io/address/0x5B845eD470F82a38E63F73e5dDf251C09b406aCc) |
| Uniswap v4 PoolManager | [`0x000000000004444c5dc75cB358380D2e3dE08A90`](https://etherscan.io/address/0x000000000004444c5dc75cB358380D2e3dE08A90) |
| Pool id | `0x9ea25dd96e9886685e90fa03ba3c5cbcd10ffd99351c9b5c4f30aa966d2ac031` |
| Hook owner | `0x0000000000000000000000000000000000000000` — renounced, immutable |

**links**

- site: [soulbound.zip](https://soulbound.zip)
- twitter (project): [@soulboundzip](https://x.com/soulboundzip)
- twitter (author): [@iamdanielwss](https://x.com/iamdanielwss)
- dexscreener: [pool view](https://dexscreener.com/ethereum/0xa537c034cD16F8eeBEfD0d2b16D523Bb4feBE4b7)

---

## table of contents

1. [TL;DR](#tldr)
2. [the SOUL token](#the-soul-token-plain-words)
3. [the hook](#the-soulboundleveragehook-technical-spec)
   - [architecture](#architecture)
   - [constants](#constants)
   - [lifecycle](#lifecycle)
   - [data structures](#data-structures)
   - [recursive leverage math](#recursive-leverage-math)
   - [health factor](#health-factor)
4. [user entrypoints — step by step](#user-entrypoints--step-by-step)
   - [openLeveragedPosition](#openleveragedpositiontokenamount-loops-minliquidityout-deadline)
   - [closePosition](#closepositionminethout-mintokenout-deadline)
   - [repay](#repayethamount-tokenamount-minliquidityrepaid-deadline)
   - [liquidate](#liquidateuser)
   - [compoundFees](#compoundfees)
   - [claim](#claim)
5. [soulbound receipts (ERC-6909)](#soulbound-receipts-erc-6909)
6. [anti-MEV system](#anti-mev-system)
7. [insurance pool](#insurance-pool)
8. [errors](#errors)
9. [events](#events)
10. [the dApp](#the-dapp)
11. [the philosophy](#the-philosophy)

---

## TL;DR

**SOULBOUND is one Uniswap v4 hook.** that single contract owns the LP for the SOUL token pair, lets users open recursively leveraged positions on top of that LP, and mints them an ERC-6909 receipt that physically cannot be transferred.

every behavior the system exposes — leverage, debt, liquidation, fees, oracle, compounding — lives inside that contract. there is no external lending market, no external oracle, no external strategist, no DAO, no admin key.

the owner address is `0x0`. there is nothing left to govern.

---

## the SOUL token (plain words)

SOUL is the ERC-20 token at the center of the soulbound market. it is intentionally simple.

**what it is**

- name: `SOULBOUND`, symbol: `SOUL`, 18 decimals
- fixed supply: **1,000,000 SOUL**, minted once in the constructor to the hook address. there is no mint function and no owner. nobody can issue more.
- standard OpenZeppelin **ERC-20 + Permit + Burnable**. holders can sign permits offchain (gasless approvals) and burn their own tokens

**the only non-standard feature: 5-minute max-wallet at launch**

for the first 5 minutes after the hook calls `start()`, the token enforces a **1% of supply max wallet on buys**. this means during the launch window, no single wallet can be pushed above 10,000 SOUL by a swap out of the pool. it is a sniper-resistance measure.

three things to know about the cap:

1. it only applies to **buys** (transfers leaving the pool). sells, claims from the hook, and wallet-to-wallet transfers are never capped.
2. the **hook itself is exempt** (it has to receive 100% of the seed mint and the entire supply at deploy).
3. **it self-disables permanently after 5 minutes**. a single boolean flips to true the first time anyone transfers after the window closes, and from that block onward the `_update` override is a pure no-op. no gas overhead, no ongoing influence.

after those 5 minutes, SOUL is a fully boring ERC-20. no fees on transfer, no blocklist, no pause, no owner-controlled anything.

**why it is built this way**

the token is the simplest possible primitive that lets the hook do everything else. all the complexity lives in the hook. the token just needs to exist, be transferable, and protect itself from a 1-block snipe on the first day.

---

## the SoulboundLeverageHook (technical spec)

### architecture

the hook is a single Solidity contract (`SoulboundLeverageHook.sol`, ~1,000 lines) that inherits from three things:

- **`BaseHook`** (uniswap-hooks) — the v4 hook callback surface
- **`ERC6909`** (solmate) — the position-receipt token, with all four mutators overridden to revert
- **`IUnlockCallback`** (v4-core) — the recipient of `poolManager.unlock()` flash-accounting calls

the hook is **the LP**. it holds a single Uniswap v4 position keyed `(tickLower=0, tickUpper=274200, salt=bytes32(0))`. the seed (deploy-time) liquidity and every leveraged user's liquidity all live inside that one position. internal accounting splits the L value across `seedLiquidity`, `totalUserLiquidity`, and per-user `positions[user].liquidity`.

every user-facing action flows through the same atomic pattern:

```
user call
  │
  ├── input validation (deadline, started, min deposits, no existing position, etc.)
  ├── _syncOracle(spotTick)            ← ratelimit oracle toward current spot
  ├── _requireSpotNearOracle(...)      ← refuse if gap > 200 ticks
  ├── transferFrom user inputs (if any)
  ├── compute + book accounting (fees, burns, debt snapshots)
  │
  ▼
poolManager.unlock(abi.encode(Action.{OPEN|CLOSE|...}, ...))
  │
  ▼
unlockCallback(bytes data)              ← only callable by poolManager
  │
  ├── decode Action discriminator
  ├── dispatch to _handleOpen / _handleClose / _handleRepay / _handleCompound
  │
  ▼
inside callback:
  ├── _harvestFees()                   ← realize accrued v4 fees first
  ├── modifyLiquidity(+/- L)           ← actual LP add/remove
  ├── take(currency, hook, amount)     ← pull funds out of pool
  ├── _settleToPool(eth, token)        ← push funds into pool
  ├── _payOrEscrow(user, eth, token)   ← refund user (call w/ gas limit, escrow on fail)
  ├── update state (positions, seed, insurance, ledgers)
  └── emit event
```

flash-accounting via `unlock` lets the hook compose multiple pool operations atomically — sweep fees, remove L, settle debts, refund user — all in one tx, without ever holding a credit-style relationship with the PoolManager between blocks.

### constants

all values are immutable. zero of them can be changed after deploy.

| constant | value | role |
|---|---|---|
| `MAX_LOOPS` | `3` | recursive leverage cap (theoretical max ≈ 2.53x at LTV 70%) |
| `LOOP_LTV_BPS` | `7000` (70%) | per-loop borrow ratio |
| `LIQ_LTV_BPS` | `8000` (80%) | health factor threshold |
| `LIQ_BONUS_BPS` | `500` (5%) | liquidator bounty, capped at 0.05 ETH |
| `ORIG_FEE_BPS` | `200` (2%) | origination fee, two-sided |
| `COMPOUND_TIP_BPS` | `50` (0.5%) | tip for whoever calls `compoundFees()` |
| `COMPOUND_TIP_FLOOR_ETH` | `0.001` | minimum tip even on small fees |
| `MAX_LIQ_BONUS_ETH` | `0.05` | absolute cap on liquidator bounty per liquidation |
| `MIN_DEPOSIT_ETH` | `0.05` | dust floor, ETH side |
| `MIN_DEPOSIT_TOKEN` | `10` | dust floor, SOUL side |
| `MIN_HOLD_BLOCKS` | `5` (≈60s) | anti-flash-loan close lock |
| `RECEIPT_ID` | `1` | ERC-6909 token id used for every receipt |
| `LAUNCH_TICK` | `137100` | seed price (~899k SOUL/ETH) |
| `TICK_LOWER` | `0` | position lower bound (price = 1, no real floor) |
| `TICK_UPPER` | `274200` | position upper bound (no real ceiling, ≈899,000x headroom each way) |
| `BOUNDARY_BUFFER_TICKS` | `600` | refuse opens within this many ticks of either bound |
| `ORACLE_MAX_TICK_DELTA_PER_BLOCK` | `240` | rate-limit for oracle sync |
| `MAX_SPOT_ORACLE_TICK_DEVIATION` | `200` (≈2%) | anti-MEV gate threshold |
| `DUST_GAS_LIMIT` | `30,000` | gas allowance for outbound ETH transfers (anti-receive-abuse) |
| `SEED_SALT` | `bytes32(0)` | v4 position salt — every L in the hook lives in this one position |

### lifecycle

the hook is a one-shot machine. it goes through three states and then runs forever.

```
[ deploy ]
    │  constructor(IPoolManager, SOUL, owner).
    │  exact hook-permission bit check via address mining: the deployed
    │  address MUST have the exact set of permission flag bits in its
    │  low bits, or constructor reverts WrongFlagBits.
    ▼
[ seed ]
    │  owner calls seedPool(sqrtPriceX96) with exactly 1 ETH.
    │  hook initializes the v4 pool (_beforeInitialize sets poolKey, poolId,
    │  poolInitialized, oracleTick, oracleBlock).
    │  insuranceToken := 100,000 SOUL reserved up front.
    │  hook unlocks and adds 1 ETH + 900,000 SOUL as the seed LP at
    │  LAUNCH_TICK. seedLiquidity := L_base of that open.
    ▼
[ start ]
    │  owner calls start(). started := true, lpAddedAt := block.timestamp.
    │  user entrypoints unlock.
    ▼
[ renounce ]
    │  owner calls renounceOwnership(). owner := 0x0.
    │  seedPool, start, renounceOwnership are now permanently unreachable.
    ▼
[ forever ]
```

after `renounceOwnership()`, the contract has zero admin surface. there is no way to pause, upgrade, change parameters, drain reserves, or modify anyone's position outside the documented public entrypoints.

### data structures

```solidity
struct Position {
    uint128 liquidity;   // L_total — what the receipt represents
    uint128 debt0;       // ETH owed to the seed at oracle snapshot
    uint128 debt1;       // SOUL owed to the seed at oracle snapshot
    uint64  openedAt;    // block.number at open time
    uint8   loops;       // 0..3
}

mapping(address => Position) public positions;        // one position per address
mapping(address => uint128)  public claimableEth;     // escrow on send-failure
mapping(address => uint128)  public claimableToken;

uint128 public  seedLiquidity;        // hook-owned L (shrinks on open, recovers on close/compound)
uint128 public  totalUserLiquidity;   // sum of all user L
uint128 public  insuranceEth;         // ETH side of insurance reserve
uint128 public  insuranceToken;       // SOUL side of insurance reserve

uint64  public  lastLiquidationBlock; // same-block liquidation lockout
int24   public  oracleTick;           // ratelimited oracle
uint64  internal oracleBlock;         // block of last oracle update
uint64  public  lpAddedAt;            // start() timestamp
```

### recursive leverage math

the leverage is geometric. given a base liquidity `L_base` and a `loops` count `n`, the hook builds:

```
L_total(L_base, n) = L_base × Σ (r^i) for i = 0..n      where r = LOOP_LTV_BPS / 10_000 = 0.7
```

| loops | leverage multiplier |
|---|---|
| 0 | 1.00x |
| 1 | 1.70x |
| 2 | 2.19x |
| 3 | 2.53x |

the borrowed slice `L_borrowed = L_total - L_base` is **taken from `seedLiquidity`**. the protocol does not need to source liquidity externally — it lends to itself, against its own LP. the seed shrinks while positions are open, recovers when they close, and grows when fees are compounded.

debt is **snapshotted at the oracle price** at open time, not spot. this is what makes `SpotTooFarFromOracle` necessary: if the oracle is stale and you open at spot, the rate-limited oracle could shift later and force liquidation on a position that was healthy at the trade.

### health factor

`_health(user)` returns a uint256 with 18-decimal fixed point. liquidatable when below `1e18`. computed as:

```
   V_LP_eth = amount0_at_spot(L_total) + amount1_at_spot(L_total) / oracle_price
   D_eth    = debt0                    + debt1                    / oracle_price
   HF       = (V_LP_eth × LIQ_LTV_BPS) / (D_eth × 10_000)
```

rounding is asymmetric (protocol-favored): position value rounds down, debt rounds up. degenerate states (zero price) return `HF = 0`. a position with no debt at all returns `type(uint256).max`.

opens revert with `Unhealthy()` if the resulting position would be already liquidatable.

---

## user entrypoints — step by step

six public functions. all enforce reentrancy via transient-storage (EIP-1153). every state-mutating call validates oracle health before proceeding.

### `openLeveragedPosition(tokenAmount, loops, minLiquidityOut, deadline)`

**purpose:** open a fresh leveraged LP position. caller deposits ETH (`msg.value`) + SOUL (`tokenAmount`), gets a soulbound ERC-6909 receipt back representing the recursively-leveraged L total.

**preconditions enforced before the unlock call:**

```solidity
if (block.timestamp > deadline) revert Expired();
if (!started) revert NotStarted();
if (loops > MAX_LOOPS) revert TooManyLoops();
if (positions[msg.sender].liquidity != 0) revert AlreadyOpen();    // one per address
if (msg.value < MIN_DEPOSIT_ETH) revert BelowMinDeposit();
if (tokenAmount < MIN_DEPOSIT_TOKEN) revert BelowMinDeposit();
if (block.number == lastLiquidationBlock) revert BlockedByLiq();
_requireSpotNearOracle(spotTick, _syncOracle(spotTick));            // |spot - oracle| ≤ 200
```

**fee accounting (before unlock):**

```solidity
token.transferFrom(msg.sender, address(this), tokenAmount);
uint256 ethFee   = msg.value   * 200 / 10_000;     // 2%
uint256 tokenFee = tokenAmount * 200 / 10_000;     // 2%
uint256 tokenBurn = tokenFee / 2;                  // half the SOUL fee → burned
uint256 tokenIns  = tokenFee - tokenBurn;          // other half → insurance

insuranceEth   += uint128(ethFee);                 // all of the ETH fee → insurance
insuranceToken += uint128(tokenIns);
if (tokenBurn > 0) token.burn(tokenBurn);          // permanent supply reduction
```

**inside the unlock callback (`_handleOpen`):**

1. read spot price + tick from `poolManager.getSlot0(poolId)`
2. sync oracle, compute `oracleSqrtP`
3. `_checkPriceInSafeRange(spotTick)` — refuse if tick is within `BOUNDARY_BUFFER_TICKS` of either tick bound
4. `_harvestFees()` — poke the seed position with `liquidityDelta = 0` to realize accrued v4 swap fees into `insuranceEth` / `insuranceToken` before touching principal. without this, the next `modifyLiquidity` would mis-attribute accumulated fees as the new opener's principal (Audit Finding 1)
5. compute `L_base = LiquidityAmounts.getLiquidityForAmounts(spotSqrtP, sqrtL, sqrtU, ethForLP, tokenForLP)`. revert `ZeroLBase` if 0
6. call `poolManager.modifyLiquidity` with `liquidityDelta = +L_base`. receive `BalanceDelta` showing what the pool needs from the hook
7. `_settleToPool(ethOwed, tokenOwed)` — sync each currency, push the owed amounts (ETH via `settle{value:}`, SOUL via `token.transfer + settle`)
8. refund any rounding residuals to the user via `_payOrEscrow` (low-gas `call` with escrow fallback)
9. compute `L_total = PositionMath.totalLiquidityFromBase(L_base, loops)` — the geometric series above
10. `L_borrowed = L_total - L_base`. revert `InsufficientSeed` if `seedLiquidity < L_borrowed`
11. snapshot debt at oracle price: `(debt0, debt1) = PositionMath.amountsForLiquidityRoundUp(oracleSqrtP, sqrtL, sqrtU, L_borrowed)`. rounding up protects the protocol
12. update ledgers: `seedLiquidity -= L_borrowed; totalUserLiquidity += L_total`
13. write `positions[user] = Position{ liquidity: L_total, debt0, debt1, openedAt: block.number, loops }`
14. `_health(user)` must be `≥ 1e18` (revert `Unhealthy` otherwise — defense against opening immediately-liquidatable positions due to oracle/spot edge cases)
15. emit `PositionOpened`
16. return `L_total` to the outer call

**outer call resumes:**

```solidity
if (L_total < minLiquidityOut) revert Slippage();
_mint(msg.sender, RECEIPT_ID, L_total);              // ERC-6909 mint
```

the receipt is soulbound — see [soulbound receipts](#soulbound-receipts-erc-6909).

**what changed in state after a successful open:**

- `positions[user]`: written with full struct
- `seedLiquidity`: decreased by `L_borrowed`
- `totalUserLiquidity`: increased by `L_total`
- `insuranceEth`: increased by 2% of `msg.value`
- `insuranceToken`: increased by 1% of `tokenAmount`
- `totalSupply(SOUL)`: decreased by 1% of `tokenAmount`
- user balance of receipt id 1: `+L_total`

---

### `closePosition(minEthOut, minTokenOut, deadline)`

**purpose:** exit the caller's open position. remove `L_total` from the LP, repay the borrowed slice back to the seed (with insurance assist if the unwound LP doesn't fully cover the debt snapshot), refund the user their residual.

**preconditions:**

```solidity
if (block.timestamp > deadline) revert Expired();
Position memory p = positions[msg.sender];
if (p.liquidity == 0) revert NoPosition();
if (block.number < uint256(p.openedAt) + MIN_HOLD_BLOCKS) revert MinHold();
_requireSpotNearOracle(spotTick, _syncOracle(spotTick));
// NOT gated by lastLiquidationBlock — self-rescue is always allowed
```

**before unlock:**

```solidity
delete positions[msg.sender];                        // wipe position record
_burn(msg.sender, RECEIPT_ID, p.liquidity);          // burn receipt
```

note: the position is wiped before the unlock. if the inner call were to revert, the entire tx reverts and the storage rolls back. this ordering means the position never exists in a partially-closed state.

**inside the unlock callback (`_handleClose`):**

1. read spot + sqrtL + sqrtU
2. compute `L_borrowed = PositionMath.borrowedLiquidityFromTotal(L_total, loops)` (inverse of the open formula)
3. `_harvestFees()` first — same reason as open
4. `poolManager.modifyLiquidity(liquidityDelta = -L_total)` — receive `BalanceDelta` of what the pool owes the hook
5. `poolManager.take(ETH, hook, ethOut)` and `poolManager.take(SOUL, hook, tokenOut)` — pull funds out
6. call `_restoreSeedWithInsurance(p, sqrtP, sqrtL, sqrtU, L_borrowed, ethOut, tokenOut)`:
   - cap each side of the unwound output to the debt snapshot (`cappedEthOut = min(ethOut, debt0)`, same for token)
   - add insurance reserves: `ethWithInsurance = cappedEthOut + insuranceEth`, same for token
   - try to repay the full `L_borrowed`: if `ethWithInsurance ≥ target0 && tokenWithInsurance ≥ target1`, repay full
   - otherwise, repay only what we can: `L_repaid = LiquidityAmounts.getLiquidityForAmounts(... ethWithInsurance, tokenWithInsurance)`
   - if `L_repaid == 0`, abort (everything stays as user residual)
   - else: `poolManager.modifyLiquidity(+L_repaid)`, settle the owed amounts to the pool
   - compute `insuranceSpentEth = paid0 - cappedEthOut` (if positive), same for token
   - update `seedLiquidity += L_repaid`
   - return `{liquidityRepaid, freeEth = ethOut - positionPaid0, freeToken = ethOut - positionPaid1, insuranceSpentEth, insuranceSpentToken}`
7. `totalUserLiquidity -= L_total`
8. compute user-facing residuals:
   - `userEth = max(0, ethOut - debt0)`
   - `userToken = max(0, tokenOut - debt1)`
9. compute insurance deltas:
   - on a self-close (no liquidator), no bonus is paid: `insGainEth = freeEth - userEth`
   - `insGainToken = freeToken - userToken`
10. apply: `insuranceEth = insuranceEth - insuranceSpentEth + insGainEth`. same for token
11. slippage check (self-close only): revert `Slippage` if `userEth < minEthOut || userToken < minTokenOut`
12. `_payOrEscrow(user, userEth, userToken)`
13. emit `PositionClosed`. if insurance was tapped, also emit `InsuranceSpent`

**what changed:**

- `positions[user]`: deleted
- user balance of receipt id 1: zeroed
- `seedLiquidity`: increased by `L_repaid` (typically equals `L_borrowed`)
- `totalUserLiquidity`: decreased by `L_total`
- `insuranceEth/Token`: adjusted (may shrink if seed needed top-up, may grow if user's unwound LP exceeded debt)
- user receives `userEth` + `userToken` (or escrow credit if direct send failed)

---

### `repay(ethAmount, tokenAmount, minLiquidityRepaid, deadline)`

**purpose:** partial debt repayment. converts the caller's inputs into LP, gives it to the seed, decreases the position's debt accordingly. lets users de-risk without closing.

**preconditions:**

```solidity
if (block.timestamp > deadline) revert Expired();
Position storage p = positions[msg.sender];
if (p.liquidity == 0) revert NoPosition();
if (block.number < uint256(p.openedAt) + MIN_HOLD_BLOCKS) revert MinHold();
_requireSpotNearOracle(spotTick, _syncOracle(spotTick));
if (msg.value != ethAmount) revert EthMismatch();                  // exact match required
if (ethAmount > p.debt0 || tokenAmount > p.debt1) revert OverRepay();
if (ethAmount == 0 || tokenAmount == 0) revert OneSidedRepay();    // both sides required
token.transferFrom(msg.sender, address(this), tokenAmount);
```

**inside the unlock callback (`_handleRepay`):**

1. read spot + sqrtL + sqrtU
2. compute `L_repaid = LiquidityAmounts.getLiquidityForAmounts(spotSqrtP, sqrtL, sqrtU, ethIn, tokenIn)`
3. revert `OneSidedRepay` if `L_repaid == 0` (one side dominated, no LP creatable)
4. revert `Slippage` if `L_repaid < minLR`
5. `_harvestFees()` — sweep accrued fees into insurance before adding principal
6. `poolManager.modifyLiquidity(+L_repaid)` → get the amounts actually consumed (`paid0`, `paid1`)
7. `_settleToPool(paid0, paid1)`
8. `seedLiquidity += L_repaid`
9. decrement position debt: `p.debt0 -= paid0; p.debt1 -= paid1`
10. refund rounding residuals: `_payOrEscrow(user, ethIn - paid0, tokenIn - paid1)`
11. emit `Repaid`

note: the position struct is updated via `storage` (not copied), so debt mutations persist.

**what changed:**

- `positions[user].debt0/1`: decreased by the actually-paid amounts (≤ inputs)
- `seedLiquidity`: increased by `L_repaid`
- insurance: increased by any accrued v4 fees swept during `_harvestFees`
- user receives any rounding residuals

---

### `liquidate(user)`

**purpose:** permissionless cleanup of an unhealthy position. anyone can call. the caller is paid a 5% bonus (capped at 0.05 ETH) from the user's residual.

**preconditions:**

```solidity
Position memory p = positions[user];
if (p.liquidity == 0) revert NoPosition();
if (block.number < uint256(p.openedAt) + MIN_HOLD_BLOCKS) revert MinHold();
_requireSpotNearOracle(spotTick, _syncOracle(spotTick));
if (block.number <= lastLiquidationBlock) revert OneLiqPerBlock();  // anti-cascade
if (_health(user) >= 1e18) revert Healthy();                         // refuses if healthy

lastLiquidationBlock = uint64(block.number);                         // arm same-block lockout
delete positions[user];
_burn(user, RECEIPT_ID, p.liquidity);
```

**inside the unlock callback (same `_handleClose` as a self-close):**

1. exactly the same flow as `closePosition`, with `liquidator = msg.sender` passed through
2. one extra step in the residual phase: after the user residual is calculated, compute the liquidator bonus:

```solidity
// _liquidationEthAccounting:
residualEth   = freeEth > userEth ? freeEth - userEth : 0;
bonus         = residualEth × 500 / 10_000;       // 5% of post-user residual
if (bonus > MAX_LIQ_BONUS_ETH) bonus = MAX_LIQ_BONUS_ETH;   // cap 0.05 ETH
if (bonus > residualEth)       bonus = residualEth;
insuranceGain = residualEth - bonus;
```

3. `_payOrEscrow(liquidator, bonus, 0)` — pay liquidator
4. user residual paid as normal
5. emit `Liquidated`

**key invariants:**

- the bonus is taken from the **post-user residual only**. insurance reserves are NEVER tapped to pay liquidators
- the user still receives their residual; liquidation is not a confiscation, it's a forced unwind with a bounty to the unwinder
- only one liquidation can happen per block (the `lastLiquidationBlock` lockout also blocks opens in the next operation)

---

### `compoundFees()`

**purpose:** harvest accrued v4 swap fees into the seed LP. permissionless. pays a tip to the caller.

**preconditions:**

```solidity
if (!started) revert NotStarted();
// No reentrancy or oracle gate — this is just a fee sweep
```

**inside the unlock callback (`_handleCompound`):**

1. poke the seed position with `modifyLiquidity(liquidityDelta = 0)`. the returned `BalanceDelta` contains the accrued fees (v4 folds fees into `modifyLiquidity` deltas)
2. `feeEth = delta.amount0()`, `feeToken = delta.amount1()`. if both zero, return immediately (no-op)
3. `take` both currencies out of the pool
4. compute tip:

```solidity
tipEth   = feeEth   × 50 / 10_000;     // 0.5%
tipToken = feeToken × 50 / 10_000;
// Floor: if percentage is small but there's enough fee, bump tipEth to the floor
if (tipEth < COMPOUND_TIP_FLOOR_ETH && feeEth > COMPOUND_TIP_FLOOR_ETH) {
    tipEth = COMPOUND_TIP_FLOOR_ETH;
}
if (tipEth > feeEth)     tipEth   = feeEth;
if (tipToken > feeToken) tipToken = feeToken;
feeEth   -= tipEth;
feeToken -= tipToken;
```

5. `_payOrEscrow(caller, tipEth, tipToken)`
6. compute `L_compound = LiquidityAmounts.getLiquidityForAmounts(spotSqrtP, sqrtL, sqrtU, feeEth, feeToken)`
7. if `L_compound == 0` (fees too one-sided to form LP), send the residual to insurance and return
8. else: `modifyLiquidity(+L_compound)`, settle the consumed amounts to the pool, `seedLiquidity += L_compound`
9. any rounding residual is added to insurance
10. emit `FeesCompounded`

**what changed:**

- caller receives a tip in ETH + SOUL
- `seedLiquidity` increased
- `insuranceEth/Token` increased by any sub-L_compound dust
- `oracleTick` updates (because `modifyLiquidity` triggers afterSwap-style callbacks)

**why it matters:** calling `compoundFees` updates `oracleTick` via the inherent pool operation, even when the gap between spot and oracle is huge. this is the one-click "unstick" path the dApp surfaces when `SpotTooFarFromOracle` is blocking opens.

---

### `claim()`

**purpose:** sweep any escrowed payouts. if a previous `_payOrEscrow` couldn't send ETH (recipient was a contract with a heavy `receive`) or the token transfer failed, the amounts are credited to `claimableEth` / `claimableToken`. this function withdraws them.

```solidity
uint128 ethAmt   = claimableEth[msg.sender];
uint128 tokenAmt = claimableToken[msg.sender];
if (ethAmt == 0 && tokenAmt == 0) revert NothingToClaim();
claimableEth[msg.sender]   = 0;
claimableToken[msg.sender] = 0;
if (ethAmt > 0) {
    (bool ok, ) = msg.sender.call{value: ethAmt, gas: DUST_GAS_LIMIT}("");
    if (!ok) {
        claimableEth[msg.sender] = ethAmt;
        emit Escrowed(msg.sender, ethAmt, 0);
    }
}
if (tokenAmt > 0) require(token.transfer(msg.sender, tokenAmt), "TokenClaim");
emit Claimed(msg.sender, ethAmt, tokenAmt);
```

ETH is sent with a 30k gas limit (`DUST_GAS_LIMIT`) so the recipient can't grief the call with a heavy receive function. on send failure, the escrow is re-armed and the user can call again from a different address pattern (e.g., from an EOA proxy).

---

## soulbound receipts (ERC-6909)

every open mints `L_total` units of token id `1` to the user. the receipt is an ERC-6909 multi-token, except all four mutators are physically blocked:

```solidity
function transfer(address, uint256, uint256) public pure override returns (bool) {
    revert Soulbound();
}
function transferFrom(...) public pure override returns (bool) { revert Soulbound(); }
function approve(...) public pure override returns (bool)      { revert Soulbound(); }
function setOperator(...) public pure override returns (bool)  { revert Soulbound(); }
```

the receipt cannot be sold, repackaged, wrapped, or moved to a different wallet. it is not collateralizable on any external lending market. there is no secondary market for soulbound LP positions because the contract refuses to allow one.

this is the point. the soulbinding is enforced at the bytecode level, not the UX level. no future "v2" can change it because there is no owner to deploy a v2.

---

## anti-MEV system

four independent gates protect the protocol from manipulation.

**1. rate-limited oracle**

the hook maintains an `oracleTick` that updates inside `afterSwap`. it can move at most `ORACLE_MAX_TICK_DELTA_PER_BLOCK = 240` ticks per block elapsed. spot can move faster (any tx can move it), but the oracle catches up gradually.

```solidity
function _projectOracleTick(int24 spotTick) internal view returns (int24 projected) {
    projected = oracleTick;
    if (oracleBlock == 0) return spotTick;
    if (block.number <= oracleBlock) return projected;
    uint256 maxMove = (block.number - oracleBlock) * ORACLE_MAX_TICK_DELTA_PER_BLOCK;
    int256 diff = int256(spotTick) - int256(projected);
    if (diff > 0 && uint256(diff) > maxMove) diff = int256(maxMove);
    else if (diff < 0 && uint256(-diff) > maxMove) diff = -int256(maxMove);
    projected = int24(int256(projected) + diff);
}
```

**2. spot/oracle deviation cap**

opens, closes, repays, and liquidations require `|spotTick - oracleTick| ≤ 200` (about 2% price difference). if spot races ahead of oracle (a fast pump or dump), the gate fires and these calls revert with `SpotTooFarFromOracle`. swaps themselves are not gated, so price discovery continues, but the protocol won't trust the new price for leverage operations until the oracle has caught up.

**3. same-block liquidation lockout**

after any liquidation, the hook sets `lastLiquidationBlock = block.number` and refuses `beforeSwap` and `openLeveragedPosition` for that block. this prevents multi-position cascades from being chained inside a single attacker tx.

**4. min hold blocks**

every position must be held for at least 5 blocks (~60 seconds) before it can be closed, repaid, or liquidated. this neutralizes flash-loan-based open/close manipulation in a single tx.

---

## insurance pool

every open charges a **two-sided 2% origination fee**:

- the 2% ETH leg → 100% to insurance reserve (`insuranceEth`)
- the 2% SOUL leg → **50% to insurance, 50% burned** via `token.burn()` (reduces `totalSupply` permanently)

so per open, 1% of the SOUL deposit is destroyed forever. that is a real burn — the supply curve points down with usage.

the insurance reserve does one thing: when a position is liquidated or closed and the unwound LP doesn't cover the user's debt back to the seed, insurance tops up the difference so the seed isn't shrunk by user losses. this means the protocol's LP base self-heals.

insurance also receives:

- accrued v4 swap fees swept via `_harvestFees()` before any principal mutation (Audit Finding 1 mitigation — without this, fees would leak into user opens as discounts)
- compounding "dust" too small to add back as LP
- any post-user, post-bonus residual from a close or liquidation

it is never withdrawable. there is no admin function to take it. it just grows.

---

## errors

every revert reason is a typed custom error. the dApp decodes them into user-readable strings via preflight simulation.

| error | meaning |
|---|---|
| `OnlyPoolManager` | callback called by a non-PoolManager sender |
| `OnlyOwner` | admin function called after renounce |
| `AlreadyInit` | `_beforeInitialize` called twice |
| `AlreadyOpen` | caller already has a position (one per address invariant) |
| `AlreadyStarted` | `start()` called twice |
| `WrongFlagBits` | deploy address does not match the expected hook permission bits |
| `InvalidPoolKey` | pool init called with wrong currencies/fee/tickSpacing/hook |
| `InitPriceOutOfRange` | seed pool init price not within `BOUNDARY_BUFFER_TICKS` of `LAUNCH_TICK` |
| `InsufficientSeed` | open would require more L than the seed can lend |
| `NotStarted` | called before `start()` (or `renounceOwnership` called before `start`) |
| `TooManyLoops` | `loops > MAX_LOOPS` |
| `BelowMinDeposit` | inputs under `MIN_DEPOSIT_ETH` or `MIN_DEPOSIT_TOKEN` |
| `BlockedByLiq` | open or swap in the same block as a liquidation |
| `TooCloseToEdge` | spot is within `BOUNDARY_BUFFER_TICKS` of the position range edges |
| `MinHold` | position younger than `MIN_HOLD_BLOCKS` for close/repay/liquidate |
| `NoPosition` | called close/repay/liquidate on an address with no open position |
| `Healthy` | liquidation called on a healthy position |
| `OneLiqPerBlock` | another liquidation already fired this block |
| `Unhealthy` | open would mint an immediately-liquidatable position |
| `Slippage` | output below user-supplied `minOut` |
| `Expired` | tx mined past deadline |
| `OneSidedRepay` | repay called with one of `ethAmount` or `tokenAmount` set to zero |
| `OverRepay` | repay amount exceeds the position's debt on either side |
| `EthMismatch` | `msg.value` does not match the declared `ethAmount` on repay |
| `NothingToClaim` | claim called with both escrow balances at zero |
| `Reentrancy` | reentrancy guard tripped via transient storage |
| `CannotRepay` | inner repay would exceed available funds (settle constraint) |
| `Soulbound` | attempted to transfer/approve a receipt — hard-coded in the four overrides |
| `UnauthorizedLP` | external attempt to add/remove liquidity directly to the hook-owned position |
| `SpotTooFarFromOracle` | spot/oracle gap > 200 ticks |
| `AlreadySeeded` | `seedPool` called twice |
| `NeedOneEth` | `seedPool` called with `msg.value != 1 ether` |
| `NotSeeded` | `start()` called before `seedPool` completed |
| `ZeroLBase` | open inputs produced zero L (dust-level deposit at bad price) |
| `RoundingExceedsInput` | math rounding produced an owed amount above the input (defensive) |
| `UnknownAction` | unlockCallback received an unrecognized action discriminator |

---

## events

```solidity
event PositionOpened(address indexed user, uint8 loops, uint128 L_base, uint128 L_total,
                     uint128 debt0, uint128 debt1, uint256 ethIn, uint256 tokenIn);
event PositionClosed(address indexed user, uint128 L_total, uint128 ethOut, uint128 tokenOut,
                     uint128 userEth, uint128 userToken, uint128 L_repaid);
event Liquidated(address indexed user, address indexed liquidator,
                 uint128 bonusEth, uint128 userEth, uint128 userToken);
event Repaid(address indexed user, uint128 L_repaid,
             uint128 debt0After, uint128 debt1After, uint256 ethIn, uint256 tokenIn);
event FeesCompounded(address indexed caller, uint128 feeEth, uint128 feeToken,
                     uint128 tipEth, uint128 tipToken, uint128 L_compound);
event Escrowed(address indexed user, uint128 ethAmount, uint128 tokenAmount);
event Claimed(address indexed user, uint128 ethAmount, uint128 tokenAmount);
event InsuranceSpent(address indexed user, uint128 ethSpent, uint128 tokenSpent, uint128 L_repaid);
```

the dApp consumes these via chunked `eth_getLogs` (staying under public-RPC range limits) to render the live activity feed, per-user stats, and protocol health indicators.

---

## the dApp

[soulbound.zip](https://soulbound.zip) is a static SPA. every byte of state comes from the chain or from public APIs — there is no backend, no database, no off-chain coordinator. the site is one of an unlimited number of possible frontends. nothing on it can change what the contract does, and nothing on the contract requires the site to exist.

the dApp's main job is making the contract's revert taxonomy legible. every state-mutating call (`open`, `close`, `repay`) is dry-run via `publicClient.simulateContract` BEFORE the wallet popup. if the contract would revert, the wallet never opens; the user sees a decoded, human-readable message instead of MetaMask's "user rejected" wrapper. this catches `SpotTooFarFromOracle`, `BelowMinDeposit`, `MinHold`, `ERC20InsufficientAllowance`, and the rest before any gas is wasted.

when preflight detects `SpotTooFarFromOracle`, the error banner ships a `sync oracle ▸` button that fires `compoundFees()` for the user. on confirmation, the dApp auto-retries the original action. one click, one mined block, then the original tx proceeds.

while a position is inside `MIN_HOLD_BLOCKS`, the CLOSE button reads `LOCKED · N BLK` and is disabled. the dApp polls `eth_blockNumber` every 6 seconds and flips the button to `✖ CLOSE` the moment the lock expires.

the header reads `LIVE` if `started() && poolInitialized()` are both true, `RENOUNCED` if `owner()` returns `0x0`. both pull from on-chain state directly. nothing cached.

---

## the philosophy

most LPs are a soft promise. you provide liquidity, the pool pays you fees, and at any moment you can rip the position out and walk away. that exit door is the feature most protocols brag about, and it is also the reason most LP markets feel hollow. liquidity flees the moment volatility shows up.

soulbound is what happens when you take that door away.

the LP is committed at the bytecode level. the leverage is built into the same contract that owns the LP. the receipts cannot leave the wallet that minted them. the insurance pool funds itself from the activity it underwrites. the oracle moves on its own schedule, not on a manipulator's. the owner address is zero.

what is deployed is what runs, forever.

— daniel weiss

---

## license

contracts: MIT
dApp source: MIT

contracts and dApp are unaudited beyond informal review and the deploy-time finding checklist annotated inline. **do not deposit more than you can lose.**
