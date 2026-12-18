// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console} from "forge-std/Test.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {Actions} from "@uniswap/v4-periphery/src/libraries/Actions.sol";
import {PositionInfo, PositionInfoLibrary} from "@uniswap/v4-periphery/src/libraries/PositionInfoLibrary.sol";
import {An0nLPLock} from "../src/An0nLPLock.sol";
import {An0nLaunchHook} from "../src/An0nLaunchHook.sol";
import {Deploy} from "../script/Deploy.s.sol";
import {Lock} from "../script/Lock.s.sol";
import {Pool} from "../script/Pool.s.sol";
import {TopUp} from "../script/TopUp.s.sol";
import {Networks, PriceMath} from "../script/lib/Uniswap.sol";

interface IPermit2Holder {
    function permit2() external view returns (address);
}

/// @notice The launch, start to finish, on a copy of Elysium (chain 99901) with Uniswap's own v4 contracts there:
///         deploy → nobody else can open the pool → pool + positions into the lock in one go, which opens trading →
///         a sniper's $100 in the opening second against a person's $100 at minute 20 → the fees, in HYPE, flushed to
///         the founder by anyone → a sale into the floor → buys and sales of set amounts → nothing comes out of the
///         lock early → a top-up → a year passes → only then positions come back. And separately: the dev buy at the
///         open. Runs the same Deploy / Pool / Lock / TopUp code the Ledger signs. Needs network access (the public
///         RPC by default; ELYSIUM_RPC_URL overrides).
///
///         Dollar amounts are turned into HYPE at HYPE_USD (whole dollars per HYPE, from the environment). The default
///         is a round figure near HYPE's price when this was written (about $69 on 2026-12-01); nothing asserted
///         here depends on it being right, only on it being the same number throughout.
contract ForkTest is Test {
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;
    using PositionInfoLibrary for PositionInfo;

    address founder;
    uint256 founderKey;
    address seasons = makeAddr("seasons");
    address sniper = makeAddr("sniper");
    address person = makeAddr("person");
    address stranger = makeAddr("stranger");

    // Test fixtures, not the launch's numbers: all 1,000,000 AN0N valued at
    // $10,000 at open, and a $100 HYPE floor beneath. The same shape HAJ launched with.
    uint256 constant START_USD = 10_000;
    uint256 constant FLOOR_USD = 100;
    uint256 constant DEFAULT_HYPE_USD = 70;
    uint256 hypeUsd;

    Deploy.Deployed d;
    Networks.Uniswap u;
    PoolKey key;
    PoolSwapTest swapper;
    uint256 position; // the launch's two positions: the 600,000 AN0N sale and the HYPE floor
    uint256 floor;
    int24 opening; // the tick the pool opened on

    function test_elysium_fullLaunch() public {
        vm.createSelectFork(vm.envOr("ELYSIUM_RPC_URL", string("https://rpc.elysium.kinetiq.xyz")));
        assertEq(block.chainid, Networks.ELYSIUM, "this is Elysium mainnet");
        hypeUsd = vm.envOr("HYPE_USD", DEFAULT_HYPE_USD);
        fullLaunch();
    }

    function fullLaunch() internal {
        (founder, founderKey) = makeAddrAndKey("founder");
        vm.setEnv("WRITE_DEPLOYMENTS", "false");
        vm.deal(founder, 100 ether); // HYPE: the floor and gas
        u = Networks.uniswap(block.chainid);
        // The addresses in script/lib/Uniswap.sol belong together.
        assertEq(address(u.positionManager.poolManager()), address(u.poolManager), "position manager's pool manager");
        assertEq(IPermit2Holder(address(u.positionManager)).permit2(), address(u.permit2), "position manager's permit2");
        assertGt(address(u.permit2).code.length, 0, "permit2");

        // 1. Deploy. The hook lands at a mined address carrying exactly its six flags.
        d = new Deploy().deploy(founder, seasons);
        key = d.hook.poolKey();
        assertEq(
            uint160(address(d.hook)) & Hooks.ALL_HOOK_MASK,
            Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG
                | Hooks.AFTER_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG
        );
        assertEq(key.fee, 0, "no LP fee: the hook's fee is the only one");

        // 2. Nobody but the founder can open the AN0N pool, at any price.
        initializeAs(stranger, 1 << 96);
        initializeAs(sniper, 79228162514264337593543950336000); // a thousand times the launch-ish price

        // 3. The launch: pool, the 600,000 AN0N sale and the HYPE floor minted into the lock, fee window running, in
        //    one broadcast. No dev buy here (the dev-buy test below has one).
        uint256 startHype = dollars(START_USD);
        {
            uint256 floorHype = dollars(FLOOR_USD);
            uint256 hypeBefore = founder.balance;
            (position, floor) =
                new Pool().open(founder, d.hook, d.lock, address(d.seasonsVest), startHype, floorHype, 5000, 9500, 0);
            assertApproxEqAbs(hypeBefore - founder.balance, floorHype, 2, "the floor takes exactly FLOOR_HYPE");
        }
        // 3b. The launch's step 3, once the mint has landed: register both positions in the lock.
        {
            assertEq(d.lock.unlockAt(position), 0, "the open leaves registering to Lock.s.sol");
            uint256[] memory locked = new Lock().lockAll(founder, d.hook, d.lock, position);
            assertEq(locked.length, 2, "the sale and the floor");
            assertEq(locked[0], position);
            assertEq(locked[1], floor);
        }
        (, opening,,) = u.poolManager.getSlot0(key.toId());
        {
            PositionInfo saleInfo = u.positionManager.positionInfo(position);
            PositionInfo floorInfo = u.positionManager.positionInfo(floor);
            assertEq(saleInfo.tickUpper(), opening, "the sale starts at the opening price");
            assertEq(saleInfo.tickLower(), Networks.FULL_LOWER, "and runs all the way up");
            assertGt(floorInfo.tickLower(), opening, "the floor: HYPE only, below the starting price");
            assertEq(IERC721(address(u.positionManager)).ownerOf(floor), address(d.lock), "floor in the lock");
            assertEq(d.lock.unlockAt(floor), d.launch + 365 days);
            // The opening value: 1,000,000 × the price, within the 2% the tick spacing rounds by, never above.
            uint256 sp = TickMath.getSqrtPriceAtTick(opening); // √(AN0N per HYPE) × 2⁹⁶
            uint256 value = Math.mulDiv(Math.mulDiv(1_000_000e18, 1 << 96, sp), 1 << 96, sp);
            assertLe(value, startHype, "opens at or under the starting value");
            assertGe(value * 100, startHype * 97, "within the spacing's rounding");
        }
        uint64 launchedAt = uint64(block.timestamp);
        assertEq(d.hook.startedAt(), launchedAt, "the fee window starts with the liquidity");
        assertEq(d.hook.currentFee(), 500_000);
        assertEq(d.token.balanceOf(founder), 0, "founder holds 0 AN0N");
        assertEq(IERC721(address(u.positionManager)).ownerOf(position), address(d.lock), "position in the lock");
        assertEq(d.lock.unlockAt(position), d.launch + 365 days);
        uint128 liquidity = u.positionManager.getPositionLiquidity(position);
        assertGt(liquidity, 0);
        // Everything is where the README says it is: 600,000 in the pool (less dust to seasons), the rest locked.
        assertApproxEqAbs(d.token.balanceOf(address(u.poolManager)), 600_000e18, 1e12);
        assertApproxEqAbs(d.token.balanceOf(address(d.seasonsVest)), 200_000e18, 1e12);
        assertEq(d.token.balanceOf(address(d.claim)), 100_000e18);
        assertEq(d.token.balanceOf(address(d.founderVest)), 100_000e18);
        assertEq(d.token.allowance(founder, address(u.permit2)), 0, "no allowance left behind");

        // 4. $100 of HYPE in the opening second (a sniper) against $100 at minute 20 (a person).
        swapper = new PoolSwapTest(u.poolManager);
        uint256 hundred = dollars(100);
        uint256 snapshot = vm.snapshotState();
        uint256 sniperGot = buy(sniper, hundred);
        // Half the sniper's HYPE is the founder's, held as a claim until anyone flushes it; no Ledger signature.
        assertEq(d.hook.owed(), hundred / 2, "50% of the sniper's HYPE");
        uint256 before = founder.balance;
        vm.prank(stranger);
        assertEq(d.hook.flush(), hundred / 2);
        assertEq(founder.balance - before, hundred / 2, "paid to the founder");
        assertEq(d.hook.owed(), 0);
        // The locked position earns nothing: there is no LP fee, so the fee can't be diluted either.
        vm.prank(founder);
        (uint256 lpHype, uint256 lpAn0n) = d.lock.collect(position);
        assertEq(lpHype + lpAn0n, 0, "nothing for liquidity");
        assertEq(u.positionManager.getPositionLiquidity(position), liquidity, "collect never touches liquidity");

        vm.revertToState(snapshot);
        // Half way through the 15 minutes the fee is down to 7.08%: 50% × 0.9575^45.
        vm.warp(launchedAt + 450);
        assertEq(d.hook.currentFee(), 70_829);
        vm.warp(launchedAt + 20 minutes);
        assertEq(d.hook.currentFee(), 10_000);
        uint256 personGot = buy(person, hundred);
        assertEq(d.hook.owed(), hundred / 100, "1% of the person's HYPE");
        console.log("$100 of HYPE, wei:", hundred);
        console.log("AN0N for $100 at minute 0: ", sniperGot / 1e18);
        console.log("AN0N for $100 at minute 20:", personGot / 1e18);
        console.log("minute 0 gets this % of minute 20:", (sniperGot * 100) / personGot);
        // At a $10,000 start, $100 moves the price about 3.4% and buys about 1% of the supply.
        assertApproxEqRel(personGot, 9_800e18, 0.03e18, "a $100 buy at the start");
        (, int24 afterBuy,,) = u.poolManager.getSlot0(key.toId());
        assertLt(afterBuy, opening, "buying makes AN0N dearer (a lower tick)");
        assertGt(int256(afterBuy), int256(opening) - 400, "by under ~4%");

        // Selling below the start meets the floor: someone holding 20,000 AN0N (a Season 1 claimer, say) sells it
        // all. The person's own HYPE pays for the first part; the floor's HYPE for the rest.
        {
            address claimer = makeAddr("claimer");
            deal(address(d.token), claimer, 20_000e18);
            uint256 owedBefore = d.hook.owed();
            uint256 got = sell(claimer, 20_000e18);
            // 1% of the HYPE the pool paid out, taken from it in HYPE (got is the other 99%).
            assertApproxEqAbs(d.hook.owed() - owedBefore, got / 99, 2, "the sale's fee, in HYPE");
            (, int24 afterSell,,) = u.poolManager.getSlot0(key.toId());
            assertGt(afterSell, opening, "the price fell below the start");
            assertLt(afterSell, opening + int24(int256(PriceMath.ticksFor(5000))), "and stayed inside the floor");
            assertGt(got, hundred, "more than the person's $100 came out: the floor paid the rest");
            console.log("HYPE for 20,000 AN0N sold into the floor, wei:", got);
        }
        // 50% of the input vs 99%: about half as much AN0N (a little more, as a smaller trade moves the price less).
        assertGt(sniperGot * 100, personGot * 50);
        assertLt(sniperGot * 100, personGot * 56);

        // 5. Swaps of a set amount: the trader gets exactly what they asked for, and the fee is still HYPE.
        setAmounts();

        // Everything owed goes to the founder, and the hook never held a wei of AN0N.
        {
            uint256 owedNow = d.hook.owed();
            assertGt(owedNow, 0);
            uint256 before_ = founder.balance;
            d.hook.flush();
            assertEq(founder.balance - before_, owedNow, "every fee reached the founder");
            assertEq(u.poolManager.balanceOf(address(d.hook), uint256(uint160(address(d.token)))), 0, "no AN0N fees");
            assertEq(d.token.balanceOf(founder), 0, "the founder holds no AN0N");
        }

        // 6. Nothing comes out of the lock early, whoever asks and however.
        noWayOut(position, liquidity);
        vm.prank(stranger);
        vm.expectRevert(An0nLPLock.NotOwner.selector);
        d.lock.collect(position);

        // 7. A month in, a top-up: HYPE only, priced below AN0N's price now, locked a year from now.
        skip(30 days);
        (uint256 top,) = new TopUp().add(founder, d.hook, d.lock, 0.01 ether, 5000, 9500);
        {
            uint256[] memory locked = new Lock().lockAll(founder, d.hook, d.lock, top);
            assertEq(locked.length, 1);
            assertEq(locked[0], top, "just the top-up: the launch's two are older");
        }
        assertEq(IERC721(address(u.positionManager)).ownerOf(top), address(d.lock));
        assertEq(d.lock.unlockAt(top), block.timestamp + 365 days);
        assertGt(u.positionManager.getPositionLiquidity(top), 0);
        (, int24 tick,,) = u.poolManager.getSlot0(key.toId());
        PositionInfo info = u.positionManager.positionInfo(top);
        assertGt(info.tickLower(), tick, "HYPE-only: wholly above the current tick (HYPE is currency0)");
        assertLt(info.tickLower(), info.tickUpper());

        // 8. A year after launch the launch position is free; the top-up still has a month to go.
        vm.warp(d.launch + 365 days);
        vm.startPrank(founder);
        d.lock.withdraw(position, founder);
        assertEq(IERC721(address(u.positionManager)).ownerOf(position), founder);
        vm.expectRevert(abi.encodeWithSelector(An0nLPLock.Locked.selector, d.lock.unlockAt(top)));
        d.lock.withdraw(top, founder);
        vm.stopPrank();
    }

    /// @notice The dev buy at the open: its fee comes straight back, and the positions are found by their real ids.
    function test_elysium_devBuy() public {
        vm.createSelectFork(vm.envOr("ELYSIUM_RPC_URL", string("https://rpc.elysium.kinetiq.xyz")));
        hypeUsd = vm.envOr("HYPE_USD", DEFAULT_HYPE_USD);
        founder = makeAddr("founder");
        vm.setEnv("WRITE_DEPLOYMENTS", "false");
        vm.deal(founder, 100 ether);
        u = Networks.uniswap(block.chainid);
        d = new Deploy().deploy(founder, seasons);
        key = d.hook.poolKey();

        // While the Ledger signs, other people's mints on Elysium take the next ids: five of them here, so the launch's
        // positions land five ids past where the script's simulation expected them.
        uint256 expected = u.positionManager.nextTokenId();
        bumpNextTokenId(5);

        // The launch with a $100 dev buy: $100 of HYPE goes into AN0N; the opening fee on top comes straight back.
        uint256 devBuy = dollars(100);
        uint256 before = founder.balance;
        new Pool()
            .open(
                founder,
                d.hook,
                d.lock,
                address(d.seasonsVest),
                dollars(START_USD),
                dollars(FLOOR_USD),
                5000,
                9500,
                devBuy
            );
        uint256 bag = d.token.balanceOf(founder);
        assertApproxEqRel(
            before - founder.balance, dollars(FLOOR_USD) + devBuy, 1e12, "costs the floor + $100, no more"
        );
        assertEq(d.hook.owed(), 0, "the dev buy's fee came straight back");
        {
            // Lock.s.sol starts where the simulation expected and finds where they really landed, past ids that were
            // never minted.
            uint256[] memory locked = new Lock().lockAll(founder, d.hook, d.lock, expected);
            assertEq(locked.length, 2);
            assertEq(locked[0], expected + 5, "the sale, five ids on");
            assertEq(locked[1], expected + 6, "the floor");
            assertGe(d.lock.unlockAt(locked[0]), d.lock.launchUnlock());
            assertGe(d.lock.unlockAt(locked[1]), d.lock.launchUnlock());
            // Run again, it registers nothing new and says the same.
            uint256[] memory again = new Lock().lockAll(founder, d.hook, d.lock, expected);
            assertEq(again.length, 2);
        }
        // $100 at the very start of a $10,000 open: about 1% of the supply, the same as a 1% buy at minute 20.
        assertApproxEqRel(bag, 9_800e18, 0.03e18, "the dev bag");
        console.log("dev bag for $100, AN0N:", bag / 1e18);

        assertEq(d.token.allowance(founder, address(u.permit2)), 0, "no standing approval left on the founder");
    }

    /// @dev A buy of exactly 1,000 AN0N and a sale for exactly 0.05 HYPE (about $3.50, under 1,000 AN0N), at 1%.
    function setAmounts() internal {
        address exact = makeAddr("exact");
        PoolSwapTest.TestSettings memory settings =
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false});

        // The buy: it costs what the swap costs plus 1% of the whole paid, to the founder.
        uint256 owedBefore = d.hook.owed();
        vm.deal(exact, 10 ether);
        vm.prank(exact);
        swapper.swap{value: 10 ether}(
            key,
            SwapParams({zeroForOne: true, amountSpecified: 1_000e18, sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1}),
            settings,
            ""
        );
        assertEq(d.token.balanceOf(exact), 1_000e18, "exactly the AN0N asked for");
        uint256 paid = 10 ether - exact.balance; // the rest came back
        assertApproxEqAbs(d.hook.owed() - owedBefore, paid / 100, 1, "1% of the whole paid");

        // The sale: the pool pays out 0.05 HYPE and 1% of the whole on top, which is the founder's.
        owedBefore = d.hook.owed();
        uint256 hypeBefore = exact.balance;
        vm.startPrank(exact);
        d.token.approve(address(swapper), type(uint256).max);
        swapper.swap(
            key,
            SwapParams({
                zeroForOne: false, amountSpecified: 0.05 ether, sqrtPriceLimitX96: TickMath.MAX_SQRT_PRICE - 1
            }),
            settings,
            ""
        );
        vm.stopPrank();
        assertEq(exact.balance - hypeBefore, 0.05 ether, "exactly the HYPE asked for");
        assertApproxEqAbs(d.hook.owed() - owedBefore, uint256(0.05 ether) / 99, 1, "1% of the whole paid out");
        assertLt(d.token.balanceOf(exact), 1_000e18, "paid for in AN0N");
    }

    /// @dev The real pool manager wraps the hook's NotFounder in its own error; check the whole thing.
    /// @notice A launch that stopped between `initialize` and the mint (a Ledger prompt turned down): running the open
    ///         again keeps the pool's price, even when HYPE has moved since, and finishes the launch.
    function test_elysium_resumeAfterInitialize() public {
        vm.createSelectFork(vm.envOr("ELYSIUM_RPC_URL", string("https://rpc.elysium.kinetiq.xyz")));
        hypeUsd = vm.envOr("HYPE_USD", DEFAULT_HYPE_USD);
        founder = makeAddr("founder");
        vm.setEnv("WRITE_DEPLOYMENTS", "false");
        vm.deal(founder, 100 ether);
        u = Networks.uniswap(block.chainid);
        d = new Deploy().deploy(founder, seasons);
        key = d.hook.poolKey();

        // The first run got as far as initialize, at a $10,000 open.
        int24 first = PriceMath.ceilTo(
            TickMath.getTickAtSqrtPrice(PriceMath.sqrtPriceX96(dollars(START_USD), 1_000_000e18)), Networks.SPACING
        );
        vm.prank(founder, founder);
        u.poolManager.initialize(key, TickMath.getSqrtPriceAtTick(first));
        assertEq(d.hook.startedAt(), 0, "not open: no liquidity yet");

        // The re-run, HYPE 5% cheaper by now so the same $10,000 is more HYPE: it keeps the pool's tick.
        (uint256 sale, uint256 floor) = new Pool()
            .open(
                founder,
                d.hook,
                d.lock,
                address(d.seasonsVest),
                (dollars(START_USD) * 105) / 100,
                dollars(FLOOR_USD),
                5000,
                9500,
                0
            );
        (, int24 tick,,) = u.poolManager.getSlot0(key.toId());
        assertEq(tick, first, "opened at the price the first run set");
        assertEq(d.hook.startedAt(), block.timestamp, "and open now");
        assertEq(u.positionManager.positionInfo(sale).tickUpper(), first, "the sale starts at that price");
        assertGt(u.positionManager.getPositionLiquidity(floor), 0);
        uint256[] memory locked = new Lock().lockAll(founder, d.hook, d.lock, sale);
        assertEq(locked.length, 2);

        // Once it's open, a third run stops.
        Pool third = new Pool();
        vm.expectRevert(bytes("pool already open: stop and check"));
        third.open(
            founder, d.hook, d.lock, address(d.seasonsVest), dollars(START_USD), dollars(FLOOR_USD), 5000, 9500, 0
        );
    }

    /// @notice Moves the position manager's next id on by `n`, as other people's mints would.
    function bumpNextTokenId(uint256 n) internal {
        uint256 next = u.positionManager.nextTokenId();
        for (uint256 slot; slot < 64; slot++) {
            if (uint256(vm.load(address(u.positionManager), bytes32(slot))) == next) {
                vm.store(address(u.positionManager), bytes32(slot), bytes32(next + n));
                if (u.positionManager.nextTokenId() == next + n) return;
                vm.store(address(u.positionManager), bytes32(slot), bytes32(next));
            }
        }
        revert("nextTokenId's storage slot not found");
    }

    function initializeAs(address who, uint160 price) internal {
        vm.prank(who);
        vm.expectRevert(
            abi.encodeWithSelector(
                CustomRevert.WrappedError.selector,
                address(d.hook),
                IHooks.beforeInitialize.selector,
                abi.encodeWithSelector(An0nLaunchHook.NotFounder.selector),
                abi.encodeWithSelector(Hooks.HookCallFailed.selector)
            )
        );
        u.poolManager.initialize(key, price);
    }

    /// @dev `usd` dollars as HYPE (18 decimals) at HYPE_USD.
    function dollars(uint256 usd) internal view returns (uint256 wei_) {
        wei_ = (usd * 1e18) / hypeUsd;
    }

    function buy(address who, uint256 hype) internal returns (uint256 got) {
        vm.deal(who, hype);
        uint256 before = d.token.balanceOf(who);
        vm.prank(who);
        swapper.swap{value: hype}(
            key,
            SwapParams({
                zeroForOne: true, amountSpecified: -int256(hype), sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
        got = d.token.balanceOf(who) - before;
    }

    function sell(address who, uint256 an0n) internal returns (uint256 got) {
        vm.startPrank(who);
        d.token.approve(address(swapper), an0n);
        uint256 before = who.balance;
        swapper.swap(
            key,
            SwapParams({
                zeroForOne: false, amountSpecified: -int256(an0n), sqrtPriceLimitX96: TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
        vm.stopPrank();
        got = who.balance - before;
    }

    /// @notice Every way of pulling liquidity out of a locked position before its unlock time reverts: through the
    ///         lock (withdraw) and straight at the position manager (decrease, burn, transfer, approve, subscribe,
    ///         permit), for the founder and for anyone else.
    function noWayOut(uint256 position, uint128 liquidity) internal {
        address[2] memory who = [founder, stranger];
        for (uint256 i; i < who.length; i++) {
            vm.startPrank(who[i], who[i]);
            if (who[i] == founder) {
                vm.expectRevert(abi.encodeWithSelector(An0nLPLock.Locked.selector, d.lock.unlockAt(position)));
            } else {
                vm.expectRevert(An0nLPLock.NotOwner.selector);
            }
            d.lock.withdraw(position, who[i]);

            vm.expectRevert();
            u.positionManager.modifyLiquidities(decrease(position, liquidity, who[i]), block.timestamp);
            vm.expectRevert();
            u.positionManager.modifyLiquidities(burn(position, who[i]), block.timestamp);
            vm.expectRevert();
            IERC721(address(u.positionManager)).transferFrom(address(d.lock), who[i], position);
            vm.expectRevert();
            IERC721(address(u.positionManager)).safeTransferFrom(address(d.lock), who[i], position);
            vm.expectRevert();
            IERC721(address(u.positionManager)).approve(who[i], position);
            vm.expectRevert();
            u.positionManager.subscribe(position, who[i], "");
            vm.stopPrank();
        }
        // A permit signed by the founder's key is not the lock's signature (the lock can't sign anything).
        bytes32 digest = keccak256("not the lock");
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(founderKey, digest);
        vm.prank(founder);
        vm.expectRevert();
        u.positionManager.permit(founder, position, block.timestamp + 1 hours, 0, abi.encodePacked(r, s, v));

        assertEq(IERC721(address(u.positionManager)).ownerOf(position), address(d.lock));
        assertEq(u.positionManager.getPositionLiquidity(position), liquidity);
        assertEq(address(u.positionManager.subscriber(position)), address(0));
    }

    function decrease(uint256 position, uint128 liquidity, address to) internal view returns (bytes memory) {
        bytes memory actions = abi.encodePacked(uint8(Actions.DECREASE_LIQUIDITY), uint8(Actions.TAKE_PAIR));
        bytes[] memory params = new bytes[](2);
        params[0] = abi.encode(position, uint256(liquidity), uint128(0), uint128(0), bytes(""));
        params[1] = abi.encode(key.currency0, key.currency1, to);
        return abi.encode(actions, params);
    }

    function burn(uint256 position, address to) internal view returns (bytes memory) {
        bytes memory actions = abi.encodePacked(uint8(Actions.BURN_POSITION), uint8(Actions.TAKE_PAIR));
        bytes[] memory params = new bytes[](2);
        params[0] = abi.encode(position, uint128(0), uint128(0), bytes(""));
        params[1] = abi.encode(key.currency0, key.currency1, to);
        return abi.encode(actions, params);
    }
}
