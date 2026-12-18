// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Actions} from "@uniswap/v4-periphery/src/libraries/Actions.sol";
import {LiquidityAmounts} from "@uniswap/v4-periphery/src/libraries/LiquidityAmounts.sol";
import {An0nLPLock} from "../src/An0nLPLock.sol";
import {An0nLaunchHook} from "../src/An0nLaunchHook.sol";
import {Networks, PriceMath} from "./lib/Uniswap.sol";

/// @notice Adds deeper liquidity: an HYPE-only position between LOW_BPS and HIGH_BPS of AN0N's current price (e.g.
///         5000 and 9500 = from half the price up to 95% of it). It holds only HYPE, so it needs no AN0N, and it is
///         minted straight into the lock. Then script/Lock.s.sol registers it (its own 365-day unlock) once the mint has
///         landed and its id is certain. Writes deployments/topups/<network>-<id>.json with the id it expects.
///
///   FOUNDER=0x… TOPUP_HYPE=<wei> LOW_BPS=5000 HIGH_BPS=9500 \
///   forge script script/TopUp.s.sol --rpc-url elysium --ledger --mnemonic-derivation-paths "m/44'/60'/2'/0/0" \
///     --sender $FOUNDER --broadcast
///   FROM=<the id it printed> FOUNDER=0x… forge script script/Lock.s.sol … --broadcast
contract TopUp is Script {
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;

    struct Range {
        int24 lower;
        int24 upper;
        int24 tickNow;
        uint128 liquidity;
    }

    function run() external returns (uint256 tokenId) {
        string memory json = vm.readFile(string.concat("deployments/", Networks.name(block.chainid), ".json"));
        An0nLaunchHook hook = An0nLaunchHook(vm.parseJsonAddress(json, ".hook"));
        An0nLPLock lock = An0nLPLock(vm.parseJsonAddress(json, ".lpLock"));
        uint256 hype = vm.envUint("TOPUP_HYPE");
        Range memory r;
        (tokenId, r) = add(vm.envAddress("FOUNDER"), hook, lock, hype, vm.envUint("LOW_BPS"), vm.envUint("HIGH_BPS"));
        if (vm.envOr("WRITE_DEPLOYMENTS", true)) {
            string memory k = "topup";
            vm.serializeUint(k, "tokenId", tokenId);
            vm.serializeUint(k, "hype", hype);
            vm.serializeInt(k, "tickLower", r.lower);
            vm.serializeInt(k, "tickUpper", r.upper);
            string memory out = vm.serializeInt(k, "tickAtAdd", r.tickNow);
            vm.writeJson(
                out,
                string.concat("deployments/topups/", Networks.name(block.chainid), "-", vm.toString(tokenId), ".json")
            );
        }
    }

    /// @notice The HYPE-only range for AN0N prices between lowBps and highBps of now, on the pool's tick spacing.
    /// @dev    HYPE is currency0 and the pool's price is AN0N per HYPE, so a lower AN0N price is a higher tick, and a range
    ///         wholly above the current tick holds only currency0 = HYPE.
    function _range(IPoolManager pm, PoolKey memory key, uint256 hype, uint256 lowBps, uint256 highBps)
        internal
        view
        returns (Range memory r)
    {
        uint160 price;
        (price, r.tickNow,,) = pm.getSlot0(key.toId());
        require(price != 0, "no pool yet");
        int24 near = int24(int256(PriceMath.ticksFor(highBps)));
        int24 far = int24(int256(PriceMath.ticksFor(lowBps)));
        r.lower = PriceMath.ceilTo(r.tickNow + near + 1, Networks.SPACING);
        r.upper = PriceMath.ceilTo(r.tickNow + far + 1, Networks.SPACING);
        if (r.upper > Networks.FULL_UPPER) r.upper = Networks.FULL_UPPER; // AN0N already near zero: stop at the edge
        require(r.lower < r.upper, "range too narrow for the 200-tick spacing");
        r.liquidity = LiquidityAmounts.getLiquidityForAmount0(
            TickMath.getSqrtPriceAtTick(r.lower), TickMath.getSqrtPriceAtTick(r.upper), hype
        );
        require(r.liquidity > 0, "TOPUP_HYPE too small");
    }

    function _mintCall(PoolKey memory key, Range memory r, uint256 hype, address lock, address founder)
        internal
        pure
        returns (bytes memory unlockData)
    {
        bytes memory actions =
            abi.encodePacked(uint8(Actions.MINT_POSITION), uint8(Actions.SETTLE_PAIR), uint8(Actions.SWEEP));
        bytes[] memory params = new bytes[](3);
        // HYPE-only: at most `hype` of HYPE, and no AN0N at all.
        params[0] = abi.encode(key, r.lower, r.upper, uint256(r.liquidity), uint128(hype), uint128(0), lock, "");
        params[1] = abi.encode(key.currency0, key.currency1);
        params[2] = abi.encode(key.currency0, founder);
        unlockData = abi.encode(actions, params);
    }

    function add(address founder, An0nLaunchHook hook, An0nLPLock lock, uint256 hype, uint256 lowBps, uint256 highBps)
        public
        returns (uint256 tokenId, Range memory r)
    {
        require(hype > 0, "TOPUP_HYPE");
        require(lowBps < highBps && highBps < 10_000, "need LOW_BPS < HIGH_BPS < 10000");
        Networks.Uniswap memory u = Networks.uniswap(block.chainid);
        r = _range(u.poolManager, hook.poolKey(), hype, lowBps, highBps);
        tokenId = u.positionManager.nextTokenId();
        bytes memory mint = _mintCall(hook.poolKey(), r, hype, address(lock), founder);

        vm.startBroadcast(founder);
        u.positionManager.modifyLiquidities{value: hype}(mint, block.timestamp + 20 minutes);
        vm.stopBroadcast();

        require(IERC721(address(u.positionManager)).ownerOf(tokenId) == address(lock), "position should be in the lock");
        require(u.positionManager.getPositionLiquidity(tokenId) == r.liquidity, "position liquidity");
        // Its id is only certain once the mint lands (anyone's mint takes the next id), so registering it in the lock
        // is the next step: FROM=<this id> forge script script/Lock.s.sol … --broadcast
        console.log("top-up minted into the lock; now lock it with script/Lock.s.sol, FROM", tokenId);
    }
}
