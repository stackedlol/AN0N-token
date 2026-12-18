// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Actions} from "@uniswap/v4-periphery/src/libraries/Actions.sol";
import {LiquidityAmounts} from "@uniswap/v4-periphery/src/libraries/LiquidityAmounts.sol";
import {An0nLPLock} from "../src/An0nLPLock.sol";
import {An0nLaunchHook} from "../src/An0nLaunchHook.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {Networks, PriceMath, Split} from "./lib/Uniswap.sol";
import {Swaps} from "./lib/Swaps.sol";

/// @notice Launch step 2, one Ledger-signed broadcast: opens the native-HYPE/AN0N Uniswap v4 pool with the launch hook
///         at a starting value the founder picks, and mints two positions straight into the lock:
///
///         - the sale: all 600,000 AN0N, from the starting price up (single-sided: it holds no HYPE at the start). A
///           buy moves the price as if START_HYPE × 0.6 of HYPE stood behind the pool, so the starting value, not the
///           HYPE, sets how far a buy moves the price.
///         - the floor: FLOOR_HYPE of HYPE only, waiting between FLOOR_HIGH_BPS and FLOOR_LOW_BPS of the starting price
///           (default 95% down to 50%), so AN0N sold below the start meets real HYPE.
///
///         The founder's first liquidity opens trading and starts the fee window (50% falling to 1% over 15 minutes,
///         paid in HYPE to the founder), so post the address the moment this finishes. Rounding dust goes to the
///         seasons lock. Registering the two positions in the lock is the next step, script/Lock.s.sol, once the mint
///         has landed and their ids are known.
///
///         If a launch stopped after `initialize` and before the mint (a Ledger prompt turned down, say), running this
///         again picks up there: the pool keeps the price it was given, and only the founder could have given it one.
///
///         Then, if DEV_BUY_HYPE is set, the dev buy: that much HYPE goes into AN0N for the founder, through Uniswap's
///         Universal Router, a few seconds after the open (like ALOOF's, which was the first swap). It pays the
///         opening fee like anyone, but the fee is the founder's own, so the script sends enough to cover it and
///         flushes it straight back: DEV_BUY_HYPE is what the dev bag costs.
///
///   FOUNDER=0x… START_HYPE=<wei: the value of all 1,000,000 AN0N at open> FLOOR_HYPE=<wei> [DEV_BUY_HYPE=<wei>] \
///   forge script script/Pool.s.sol --rpc-url elysium --ledger --mnemonic-derivation-paths "m/44'/60'/2'/0/0" \
///     --sender $FOUNDER --broadcast
contract Pool is Script {
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;

    uint256 internal constant SALE = Split.POOL;
    /// @notice How far below its quote the dev buy may fill: the rate falls while the Ledger signs, so it only fills
    ///         lower if someone else bought first.
    uint256 internal constant DEV_BUY_SLIPPAGE_BPS = 1000;

    /// @notice One launch: who, which contracts, the starting value, the floor, and the two positions it makes.
    struct Launch {
        address founder;
        An0nLaunchHook hook;
        An0nLPLock lock;
        address seasons;
        uint256 startHype;
        uint256 floorHype;
        uint256 floorLowBps;
        uint256 floorHighBps;
        int24 tick; // the pool opens exactly on this tick: the sale's upper edge
        uint160 price;
        int24 floorLower;
        int24 floorUpper;
        uint128 saleLiquidity;
        uint128 floorLiquidity;
        uint256 sale; // position ids
        uint256 floor;
        uint256 devBuy; // HYPE into AN0N for the founder after the fee; 0 for none
        bool initialized; // resuming: the pool was initialized by an earlier run, with no liquidity yet
    }

    function run() external returns (uint256 sale, uint256 floor) {
        string memory path = _deployments();
        string memory json = vm.readFile(path);
        (sale, floor) = open(
            vm.envAddress("FOUNDER"),
            An0nLaunchHook(vm.parseJsonAddress(json, ".hook")),
            An0nLPLock(vm.parseJsonAddress(json, ".lpLock")),
            vm.parseJsonAddress(json, ".seasonsVesting"),
            vm.envUint("START_HYPE"),
            vm.envUint("FLOOR_HYPE"),
            vm.envOr("FLOOR_LOW_BPS", uint256(5000)),
            vm.envOr("FLOOR_HIGH_BPS", uint256(9500)),
            vm.envOr("DEV_BUY_HYPE", uint256(0))
        );
        // Where script/Lock.s.sol starts looking: the ids these positions would get if nobody else minted first.
        if (vm.envOr("WRITE_DEPLOYMENTS", true)) vm.writeJson(vm.toString(sale), path, ".positionsFrom");
    }

    /// @notice The dev buy on its own, for when the open went through but its dev buy didn't (it reverts if someone
    ///         bought more than 10% ahead of it while the Ledger was signing). Same rules: DEV_BUY_HYPE is what the dev
    ///         bag costs, the fee is sent on top and flushed straight back.
    ///
    ///   FOUNDER=0x… DEV_BUY_HYPE=<wei> forge script script/Pool.s.sol --sig "buy()" --rpc-url elysium --ledger \
    ///     --mnemonic-derivation-paths "m/44'/60'/2'/0/0" --sender $FOUNDER --broadcast
    function buy() external returns (uint256 got) {
        Launch memory l;
        l.founder = vm.envAddress("FOUNDER");
        l.hook = An0nLaunchHook(vm.parseJsonAddress(vm.readFile(_deployments()), ".hook"));
        l.devBuy = vm.envUint("DEV_BUY_HYPE");
        require(l.devBuy > 0, "DEV_BUY_HYPE");
        require(l.hook.founder() == l.founder, "hook is for another founder");
        require(l.hook.startedAt() != 0, "the pool isn't open yet: run the launch first");
        got = _devBuy(Networks.uniswap(block.chainid), l);
    }

    /// @notice deployments/<network>.json, or DEPLOYMENTS: a rehearsal on a fork of mainnet has mainnet's chain id, so
    ///         it keeps its addresses elsewhere.
    function _deployments() internal view returns (string memory) {
        return vm.envOr("DEPLOYMENTS", string.concat("deployments/", Networks.name(block.chainid), ".json"));
    }

    function open(
        address founder,
        An0nLaunchHook hook,
        An0nLPLock lock,
        address seasons,
        uint256 startHype,
        uint256 floorHype,
        uint256 floorLowBps,
        uint256 floorHighBps,
        uint256 devBuy
    ) public returns (uint256 sale, uint256 floor) {
        Networks.Uniswap memory u = Networks.uniswap(block.chainid);
        Launch memory l;
        (l.founder, l.hook, l.lock, l.seasons) = (founder, hook, lock, seasons);
        (l.startHype, l.floorHype, l.floorLowBps, l.floorHighBps) = (startHype, floorHype, floorLowBps, floorHighBps);
        l.devBuy = devBuy;
        _check(u, l);
        plan(l);
        _resume(u, l);
        l.sale = sale = u.positionManager.nextTokenId();
        l.floor = floor = sale + 1;
        _signAll(u, l);
    }

    /// @notice In signing order: the open (trading is live from the mint), the dev buy as the very next signature so
    ///         it's the first swap like ALOOF's, then the tidying, which waits for nobody.
    function _signAll(Networks.Uniswap memory u, Launch memory l) internal {
        uint256 dust = _open(u, l);
        _verifyOpen(u, l);
        uint256 bag = l.devBuy > 0 ? _devBuy(u, l) : 0;
        _tidy(u, l, dust);
        _verifyAfter(u, l, bag);
        console.log("pool id");
        console.logBytes32(PoolId.unwrap(l.hook.poolKey().toId()));
        console.log("opening tick", vm.toString(l.tick));
        console.log("AN0N dust to seasons", dust);
        // Forge prints this before it broadcasts: trading opens when the mint lands, not now.
        console.log("token (trading opens when the mint lands):", l.hook.an0n());
    }

    /// @notice The dev buy, the signature right after the open: `devBuy` of HYPE into AN0N, the opening fee on top
    ///         (it's the founder's, flushed straight back in the next signature).
    function _devBuy(Networks.Uniswap memory u, Launch memory l) internal returns (uint256 got) {
        require(address(u.router) != address(0), "no Universal Router on this chain: set V4_UNIVERSAL_ROUTER");
        PoolKey memory key = l.hook.poolKey();
        uint24 rate = l.hook.currentFee();
        uint256 gross = Math.mulDiv(l.devBuy, 1e6, 1e6 - rate, Math.Rounding.Ceil);
        uint256 minOut = (Swaps.quote(u.quoter, key, true, uint128(gross)) * (10_000 - DEV_BUY_SLIPPAGE_BPS)) / 10_000;
        (bytes memory commands, bytes[] memory inputs) = Swaps.exactIn(key, true, uint128(gross), uint128(minOut));
        IERC20 an0n = IERC20(l.hook.an0n());
        uint256 before = an0n.balanceOf(l.founder);

        vm.startBroadcast(l.founder);
        u.router.execute{value: gross}(commands, inputs, block.timestamp + 20 minutes);
        l.hook.flush(); // the dev buy's own fee, back to the founder
        vm.stopBroadcast();

        got = an0n.balanceOf(l.founder) - before;
        require(got >= minOut, "dev buy");
        console.log("dev buy: HYPE (wei) into AN0N", l.devBuy);
        console.log("dev bag, AN0N:", got / 1e18);
    }

    /// @notice The numbers, before anything is signed. HYPE is currency0 and the pool's price is AN0N per HYPE, so a
    ///         dearer AN0N is a lower tick: the sale (AN0N only) sits wholly below the opening tick, the floor (HYPE
    ///         only) wholly above it.
    function plan(Launch memory l) public pure {
        // The opening tick: the starting value's price, rounded onto the 200-tick spacing toward a cheaper AN0N, so
        // the pool opens at or (by under 2%) below the value asked for.
        int24 exact = TickMath.getTickAtSqrtPrice(PriceMath.sqrtPriceX96(l.startHype, Split.SUPPLY));
        _planAt(l, PriceMath.ceilTo(exact, Networks.SPACING));
    }

    /// @notice The two positions for a pool opening on `tick`.
    function _planAt(Launch memory l, int24 tick) internal pure {
        l.tick = tick;
        l.price = TickMath.getSqrtPriceAtTick(l.tick);
        l.saleLiquidity =
            LiquidityAmounts.getLiquidityForAmount1(TickMath.getSqrtPriceAtTick(Networks.FULL_LOWER), l.price, SALE);
        l.floorLower = PriceMath.ceilTo(l.tick + int24(int256(PriceMath.ticksFor(l.floorHighBps))), Networks.SPACING);
        l.floorUpper = PriceMath.ceilTo(l.tick + int24(int256(PriceMath.ticksFor(l.floorLowBps))), Networks.SPACING);
        require(l.tick < l.floorLower && l.floorLower < l.floorUpper, "floor range too narrow for the spacing");
        require(l.floorUpper <= Networks.FULL_UPPER, "starting value too low");
        l.floorLiquidity = LiquidityAmounts.getLiquidityForAmount0(
            TickMath.getSqrtPriceAtTick(l.floorLower), TickMath.getSqrtPriceAtTick(l.floorUpper), l.floorHype
        );
        require(l.saleLiquidity > 0 && l.floorLiquidity > 0, "positions too small");
    }

    /// @notice Both mints in one call: MINT_POSITION ×2 owned by the lock, pay (AN0N for the sale, HYPE for the floor),
    ///         sweep any unused HYPE back to the founder.
    function _mintCall(PoolKey memory key, Launch memory l) internal pure returns (bytes memory unlockData) {
        bytes memory actions = abi.encodePacked(
            uint8(Actions.MINT_POSITION), uint8(Actions.MINT_POSITION), uint8(Actions.SETTLE_PAIR), uint8(Actions.SWEEP)
        );
        bytes[] memory params = new bytes[](4);
        params[0] = abi.encode(
            key, Networks.FULL_LOWER, l.tick, uint256(l.saleLiquidity), uint128(0), uint128(SALE), address(l.lock), ""
        );
        params[1] = abi.encode(
            key,
            l.floorLower,
            l.floorUpper,
            uint256(l.floorLiquidity),
            uint128(l.floorHype),
            uint128(0),
            address(l.lock),
            ""
        );
        params[2] = abi.encode(key.currency0, key.currency1);
        params[3] = abi.encode(key.currency0, l.founder);
        unlockData = abi.encode(actions, params);
    }

    function _check(Networks.Uniswap memory u, Launch memory l) internal view {
        require(l.hook.founder() == l.founder, "hook is for another founder");
        require(address(l.hook.poolManager()) == address(u.poolManager), "hook is for another pool manager");
        require(address(l.lock.positions()) == address(u.positionManager) && l.lock.owner() == l.founder, "lock");
        require(l.hook.startedAt() == 0, "pool already open: stop and check");
        require(
            IERC20(l.hook.an0n()).balanceOf(l.founder) == SALE, "founder should hold exactly the pool's share of AN0N"
        );
        require(l.startHype > 0, "START_HYPE");
        require(l.floorHype > 0, "FLOOR_HYPE");
        require(
            l.floorLowBps < l.floorHighBps && l.floorHighBps < 10_000, "need FLOOR_LOW_BPS < FLOOR_HIGH_BPS < 10000"
        );
    }

    /// @notice A pool already initialized is one an earlier run of this launch started: only the founder can
    ///         initialize it (the hook checks), and nobody can add liquidity or swap before the founder's first
    ///         liquidity. Keep its price and pick up at the mint. Once that first liquidity is in, it's open: stop.
    function _resume(Networks.Uniswap memory u, Launch memory l) internal view {
        (uint160 already, int24 tick,,) = u.poolManager.getSlot0(l.hook.poolKey().toId());
        if (already == 0) return;
        require(l.hook.startedAt() == 0, "pool already open: stop and check");
        require(already == TickMath.getSqrtPriceAtTick(tick), "pool sits between ticks: stop and check");
        _planAt(l, tick);
        l.initialized = true;
        console.log("resuming: the pool was initialized by an earlier run; keeping its opening tick", vm.toString(tick));
    }

    /// @notice The open, the first four signatures: the mint is the founder's first liquidity, which opens trading.
    ///         Returns the AN0N rounding left with the founder, for the seasons lock.
    function _open(Networks.Uniswap memory u, Launch memory l) internal returns (uint256 dust) {
        IERC20 an0n = IERC20(l.hook.an0n());
        PoolKey memory key = l.hook.poolKey();
        bytes memory mint = _mintCall(key, l);

        vm.startBroadcast(l.founder);
        // Permit2 is how the v4 position manager pulls tokens: allow exactly 600,000 AN0N, for 20 minutes.
        an0n.approve(address(u.permit2), SALE);
        u.permit2
            .approve(address(an0n), address(u.positionManager), uint160(SALE), uint48(block.timestamp + 20 minutes));
        // Only the founder can open this pool (the hook checks); nobody can add liquidity or swap until the next call.
        if (!l.initialized) u.poolManager.initialize(key, l.price);
        u.positionManager.modifyLiquidities{value: l.floorHype}(mint, block.timestamp + 20 minutes);
        vm.stopBroadcast();
        dust = an0n.balanceOf(l.founder);
    }

    /// @notice After the dev buy: the rounding to the seasons lock, and the approvals back to zero. (Registering the
    ///         positions is script/Lock.s.sol's, once their ids are known.)
    function _tidy(Networks.Uniswap memory u, Launch memory l, uint256 dust) internal {
        IERC20 an0n = IERC20(l.hook.an0n());
        vm.startBroadcast(l.founder);
        if (dust > 0) an0n.transfer(l.seasons, dust);
        an0n.approve(address(u.permit2), 0);
        u.permit2.approve(address(an0n), address(u.positionManager), 0, 0);
        vm.stopBroadcast();
    }

    function _verifyOpen(Networks.Uniswap memory u, Launch memory l) internal view {
        (uint160 opened, int24 tick,,) = u.poolManager.getSlot0(l.hook.poolKey().toId());
        require(opened == l.price && tick == l.tick, "pool should sit at the launch price");
        require(l.hook.startedAt() == block.timestamp, "the fee window should start with the liquidity");
        require(u.positionManager.getPositionLiquidity(l.sale) == l.saleLiquidity, "sale liquidity");
        require(u.positionManager.getPositionLiquidity(l.floor) == l.floorLiquidity, "floor liquidity");
    }

    /// @notice After the broadcast, in the simulation: the founder holds just the dev bag, no fee is left waiting,
    ///         and both positions are the lock's (registering them is script/Lock.s.sol's).
    function _verifyAfter(Networks.Uniswap memory u, Launch memory l, uint256 bag) internal view {
        require(IERC20(l.hook.an0n()).balanceOf(l.founder) == bag, "founder should hold only the dev bag");
        require(l.hook.owed() == 0, "fees left in the hook");
        IERC721 nft = IERC721(address(u.positionManager));
        require(
            nft.ownerOf(l.sale) == address(l.lock) && nft.ownerOf(l.floor) == address(l.lock), "positions in the lock"
        );
    }
}
