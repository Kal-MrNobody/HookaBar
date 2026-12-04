// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {BaseHook} from "@uniswap/v4-periphery/src/utils/BaseHook.sol";
import {LiquidityAmounts} from "@uniswap/v4-periphery/src/libraries/LiquidityAmounts.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta, toBalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {ERC20} from "solmate/src/tokens/ERC20.sol";
import {SafeTransferLib} from "solmate/src/utils/SafeTransferLib.sol";

/// @title HookaBar Hook: an MEV-shielded, curator-managed liquidity vault for Uniswap v4
/// @notice HookaBar combines three protections with curated, active liquidity management:
///   1. Reversal Tax (anti-sandwich / backrun capture): a swap that *reverses* the price movement that
///      happened earlier in the same anchor window pays a dynamic LP fee proportional to that movement.
///      A sandwich's back-run is exactly such a reversal, so the attacker's spread is handed to LPs
///      while the victim (who trades *with* the move) only pays the base fee.
///   2. JIT shield: liquidity can only be provided through the vault, and vault shares are locked for
///      `minLockBlocks`, so same-block just-in-time liquidity cannot skim fees from LPs.
///   3. Manipulation-guarded curation: a whitelisted curator re-ranges the vault's position, but a
///      rebalance reverts if price was pushed away from the window's anchor (or from the curator's
///      expected tick), so the curator cannot be sandwiched into re-ranging at a manipulated price.
///   Vault shares are priced purely pro-rata (liquidity + idle balances), never from spot price, so
///   deposits/withdrawals cannot be exploited by price manipulation either.
contract HookaBarHook is BaseHook, ERC20, IUnlockCallback {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;
    using SafeTransferLib for ERC20;

    // ------------------------------------------------------------------------------------------
    // Errors & events
    // ------------------------------------------------------------------------------------------
    error NotOwner();
    error NotCurator();
    error PoolAlreadyInitialized();
    error PoolNotInitialized();
    error MustUseDynamicFee();
    error NativeCurrencyUnsupported();
    error DirectLiquidityDisabled();
    error InvalidRange();
    error InvalidConfig();
    error RangeNotSet();
    error ZeroShares();
    error Slippage();
    error SharesLocked();
    error PriceManipulated(int24 currentTick, int24 referenceTick);

    event MevTaxApplied(address indexed sender, bool zeroForOne, int24 deviationTicks, uint24 fee);
    event Deposited(address indexed owner, address indexed to, uint256 shares, uint256 amount0, uint256 amount1);
    event Withdrawn(address indexed owner, address indexed to, uint256 shares, uint256 amount0, uint256 amount1);
    event Rebalanced(address indexed curator, int24 tickLower, int24 tickUpper, uint128 liquidity, int24 atTick);
    event FeesCompounded(uint256 lpFees0, uint256 lpFees1, uint256 curatorFees0, uint256 curatorFees1);
    event CuratorFeesClaimed(address indexed curator, uint256 amount0, uint256 amount1);
    event CuratorUpdated(address indexed curator, uint16 performanceFeeBps);
    event ConfigUpdated(MevConfig config);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    // ------------------------------------------------------------------------------------------
    // Config & state
    // ------------------------------------------------------------------------------------------

    /// @notice MEV-protection parameters. Fees are in pips (1_000_000 = 100%). 1 tick ~= 1 bp of price.
    struct MevConfig {
        uint24 baseFee; // fee for normal swaps (e.g. 3000 = 0.30%)
        uint24 feePerTick; // extra fee per tick of reversed deviation (100 pips/tick ~= 1:1 with the price move)
        uint24 maxFee; // hard cap of the total fee
        uint24 deadbandTicks; // deviation tolerated before the reversal tax starts
        uint32 anchorWindow; // blocks an anchor tick stays valid (1 = per-block)
        uint24 maxRebalanceDeviation; // max |tick - anchor| for a curator rebalance
        uint32 minLockBlocks; // blocks a deposit must wait before it can be withdrawn
    }

    uint16 public constant MAX_PERFORMANCE_FEE_BPS = 2_000; // 20%
    uint24 public constant MAX_FEE_CAP = 200_000; // 20%

    address public owner;
    address public curator;
    uint16 public performanceFeeBps;
    MevConfig public config;

    PoolKey public poolKey;
    PoolId public poolId;
    bool public poolInitialized;

    // Managed position
    int24 public tickLower;
    int24 public tickUpper;
    uint128 public positionLiquidity;

    // Token balances held by the hook that belong to share holders / curator
    uint256 public idle0;
    uint256 public idle1;
    uint256 public curatorFees0;
    uint256 public curatorFees1;

    // MEV anchor tracking
    uint64 public anchorBlock;
    int24 public anchorTick;

    // Analytics
    uint256 public taxedSwaps;
    uint256 public totalSwaps;

    /// @notice block after which an account's shares become withdrawable/transferable-out of the lock
    mapping(address => uint256) public unlockBlock;

    enum Action {
        DEPOSIT,
        WITHDRAW,
        REBALANCE,
        COMPOUND
    }

    bytes32 internal constant POSITION_SALT = bytes32(0);

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    modifier onlyCurator() {
        if (msg.sender != curator) revert NotCurator();
        _;
    }

    constructor(IPoolManager _manager, address _owner, address _curator, uint16 _perfFeeBps, MevConfig memory _config)
        BaseHook(_manager)
        ERC20("HookaBar Vault Share", "hbLP", 18)
    {
        owner = _owner;
        emit OwnershipTransferred(address(0), _owner);
        _setCurator(_curator, _perfFeeBps);
        _setConfig(_config);
    }

    // ------------------------------------------------------------------------------------------
    // Hook permissions
    // ------------------------------------------------------------------------------------------

    function getHookPermissions() public pure override returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: true,
            afterInitialize: true,
            beforeAddLiquidity: true,
            afterAddLiquidity: false,
            beforeRemoveLiquidity: false,
            afterRemoveLiquidity: false,
            beforeSwap: true,
            afterSwap: false,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: false,
            afterSwapReturnDelta: false,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    // ------------------------------------------------------------------------------------------
    // Hook callbacks
    // ------------------------------------------------------------------------------------------

    function _beforeInitialize(address sender, PoolKey calldata key, uint160) internal override returns (bytes4) {
        if (sender != owner) revert NotOwner();
        if (poolInitialized) revert PoolAlreadyInitialized();
        if (!LPFeeLibrary.isDynamicFee(key.fee)) revert MustUseDynamicFee();
        if (key.currency0.isAddressZero()) revert NativeCurrencyUnsupported();
        poolKey = key;
        poolId = key.toId();
        poolInitialized = true;
        return this.beforeInitialize.selector;
    }

    function _afterInitialize(address, PoolKey calldata, uint160, int24 tick) internal override returns (bytes4) {
        anchorBlock = uint64(block.number);
        anchorTick = tick;
        return this.afterInitialize.selector;
    }

    /// @dev All liquidity must flow through the vault (the hook's own modifyLiquidity calls skip hooks).
    ///      This removes the JIT-liquidity attack surface entirely.
    function _beforeAddLiquidity(address, PoolKey calldata, ModifyLiquidityParams calldata, bytes calldata)
        internal
        pure
        override
        returns (bytes4)
    {
        revert DirectLiquidityDisabled();
    }

    function _beforeSwap(address sender, PoolKey calldata, SwapParams calldata params, bytes calldata)
        internal
        override
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        (, int24 tick,,) = poolManager.getSlot0(poolId);

        // Roll the anchor when the window expired: the anchor is the tick at the start of the window.
        if (block.number >= uint256(anchorBlock) + config.anchorWindow) {
            anchorBlock = uint64(block.number);
            anchorTick = tick;
        }

        (uint24 fee, int24 deviation) = _computeFee(tick, params.zeroForOne);
        unchecked {
            ++totalSwaps;
        }
        if (fee > config.baseFee) {
            unchecked {
                ++taxedSwaps;
            }
            emit MevTaxApplied(sender, params.zeroForOne, deviation, fee);
        }
        return (this.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, fee | LPFeeLibrary.OVERRIDE_FEE_FLAG);
    }

    /// @dev fee = baseFee for swaps moving *with* (or not against) the window's price move;
    ///      fee = baseFee + (|deviation| - deadband) * feePerTick (capped) for swaps that *reverse* it.
    function _computeFee(int24 tick, bool zeroForOne) internal view returns (uint24 fee, int24 deviation) {
        MevConfig memory c = config;
        deviation = tick - anchorTick;
        // zeroForOne pushes the tick down: it reverses an upward move (deviation > 0), and vice versa.
        bool reversing = (deviation > 0 && zeroForOne) || (deviation < 0 && !zeroForOne);
        if (!reversing) return (c.baseFee, deviation);
        uint256 absDev = uint256(int256(deviation < 0 ? -deviation : deviation));
        if (absDev <= c.deadbandTicks) return (c.baseFee, deviation);
        uint256 f = uint256(c.baseFee) + (absDev - c.deadbandTicks) * c.feePerTick;
        fee = f > c.maxFee ? c.maxFee : uint24(f);
    }

    // ------------------------------------------------------------------------------------------
    // Views
    // ------------------------------------------------------------------------------------------

    /// @notice The LP fee (pips) a swap in the given direction would pay if executed now.
    function quoteFee(bool zeroForOne) external view returns (uint24 fee, int24 deviation) {
        if (!poolInitialized) revert PoolNotInitialized();
        (, int24 tick,,) = poolManager.getSlot0(poolId);
        if (block.number >= uint256(anchorBlock) + config.anchorWindow) return (config.baseFee, 0);
        return _computeFee(tick, zeroForOne);
    }

    function currentTick() public view returns (int24 tick) {
        (, tick,,) = poolManager.getSlot0(poolId);
    }

    /// @notice Tokens backing the vault (principal of the position at the current price + idle balances).
    ///         Excludes uncollected swap fees and curator fees.
    function totalAssets() external view returns (uint256 amount0, uint256 amount1) {
        (amount0, amount1) = _positionAmounts(positionLiquidity, false);
        amount0 += idle0;
        amount1 += idle1;
    }

    /// @notice Upper-bound token amounts required to mint `shares` (excluding not-yet-compounded fees).
    function previewDeposit(uint256 shares) external view returns (uint256 amount0, uint256 amount1) {
        uint256 supply = totalSupply;
        if (supply == 0) {
            (amount0, amount1) = _positionAmounts(_toUint128(shares), true);
        } else {
            uint128 liq = _toUint128(FullMath.mulDivRoundingUp(shares, positionLiquidity, supply));
            (amount0, amount1) = _positionAmounts(liq, true);
            amount0 += FullMath.mulDivRoundingUp(shares, idle0, supply);
            amount1 += FullMath.mulDivRoundingUp(shares, idle1, supply);
        }
    }

    function _positionAmounts(uint128 liquidity, bool roundUp) internal view returns (uint256 a0, uint256 a1) {
        if (liquidity == 0 || tickLower >= tickUpper || !poolInitialized) return (0, 0);
        (uint160 sqrtP,,,) = poolManager.getSlot0(poolId);
        uint160 sqrtA = TickMath.getSqrtPriceAtTick(tickLower);
        uint160 sqrtB = TickMath.getSqrtPriceAtTick(tickUpper);
        if (sqrtP <= sqrtA) {
            a0 = SqrtPriceMath.getAmount0Delta(sqrtA, sqrtB, liquidity, roundUp);
        } else if (sqrtP >= sqrtB) {
            a1 = SqrtPriceMath.getAmount1Delta(sqrtA, sqrtB, liquidity, roundUp);
        } else {
            a0 = SqrtPriceMath.getAmount0Delta(sqrtP, sqrtB, liquidity, roundUp);
            a1 = SqrtPriceMath.getAmount1Delta(sqrtA, sqrtP, liquidity, roundUp);
        }
    }

    // ------------------------------------------------------------------------------------------
    // Vault: user actions
    // ------------------------------------------------------------------------------------------

    /// @notice Mint `shares` vault shares by supplying the pro-rata share of position liquidity and idle balances.
    /// @dev For the first deposit, shares == liquidity units.
    function deposit(uint256 shares, uint256 amount0Max, uint256 amount1Max, address to)
        external
        returns (uint256 amount0, uint256 amount1)
    {
        if (shares == 0) revert ZeroShares();
        if (tickLower >= tickUpper) revert RangeNotSet();
        bytes memory res = poolManager.unlock(abi.encode(Action.DEPOSIT, abi.encode(msg.sender, shares)));
        (amount0, amount1) = abi.decode(res, (uint256, uint256));
        if (amount0 > amount0Max || amount1 > amount1Max) revert Slippage();
        _mint(to, shares);
        _extendLock(to, block.number + config.minLockBlocks);
        emit Deposited(msg.sender, to, shares, amount0, amount1);
    }

    /// @notice Burn `shares` and receive the pro-rata share of the position and idle balances (fees included).
    function withdraw(uint256 shares, uint256 amount0Min, uint256 amount1Min, address to)
        external
        returns (uint256 amount0, uint256 amount1)
    {
        if (shares == 0) revert ZeroShares();
        if (block.number < unlockBlock[msg.sender]) revert SharesLocked();
        bytes memory res = poolManager.unlock(abi.encode(Action.WITHDRAW, abi.encode(msg.sender, shares, to)));
        (amount0, amount1) = abi.decode(res, (uint256, uint256));
        if (amount0 < amount0Min || amount1 < amount1Min) revert Slippage();
        emit Withdrawn(msg.sender, to, shares, amount0, amount1);
    }

    /// @notice Pull accrued swap fees from the pool into idle balances (anyone can call).
    function compound() external {
        if (positionLiquidity == 0) return;
        poolManager.unlock(abi.encode(Action.COMPOUND, bytes("")));
    }

    // ------------------------------------------------------------------------------------------
    // Curator actions
    // ------------------------------------------------------------------------------------------

    /// @notice Move the vault's liquidity to [newLower, newUpper]. Guarded against same-window price manipulation
    ///         and against the price having drifted from what the curator signed off on.
    function rebalance(int24 newLower, int24 newUpper, int24 expectedTick, uint24 toleranceTicks) external onlyCurator {
        if (!poolInitialized) revert PoolNotInitialized();
        int24 spacing = poolKey.tickSpacing;
        if (
            newLower >= newUpper || newLower % spacing != 0 || newUpper % spacing != 0
                || newLower < TickMath.minUsableTick(spacing) || newUpper > TickMath.maxUsableTick(spacing)
        ) revert InvalidRange();

        int24 tick = currentTick();
        if (_absDiff(tick, expectedTick) > toleranceTicks) revert PriceManipulated(tick, expectedTick);
        if (block.number < uint256(anchorBlock) + config.anchorWindow) {
            if (_absDiff(tick, anchorTick) > config.maxRebalanceDeviation) revert PriceManipulated(tick, anchorTick);
        }

        poolManager.unlock(abi.encode(Action.REBALANCE, abi.encode(newLower, newUpper)));
        emit Rebalanced(msg.sender, newLower, newUpper, positionLiquidity, tick);
    }

    function claimCuratorFees(address to) external onlyCurator returns (uint256 a0, uint256 a1) {
        a0 = curatorFees0;
        a1 = curatorFees1;
        curatorFees0 = 0;
        curatorFees1 = 0;
        if (a0 > 0) ERC20(Currency.unwrap(poolKey.currency0)).safeTransfer(to, a0);
        if (a1 > 0) ERC20(Currency.unwrap(poolKey.currency1)).safeTransfer(to, a1);
        emit CuratorFeesClaimed(msg.sender, a0, a1);
    }

    // ------------------------------------------------------------------------------------------
    // Governance
    // ------------------------------------------------------------------------------------------

    function setCurator(address _curator, uint16 _perfFeeBps) external onlyOwner {
        _setCurator(_curator, _perfFeeBps);
    }

    function setConfig(MevConfig calldata _config) external onlyOwner {
        _setConfig(_config);
    }

    function transferOwnership(address newOwner) external onlyOwner {
        emit OwnershipTransferred(owner, newOwner);
        owner = newOwner;
    }

    function _setCurator(address _curator, uint16 _perfFeeBps) internal {
        if (_perfFeeBps > MAX_PERFORMANCE_FEE_BPS) revert InvalidConfig();
        curator = _curator;
        performanceFeeBps = _perfFeeBps;
        emit CuratorUpdated(_curator, _perfFeeBps);
    }

    function _setConfig(MevConfig memory c) internal {
        if (c.maxFee > MAX_FEE_CAP || c.baseFee > c.maxFee || c.anchorWindow == 0 || c.anchorWindow > 50) {
            revert InvalidConfig();
        }
        config = c;
        emit ConfigUpdated(c);
    }

    // ------------------------------------------------------------------------------------------
    // Share lock (JIT shield): moving shares carries the lock with them
    // ------------------------------------------------------------------------------------------

    function transfer(address to, uint256 amount) public override returns (bool) {
        _extendLock(to, unlockBlock[msg.sender]);
        return super.transfer(to, amount);
    }

    function transferFrom(address from, address to, uint256 amount) public override returns (bool) {
        _extendLock(to, unlockBlock[from]);
        return super.transferFrom(from, to, amount);
    }

    function _extendLock(address account, uint256 untilBlock) internal {
        if (untilBlock > unlockBlock[account]) unlockBlock[account] = untilBlock;
    }

    // ------------------------------------------------------------------------------------------
    // Unlock callback
    // ------------------------------------------------------------------------------------------

    function unlockCallback(bytes calldata data) external onlyPoolManager returns (bytes memory) {
        (Action action, bytes memory params) = abi.decode(data, (Action, bytes));

        // Always realize fees first so that pro-rata maths includes them.
        BalanceDelta net = _collectFees();

        if (action == Action.DEPOSIT) {
            (address payer, uint256 shares) = abi.decode(params, (address, uint256));
            return _handleDeposit(net, payer, shares);
        } else if (action == Action.WITHDRAW) {
            (address holder, uint256 shares, address to) = abi.decode(params, (address, uint256, address));
            return _handleWithdraw(net, holder, shares, to);
        } else if (action == Action.REBALANCE) {
            (int24 newLower, int24 newUpper) = abi.decode(params, (int24, int24));
            _handleRebalance(net, newLower, newUpper);
        } else {
            _settleNet(net);
        }
        return "";
    }

    function _handleDeposit(BalanceDelta net, address payer, uint256 shares) internal returns (bytes memory) {
        uint256 supply = totalSupply;
        uint128 liq;
        uint256 idlePart0;
        uint256 idlePart1;
        if (supply == 0) {
            liq = _toUint128(shares);
        } else {
            liq = _toUint128(FullMath.mulDivRoundingUp(shares, positionLiquidity, supply));
            idlePart0 = FullMath.mulDivRoundingUp(shares, idle0, supply);
            idlePart1 = FullMath.mulDivRoundingUp(shares, idle1, supply);
        }

        BalanceDelta added;
        if (liq > 0) {
            added = _modify(tickLower, tickUpper, int256(uint256(liq)));
            positionLiquidity += liq;
        }
        // amounts owed by the depositor: principal for the liquidity + pro-rata idle balances
        uint256 amount0 = _neg(added.amount0()) + idlePart0;
        uint256 amount1 = _neg(added.amount1()) + idlePart1;
        if (amount0 > 0) ERC20(Currency.unwrap(poolKey.currency0)).safeTransferFrom(payer, address(this), amount0);
        if (amount1 > 0) ERC20(Currency.unwrap(poolKey.currency1)).safeTransferFrom(payer, address(this), amount1);
        idle0 += idlePart0;
        idle1 += idlePart1;

        _settleNet(net + added);
        return abi.encode(amount0, amount1);
    }

    function _handleWithdraw(BalanceDelta net, address holder, uint256 shares, address to)
        internal
        returns (bytes memory)
    {
        uint256 supply = totalSupply;
        uint128 liq = _toUint128(FullMath.mulDiv(shares, positionLiquidity, supply));
        uint256 idlePart0 = FullMath.mulDiv(shares, idle0, supply);
        uint256 idlePart1 = FullMath.mulDiv(shares, idle1, supply);
        _burn(holder, shares); // reverts on insufficient balance

        BalanceDelta removed;
        if (liq > 0) {
            removed = _modify(tickLower, tickUpper, -int256(uint256(liq)));
            positionLiquidity -= liq;
        }
        idle0 -= idlePart0;
        idle1 -= idlePart1;
        _settleNet(net + removed);

        uint256 amount0 = _pos(removed.amount0()) + idlePart0;
        uint256 amount1 = _pos(removed.amount1()) + idlePart1;
        if (amount0 > 0) ERC20(Currency.unwrap(poolKey.currency0)).safeTransfer(to, amount0);
        if (amount1 > 0) ERC20(Currency.unwrap(poolKey.currency1)).safeTransfer(to, amount1);
        return abi.encode(amount0, amount1);
    }

    function _handleRebalance(BalanceDelta net, int24 newLower, int24 newUpper) internal {
        // 1. pull everything out to idle
        if (positionLiquidity > 0) {
            BalanceDelta removed = _modify(tickLower, tickUpper, -int256(uint256(positionLiquidity)));
            positionLiquidity = 0;
            idle0 += _pos(removed.amount0());
            idle1 += _pos(removed.amount1());
            net = net + removed;
        }
        tickLower = newLower;
        tickUpper = newUpper;

        // 2. redeploy as much idle as fits into the new range (small margin for rounding)
        (uint160 sqrtP,,,) = poolManager.getSlot0(poolId);
        uint128 liq = LiquidityAmounts.getLiquidityForAmounts(
            sqrtP,
            TickMath.getSqrtPriceAtTick(newLower),
            TickMath.getSqrtPriceAtTick(newUpper),
            idle0 > 2 ? idle0 - 2 : 0,
            idle1 > 2 ? idle1 - 2 : 0
        );
        if (liq > 0) {
            BalanceDelta added = _modify(newLower, newUpper, int256(uint256(liq)));
            positionLiquidity = liq;
            idle0 -= _neg(added.amount0());
            idle1 -= _neg(added.amount1());
            net = net + added;
        }
        _settleNet(net);
    }

    /// @dev Pokes the position to realize swap fees; splits them between LPs (idle) and the curator.
    function _collectFees() internal returns (BalanceDelta fees) {
        if (positionLiquidity == 0) return fees;
        (fees,) = poolManager.modifyLiquidity(
            poolKey,
            ModifyLiquidityParams({tickLower: tickLower, tickUpper: tickUpper, liquidityDelta: 0, salt: POSITION_SALT}),
            ""
        );
        uint256 f0 = _pos(fees.amount0());
        uint256 f1 = _pos(fees.amount1());
        if (f0 == 0 && f1 == 0) return fees;
        uint256 c0 = f0 * performanceFeeBps / 10_000;
        uint256 c1 = f1 * performanceFeeBps / 10_000;
        curatorFees0 += c0;
        curatorFees1 += c1;
        idle0 += f0 - c0;
        idle1 += f1 - c1;
        emit FeesCompounded(f0 - c0, f1 - c1, c0, c1);
    }

    function _modify(int24 lower, int24 upper, int256 liquidityDelta) internal returns (BalanceDelta delta) {
        (delta,) = poolManager.modifyLiquidity(
            poolKey,
            ModifyLiquidityParams({
                tickLower: lower, tickUpper: upper, liquidityDelta: liquidityDelta, salt: POSITION_SALT
            }),
            ""
        );
    }

    /// @dev Settle the hook's net balance with the PoolManager using tokens held by the hook.
    function _settleNet(BalanceDelta net) internal {
        _settleCurrency(poolKey.currency0, net.amount0());
        _settleCurrency(poolKey.currency1, net.amount1());
    }

    function _settleCurrency(Currency currency, int128 amount) internal {
        if (amount > 0) {
            poolManager.take(currency, address(this), uint128(amount));
        } else if (amount < 0) {
            poolManager.sync(currency);
            ERC20(Currency.unwrap(currency)).safeTransfer(address(poolManager), uint128(-amount));
            poolManager.settle();
        }
    }

    // ------------------------------------------------------------------------------------------
    // Math helpers
    // ------------------------------------------------------------------------------------------

    function _pos(int128 x) internal pure returns (uint256) {
        return x > 0 ? uint256(uint128(x)) : 0;
    }

    function _neg(int128 x) internal pure returns (uint256) {
        return x < 0 ? uint256(uint128(-x)) : 0;
    }

    function _absDiff(int24 a, int24 b) internal pure returns (uint256) {
        int256 d = int256(a) - int256(b);
        return uint256(d < 0 ? -d : d);
    }

    function _toUint128(uint256 x) internal pure returns (uint128) {
        require(x <= type(uint128).max, "uint128 overflow");
        return uint128(x);
    }
}
