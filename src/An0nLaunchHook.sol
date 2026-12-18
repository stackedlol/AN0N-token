// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {
    BeforeSwapDelta,
    BeforeSwapDeltaLibrary,
    toBeforeSwapDelta
} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";

/// @title Launch hook for the AN0N/HYPE pool on Uniswap v4 (Elysium)
/// @notice The pool's only fee, charged by this hook in HYPE and owed to the founder's Ledger. Its rate starts at 50%
///         the moment the founder's liquidity lands and drops by 4.25% of itself every 10 seconds, reaching 1% after 15 minutes, then stays
///         at 1% forever (the schedule $ALOOF launched with on Meteora, where buyers paid it):
///
///             fee(t) = max(1%, 50% × 0.9575^⌊t / 10⌋)      for 0 ≤ t < 900 s,   1% after
///             0 s: 50%   1.5 min: 33.8%   3 min: 22.9%   5 min: 13.6%   10 min: 3.7%   15 min on: 1%
///
///         What $HAJ taught (haj-token, and the launch study in LAUNCH-PLAN.md):
///
///         - The window is 15 minutes, not 90 seconds. HAJ's window closed long before its first outside buy, at
///           16 min 49 s, so every one of its swaps paid 1%. ALOOF's buyers came 3 minutes in and paid 23%. The
///           address has to go out the moment the pool opens (LAUNCH-PLAN.md).
///         - The fee is always HYPE. Half of what HAJ earned was paid in HAJ on sells, and lost most of its value.
///           Here a buy pays from the HYPE it sends and a sale from the HYPE it gets back. The pool's LP fee is 0, so
///           liquidity earns nothing and nobody can dilute the fee by adding their own.
///         - Nothing to collect. Each swap's fee becomes the pool manager's claim on HYPE, held by this hook; anyone
///           can call `flush()` to send all of it to the founder, the only place it can go.
///
///         The clock is block.timestamp, in seconds, so Elysium's 100 ms blocks change nothing: every block in the
///         same second pays the same fee.
///
///         How each kind of swap pays, HYPE being currency0:
///         - buy, HYPE in fixed (exact in): the fee comes off the HYPE before it swaps; `rate` of what's sent.
///         - buy, AN0N out fixed (exact out): the fee is added to the HYPE it costs; `rate` of the whole paid.
///         - sale, AN0N in fixed (exact in): the fee comes off the HYPE it gets; `rate` of what the pool pays out.
///         - sale, HYPE out fixed (exact out): the pool pays out more and the fee comes off that; `rate` of the whole.
///         A fixed-HYPE swap pays its fee on the amount it asked for, even if a price limit stops it short.
///
///         This contract has no owner, no admin function and no setter. Every number is a constant or an immutable
///         set at deploy. Its one piece of state, `startedAt`, is written once by the founder's first liquidity.
///
///         It serves exactly one pool: native HYPE / AN0N, LP fee 0, tick spacing 200, this hook. Only the founder
///         can open it, so nobody can open the AN0N pool first at another price. Until the founder's liquidity lands
///         nobody can add liquidity; until the window has run its 15 minutes only the founder can.
contract An0nLaunchHook is IHooks, IUnlockCallback {
    uint24 public constant START_FEE = 500_000; // 50%, in Uniswap's hundredths of a bip (1_000_000 = 100%)
    uint24 public constant END_FEE = 10_000; // 1%
    uint256 public constant STEP = 10; // seconds: the rate drops once every 10 seconds
    uint256 public constant KEEP = 0.9575e18; // each step keeps 95.75% of the rate before it
    uint256 public constant DURATION = 900; // seconds: 90 steps, 15 minutes
    int24 public constant TICK_SPACING = 200;
    uint24 internal constant WHOLE = 1_000_000;

    IPoolManager public immutable poolManager;
    /// @notice Signs the launch, and the one place the fees can go: AN0N's own Ledger account.
    address public immutable founder;
    address public immutable an0n;
    /// @notice When the founder's liquidity landed, trading opened and the fee window started. 0 until the launch.
    uint64 public startedAt;

    event Live(uint64 startedAt);
    event Fee(uint256 hype, uint24 rate);
    event Flushed(uint256 hype);

    error NotPoolManager();
    error NotFounder();
    error WrongPool();
    error NotLive();
    error LaunchWindow();
    error HookNotImplemented();

    modifier onlyPoolManager() {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        _;
    }

    constructor(IPoolManager poolManager_, address founder_, address an0n_) {
        poolManager = poolManager_;
        founder = founder_;
        an0n = an0n_;
        // The pool manager reads a hook's permissions from its address; this one must be mined to match exactly.
        Hooks.validateHookPermissions(
            this,
            Hooks.Permissions({
                beforeInitialize: true,
                afterInitialize: false,
                beforeAddLiquidity: true,
                afterAddLiquidity: false,
                beforeRemoveLiquidity: false,
                afterRemoveLiquidity: false,
                beforeSwap: true,
                afterSwap: true,
                beforeDonate: false,
                afterDonate: false,
                beforeSwapReturnDelta: true,
                afterSwapReturnDelta: true,
                afterAddLiquidityReturnDelta: false,
                afterRemoveLiquidityReturnDelta: false
            })
        );
    }

    /// @notice The one pool this hook serves.
    function poolKey() public view returns (PoolKey memory) {
        return PoolKey({
            currency0: Currency.wrap(address(0)), // native HYPE (Elysium's gas coin) always sorts first
            currency1: Currency.wrap(an0n),
            fee: 0, // no LP fee: this hook's fee is the only one
            tickSpacing: TICK_SPACING,
            hooks: this
        });
    }

    /// @notice The fee rate `elapsed` seconds into the window.
    function feeAt(uint256 elapsed) public pure returns (uint24) {
        if (elapsed >= DURATION) return END_FEE;
        uint256 rate = (uint256(START_FEE) * _keep(elapsed / STEP)) / 1e18;
        return rate < END_FEE ? END_FEE : uint24(rate);
    }

    /// @notice The rate a swap would pay right now (50% before the launch, though no swap can happen then).
    function currentFee() external view returns (uint24) {
        uint64 started = startedAt;
        return started == 0 ? START_FEE : feeAt(block.timestamp - started);
    }

    /// @notice HYPE owed to the founder and not yet sent.
    function owed() public view returns (uint256) {
        return poolManager.balanceOf(address(this), _hype().toId());
    }

    /// @notice Sends every fee this hook holds to the founder. Anyone can call it; the founder is the only recipient.
    function flush() external returns (uint256 hype) {
        hype = owed();
        if (hype == 0) return 0;
        poolManager.unlock(abi.encode(hype));
        emit Flushed(hype);
    }

    /// @dev The pool manager calls back here during `flush`: turn the claim back into HYPE, paid to the founder.
    function unlockCallback(bytes calldata data) external onlyPoolManager returns (bytes memory) {
        uint256 hype = abi.decode(data, (uint256));
        poolManager.burn(address(this), _hype().toId(), hype);
        poolManager.take(_hype(), founder, hype);
        return "";
    }

    // ── Hook calls ─────────────────────────────────────────────────────────────────────────────────────────────

    /// @dev `sender` is whoever called PoolManager.initialize: it must be the founder's own address.
    function beforeInitialize(address sender, PoolKey calldata key, uint160)
        external
        view
        onlyPoolManager
        returns (bytes4)
    {
        if (sender != founder) revert NotFounder();
        if (!_isOurPool(key)) revert WrongPool();
        return IHooks.beforeInitialize.selector;
    }

    /// @dev Liquidity arrives through the position manager, so `sender` is that contract, not a person; the
    ///      transaction's signer (tx.origin) is what tells the founder's launch apart. The first liquidity the
    ///      founder adds opens trading and starts the fee clock; nobody else can add any until the 15 minutes are over.
    function beforeAddLiquidity(address, PoolKey calldata, ModifyLiquidityParams calldata, bytes calldata)
        external
        onlyPoolManager
        returns (bytes4)
    {
        uint64 started = startedAt;
        if (started == 0) {
            if (tx.origin != founder) revert NotLive();
            startedAt = uint64(block.timestamp);
            emit Live(uint64(block.timestamp));
        } else if (tx.origin != founder && block.timestamp < started + DURATION) {
            revert LaunchWindow();
        }
        return IHooks.beforeAddLiquidity.selector;
    }

    /// @dev When the swap names its HYPE amount (a buy of a set amount of HYPE, a sale for a set amount of HYPE), the
    ///      fee is taken here, from that amount. Otherwise in afterSwap.
    function beforeSwap(address, PoolKey calldata, SwapParams calldata params, bytes calldata)
        external
        onlyPoolManager
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        uint24 rate = _rate();
        if (params.zeroForOne != (params.amountSpecified < 0)) {
            return (IHooks.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
        }
        uint256 fee = params.amountSpecified < 0
            // Exact in: `rate` of the HYPE sent, which then swaps less the fee.
            ? Math.mulDiv(uint256(-params.amountSpecified), rate, WHOLE)
            // Exact out: the pool pays out the HYPE asked for plus the fee, `rate` of that whole.
            : Math.mulDiv(uint256(params.amountSpecified), rate, WHOLE - rate, Math.Rounding.Ceil);
        _owe(fee, rate);
        return (IHooks.beforeSwap.selector, toBeforeSwapDelta(SafeCast.toInt128(SafeCast.toInt256(fee)), 0), 0);
    }

    /// @dev When the swap names its AN0N amount, its HYPE is only known now: the fee comes off the HYPE a sale gets,
    ///      or is added to the HYPE a buy costs.
    function afterSwap(address, PoolKey calldata, SwapParams calldata params, BalanceDelta delta, bytes calldata)
        external
        onlyPoolManager
        returns (bytes4, int128)
    {
        if (params.zeroForOne == (params.amountSpecified < 0)) return (IHooks.afterSwap.selector, 0);
        uint24 rate = _rate();
        int128 hype = delta.amount0();
        uint256 fee = hype > 0
            // A sale of a set amount of AN0N: `rate` of the HYPE the pool pays out.
            ? Math.mulDiv(uint128(hype), rate, WHOLE)
            // A buy of a set amount of AN0N: the fee on top of what it costs, `rate` of the whole paid.
            : Math.mulDiv(uint128(-hype), rate, WHOLE - rate, Math.Rounding.Ceil);
        _owe(fee, rate);
        return (IHooks.afterSwap.selector, SafeCast.toInt128(SafeCast.toInt256(fee)));
    }

    // ── Inside ─────────────────────────────────────────────────────────────────────────────────────────────────

    /// @dev The rate now; reverts before the founder's liquidity lands.
    function _rate() private view returns (uint24) {
        uint64 started = startedAt;
        if (started == 0) revert NotLive();
        return feeAt(block.timestamp - started);
    }

    /// @dev Takes the fee out of the swap as the pool manager's claim on that much HYPE, held here until `flush`. The
    ///      swap's own accounting settles it: the trader pays it (or gets that much less), and this hook's part nets to
    ///      zero.
    function _owe(uint256 fee, uint24 rate) private {
        if (fee == 0) return;
        poolManager.mint(address(this), _hype().toId(), fee);
        emit Fee(fee, rate);
    }

    /// @dev 0.9575^steps in 18-decimal fixed point.
    function _keep(uint256 steps) private pure returns (uint256 r) {
        uint256 base = KEEP;
        r = 1e18;
        while (steps > 0) {
            if (steps & 1 == 1) r = (r * base) / 1e18;
            base = (base * base) / 1e18;
            steps >>= 1;
        }
    }

    function _hype() private pure returns (Currency) {
        return Currency.wrap(address(0));
    }

    function _isOurPool(PoolKey calldata key) private view returns (bool) {
        return Currency.unwrap(key.currency0) == address(0) && Currency.unwrap(key.currency1) == an0n && key.fee == 0
            && key.tickSpacing == TICK_SPACING && address(key.hooks) == address(this);
    }

    // ── Calls this hook never takes (its address doesn't carry their flags; the pool manager won't make them) ──

    function afterInitialize(address, PoolKey calldata, uint160, int24) external pure returns (bytes4) {
        revert HookNotImplemented();
    }

    function afterAddLiquidity(
        address,
        PoolKey calldata,
        ModifyLiquidityParams calldata,
        BalanceDelta,
        BalanceDelta,
        bytes calldata
    ) external pure returns (bytes4, BalanceDelta) {
        revert HookNotImplemented();
    }

    function beforeRemoveLiquidity(address, PoolKey calldata, ModifyLiquidityParams calldata, bytes calldata)
        external
        pure
        returns (bytes4)
    {
        revert HookNotImplemented();
    }

    function afterRemoveLiquidity(
        address,
        PoolKey calldata,
        ModifyLiquidityParams calldata,
        BalanceDelta,
        BalanceDelta,
        bytes calldata
    ) external pure returns (bytes4, BalanceDelta) {
        revert HookNotImplemented();
    }

    function beforeDonate(address, PoolKey calldata, uint256, uint256, bytes calldata) external pure returns (bytes4) {
        revert HookNotImplemented();
    }

    function afterDonate(address, PoolKey calldata, uint256, uint256, bytes calldata) external pure returns (bytes4) {
        revert HookNotImplemented();
    }
}
