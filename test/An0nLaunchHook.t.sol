// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IERC6909Claims} from "@uniswap/v4-core/src/interfaces/external/IERC6909Claims.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta, toBalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {An0nLaunchHook} from "../src/An0nLaunchHook.sol";

/// @notice The launch hook on its own, called the way the pool manager calls it, against a stand-in manager that
///         accepts every call. The fork test runs it inside Uniswap's own v4 pool manager on Elysium, where the fees
///         are settled for real.
contract An0nLaunchHookTest is Test {
    using BeforeSwapDeltaLibrary for BeforeSwapDelta;

    address manager = makeAddr("poolManager");
    address founder = makeAddr("founder");
    address an0n = makeAddr("an0n");
    address stranger = makeAddr("stranger");
    An0nLaunchHook hook;
    PoolKey k;

    uint160 constant FLAGS = Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG
        | Hooks.AFTER_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG;

    function setUp() public {
        vm.warp(1_795_651_200); // Fri Nov 20, 2026
        hook = An0nLaunchHook(at(FLAGS));
        deployCodeTo("An0nLaunchHook.sol:An0nLaunchHook", abi.encode(manager, founder, an0n), address(hook));
        k = hook.poolKey(); // held here: calling poolKey() between a prank and its call would use up the prank
        // The stand-in pool manager: code that stops at once, so every call to it succeeds and returns nothing.
        vm.etch(manager, hex"00");
    }

    /// @dev An address whose low 14 bits are `flags`, the way Uniswap v4 reads a hook's permissions.
    function at(uint160 flags) internal pure returns (address) {
        return address((uint160(uint256(keccak256("an0n launch hook"))) & ~Hooks.ALL_HOOK_MASK) | flags);
    }

    function addLiquidity(address origin) internal {
        ModifyLiquidityParams memory p;
        vm.prank(manager, origin);
        hook.beforeAddLiquidity(address(0xbeef), k, p, "");
    }

    /// @dev The launch: the founder's liquidity, which opens trading and starts the clock.
    function launch() internal {
        addLiquidity(founder);
    }

    function before(bool zeroForOne, int256 amountSpecified) internal returns (int128 specified, int128 unspecified) {
        vm.prank(manager);
        (bytes4 sel, BeforeSwapDelta delta, uint24 lpFee) =
            hook.beforeSwap(stranger, k, SwapParams(zeroForOne, amountSpecified, 0), "");
        assertEq(sel, IHooks.beforeSwap.selector);
        assertEq(lpFee, 0, "no LP fee, ever");
        return (delta.getSpecifiedDelta(), delta.getUnspecifiedDelta());
    }

    function after_(bool zeroForOne, int256 amountSpecified, int128 hype, int128 an0nDelta) internal returns (int128) {
        vm.prank(manager);
        (bytes4 sel, int128 fee) =
            hook.afterSwap(stranger, k, SwapParams(zeroForOne, amountSpecified, 0), toBalanceDelta(hype, an0nDelta), "");
        assertEq(sel, IHooks.afterSwap.selector);
        return fee;
    }

    function expectOwed(uint256 fee) internal {
        vm.expectCall(manager, abi.encodeCall(IPoolManager.mint, (address(hook), 0, fee)), 1);
    }

    /// @dev No more fees for the rest of the test (forge counts calls from here to the end).
    function expectNothingMoreOwed() internal {
        vm.expectCall(manager, abi.encodeWithSelector(IPoolManager.mint.selector), 0);
    }

    // ── The fee curve ──────────────────────────────────────────────────────────────────────────────────────────

    function test_feeCurve() public pure {
        // fee = 50% × 0.9575^⌊t/10⌋, in hundredths of a bip; 1% from 900 s (15 minutes) on.
        assertEq(feeAt(0), 500_000); // 50%
        assertEq(feeAt(9), 500_000); // the same for the whole first 10 seconds
        assertEq(feeAt(10), 478_750); // 47.875%
        assertEq(feeAt(90), 338_235); // 1.5 min: 33.8%
        assertEq(feeAt(180), 228_806); // 3 min: 22.9%, what ALOOF's first outside buyers paid
        assertEq(feeAt(300), 135_873); // 5 min: 13.6%
        assertEq(feeAt(600), 36_922); // 10 min: 3.7%
        assertEq(feeAt(899), 10_479); // the last step: 1.05%
        assertEq(feeAt(900), 10_000); // minute 15: 1%
        assertEq(feeAt(1200), 10_000); // minute 20: 1%
    }

    /// @dev The curve written out the slow way, one step at a time in 27-decimal fixed point, so the test doesn't just
    ///      call the contract against itself.
    function feeAt(uint256 t) internal pure returns (uint24) {
        if (t >= 900) return 10_000;
        uint256 r = 500_000e27;
        for (uint256 i; i < t / 10; i++) {
            r = (r * 9575) / 10_000;
        }
        r /= 1e27;
        return r < 10_000 ? 10_000 : uint24(r);
    }

    function test_feeCurve_matchesContract_everySecond() public view {
        for (uint256 t; t <= 960; t++) {
            assertApproxEqAbs(hook.feeAt(t), feeAt(t), 1, "within a hundredth of a bip");
        }
        assertEq(hook.feeAt(180), 228_806);
        assertEq(hook.feeAt(899), 10_479);
    }

    function testFuzz_feeOnlyFalls_andStaysBetween1And50Percent(uint256 a, uint256 b) public view {
        a = bound(a, 0, 10_000);
        b = bound(b, a, 10_000);
        assertGe(hook.feeAt(a), hook.feeAt(b));
        assertLe(hook.feeAt(a), 500_000);
        assertGe(hook.feeAt(b), 10_000);
    }

    // ── Deploying ──────────────────────────────────────────────────────────────────────────────────────────────

    function test_hookAddressMustCarryExactlyItsFlags() public {
        uint160[4] memory bad = [
            FLAGS | Hooks.AFTER_INITIALIZE_FLAG,
            FLAGS & ~Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG,
            Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG, // the old hook's
            uint160(0)
        ];
        for (uint256 i; i < bad.length; i++) {
            vm.expectRevert();
            this.deployAt(at(bad[i]));
        }
    }

    function deployAt(address where) external {
        deployCodeTo("An0nLaunchHook.sol:An0nLaunchHook", abi.encode(manager, founder, an0n), where);
    }

    // ── Opening the pool ───────────────────────────────────────────────────────────────────────────────────────

    function testFuzz_initialize_revertsForAnyoneButTheFounder(address sender, uint160 price) public {
        vm.assume(sender != founder);
        vm.prank(manager);
        vm.expectRevert(An0nLaunchHook.NotFounder.selector);
        hook.beforeInitialize(sender, k, price);
    }

    function test_initialize_founderOpensOnlyThisPool() public {
        assertEq(k.fee, 0, "LP fee 0: the hook's fee is the only one");
        vm.prank(manager);
        assertEq(hook.beforeInitialize(founder, k, 1 << 96), IHooks.beforeInitialize.selector);

        PoolKey[5] memory wrong = [k, k, k, k, k];
        wrong[0].currency1 = Currency.wrap(makeAddr("another token"));
        wrong[1].fee = 10_000; // an LP fee on top of the hook's
        wrong[2].fee = LPFeeLibrary.DYNAMIC_FEE_FLAG; // the old hook's dynamic fee
        wrong[3].tickSpacing = 60;
        wrong[4].currency0 = Currency.wrap(makeAddr("weth"));
        for (uint256 i; i < wrong.length; i++) {
            vm.prank(manager);
            vm.expectRevert(An0nLaunchHook.WrongPool.selector);
            hook.beforeInitialize(founder, wrong[i], 1 << 96);
        }
    }

    function test_onlyThePoolManagerCallsIn() public {
        ModifyLiquidityParams memory lp;
        SwapParams memory sp;
        BalanceDelta zero;
        vm.startPrank(founder, founder);
        vm.expectRevert(An0nLaunchHook.NotPoolManager.selector);
        hook.beforeInitialize(founder, k, 1 << 96);
        vm.expectRevert(An0nLaunchHook.NotPoolManager.selector);
        hook.beforeAddLiquidity(founder, k, lp, "");
        vm.expectRevert(An0nLaunchHook.NotPoolManager.selector);
        hook.beforeSwap(founder, k, sp, "");
        vm.expectRevert(An0nLaunchHook.NotPoolManager.selector);
        hook.afterSwap(founder, k, sp, zero, "");
        vm.expectRevert(An0nLaunchHook.NotPoolManager.selector);
        hook.unlockCallback(abi.encode(uint256(1 ether)));
        vm.stopPrank();
        assertEq(hook.startedAt(), 0);
    }

    // ── The clock: the founder's liquidity opens trading ───────────────────────────────────────────────────────

    function test_nothingHappensBeforeTheFoundersLiquidity() public {
        for (uint256 i; i < 2; i++) {
            vm.prank(manager);
            vm.expectRevert(An0nLaunchHook.NotLive.selector);
            hook.beforeSwap(stranger, k, SwapParams(i == 0, -1 ether, 0), "");
        }
        ModifyLiquidityParams memory lp;
        vm.prank(manager, stranger);
        vm.expectRevert(An0nLaunchHook.NotLive.selector);
        hook.beforeAddLiquidity(stranger, k, lp, "");
        assertEq(hook.startedAt(), 0);
        assertEq(hook.currentFee(), 500_000);
    }

    function test_clockStartsOnce_withTheFoundersLiquidity() public {
        addLiquidity(founder);
        uint64 started = hook.startedAt();
        assertEq(started, block.timestamp);
        expectOwed(0.5 ether);
        (int128 taken,) = before(true, -1 ether);
        assertEq(taken, 0.5 ether, "the first second pays 50%");

        skip(180);
        addLiquidity(founder); // a second add doesn't restart the clock
        assertEq(hook.startedAt(), started);
        assertEq(hook.currentFee(), 228_806, "3 minutes in: 22.9%");
    }

    function test_onlyTheFounderAddsLiquidityUntilTheWindowEnds() public {
        addLiquidity(founder);
        uint256 launched = block.timestamp;
        ModifyLiquidityParams memory lp;
        vm.warp(launched + 899);
        vm.prank(manager, stranger);
        vm.expectRevert(An0nLaunchHook.LaunchWindow.selector);
        hook.beforeAddLiquidity(stranger, k, lp, "");

        vm.warp(launched + 900);
        addLiquidity(stranger); // anyone, once the fee is down to 1% (and liquidity earns no fee anyway)
    }

    // ── What each kind of swap pays ────────────────────────────────────────────────────────────────────────────

    function test_buy_exactIn_feeComesOffTheHypeSent() public {
        launch();
        expectOwed(0.5 ether);
        (int128 specified, int128 unspecified) = before(true, -1 ether);
        assertEq(specified, 0.5 ether, "half the HYPE goes to the founder, half swaps");
        assertEq(unspecified, 0);
        expectNothingMoreOwed();
        assertEq(after_(true, -1 ether, -0.5 ether, 1000e18), 0, "nothing more after the swap");
    }

    function test_buy_exactOut_feeIsAddedToTheCost() public {
        launch();
        (int128 specified,) = before(true, 1000e18); // 1,000 AN0N out, HYPE cost unknown yet
        assertEq(specified, 0);
        // The swap cost 1 HYPE; at 50% the buyer pays 2, half of the whole to the founder.
        expectOwed(1 ether);
        assertEq(after_(true, 1000e18, -1 ether, 1000e18), 1 ether);
    }

    function test_sell_exactIn_feeComesOffTheHypeOut() public {
        launch();
        (int128 specified,) = before(false, -1000e18); // 1,000 AN0N in
        assertEq(specified, 0);
        expectOwed(1 ether);
        assertEq(after_(false, -1000e18, 2 ether, -1000e18), 1 ether, "half of the 2 HYPE out");
    }

    function test_sell_exactOut_poolPaysOutTheFeeOnTop() public {
        launch();
        // The seller asks for 1 HYPE; at 50% the pool pays out 2 and 1 of it is the fee.
        expectOwed(1 ether);
        (int128 specified,) = before(false, 1 ether);
        assertEq(specified, 1 ether);
        expectNothingMoreOwed();
        assertEq(after_(false, 1 ether, 1 ether, -1000e18), 0);
    }

    function test_afterTheWindow_everySwapPays1PercentInHype() public {
        launch();
        skip(3650 days);
        assertEq(hook.currentFee(), 10_000, "1% forever");
        (int128 buyIn,) = before(true, -1 ether);
        assertEq(buyIn, 0.01 ether);
        assertEq(after_(true, 1000e18, -0.99 ether, 1000e18), 0.01 ether, "1% of the whole 1 HYPE paid");
        assertEq(after_(false, -1000e18, 1 ether, -1000e18), 0.01 ether);
        (int128 sellOut,) = before(false, 0.99 ether);
        assertEq(sellOut, 0.01 ether, "1% of the whole 1 HYPE paid out");
    }

    /// @dev Whatever the amount and the moment: a fixed-HYPE-in swap pays `rate` of it, rounded down; a fee on top of a
    ///      HYPE amount is `rate` of the whole, rounded up, so the founder is never short by a wei.
    function testFuzz_feeIsTheRateOfTheHype(uint128 amount, uint32 elapsed) public {
        amount = uint128(bound(amount, 1, 1e30));
        launch();
        skip(elapsed);
        uint256 rate = hook.currentFee();
        (int128 exactIn,) = before(true, -int256(uint256(amount)));
        assertEq(uint128(exactIn), (uint256(amount) * rate) / 1e6);
        int128 sale = after_(false, -1, int128(amount), -1);
        assertEq(uint128(sale), (uint256(amount) * rate) / 1e6);

        (int128 onTop,) = before(false, int256(uint256(amount)));
        uint256 whole = uint256(amount) + uint128(onTop);
        assertGe(whole * (1e6 - rate), uint256(amount) * 1e6, "what's left of the whole covers the amount");
        assertLt(whole * (1e6 - rate) - uint256(amount) * 1e6, 1e6 - rate, "rounded up by less than a wei");
        assertEq(after_(true, 1, -int128(amount), 1), onTop, "the same on a buy of a set amount");
    }

    // ── Getting the fees out ───────────────────────────────────────────────────────────────────────────────────

    function test_flush_anyoneSendsItAll_onlyToTheFounder() public {
        vm.mockCall(manager, abi.encodeCall(IERC6909Claims.balanceOf, (address(hook), 0)), abi.encode(uint256(7 ether)));
        assertEq(hook.owed(), 7 ether);
        vm.mockCall(manager, abi.encodeWithSelector(IPoolManager.unlock.selector), abi.encode(bytes("")));
        vm.expectCall(manager, abi.encodeCall(IPoolManager.unlock, (abi.encode(uint256(7 ether)))), 1);
        vm.prank(stranger);
        assertEq(hook.flush(), 7 ether);

        // The pool manager's callback: the claim is burnt and the HYPE taken, to the founder and nowhere else.
        vm.expectCall(manager, abi.encodeCall(IPoolManager.burn, (address(hook), 0, 7 ether)), 1);
        vm.expectCall(manager, abi.encodeCall(IPoolManager.take, (Currency.wrap(address(0)), founder, 7 ether)), 1);
        vm.prank(manager);
        hook.unlockCallback(abi.encode(uint256(7 ether)));
    }

    function test_flush_withNothingOwed_doesNothing() public {
        vm.mockCall(manager, abi.encodeCall(IERC6909Claims.balanceOf, (address(hook), 0)), abi.encode(uint256(0)));
        vm.expectCall(manager, abi.encodeWithSelector(IPoolManager.unlock.selector), 0);
        assertEq(hook.flush(), 0);
    }

    // ── Nobody can change anything ─────────────────────────────────────────────────────────────────────────────

    function test_noOwnerNoAdminNoSetters() public {
        string[11] memory sigs = [
            "owner()",
            "transferOwnership(address)",
            "renounceOwnership()",
            "setFee(uint24)",
            "setStartFee(uint24)",
            "setEndFee(uint24)",
            "setDuration(uint256)",
            "setStartedAt(uint64)",
            "setFeeTo(address)",
            "pause()",
            "upgradeToAndCall(address,bytes)"
        ];
        for (uint256 i; i < sigs.length; i++) {
            vm.prank(founder);
            (bool ok,) = address(hook).call(abi.encodeWithSignature(sigs[i], founder));
            assertFalse(ok, sigs[i]);
        }
        assertEq(hook.START_FEE(), 500_000);
        assertEq(hook.END_FEE(), 10_000);
        assertEq(hook.DURATION(), 900);
        assertEq(hook.STEP(), 10);
        assertEq(hook.KEEP(), 0.9575e18);
    }

    function test_unusedCallsRevert() public {
        ModifyLiquidityParams memory lp;
        BalanceDelta zero;
        vm.startPrank(manager);
        vm.expectRevert(An0nLaunchHook.HookNotImplemented.selector);
        hook.afterInitialize(founder, k, 1 << 96, 0);
        vm.expectRevert(An0nLaunchHook.HookNotImplemented.selector);
        hook.beforeRemoveLiquidity(founder, k, lp, "");
        vm.expectRevert(An0nLaunchHook.HookNotImplemented.selector);
        hook.afterAddLiquidity(founder, k, lp, zero, zero, "");
        vm.expectRevert(An0nLaunchHook.HookNotImplemented.selector);
        hook.afterRemoveLiquidity(founder, k, lp, zero, zero, "");
        vm.expectRevert(An0nLaunchHook.HookNotImplemented.selector);
        hook.beforeDonate(founder, k, 1, 1, "");
        vm.stopPrank();
    }
}
